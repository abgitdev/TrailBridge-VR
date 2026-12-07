import Foundation
import simd
import Darwin
import Network
import IOSurface
import CoreVideo
import Security

/// Daemon side of the BasaltVR runtime control socket
/// (docs/DXMT-INTEROP.md §4; wire format in runtime/pe/basalt_control_protocol.h,
/// mirrored here because the constants are trivially small).
///
/// Listens on loopback, writes "<port> <token> [<width> <height> [<millihertz>]]" to the control file the
/// launcher hands the game bottle via BASALT_CONTROL, validates the Hello
/// token, retains every registered swapchain IOSurface (IDs are untrusted:
/// dimensions are re-checked after lookup), and surfaces fence-confirmed
/// frames to `onFrame`. One runtime session at a time: a new connection that
/// completes an authenticated Hello replaces the current one (a quick
/// xrDestroySession/xrCreateSession may connect before the old EOF arrives).
public final class RuntimeLink: @unchecked Sendable {
    /// Acknowledges one frame to the runtime, exactly once. Holders must keep
    /// it alive until their reads of the frame's surfaces finish: releasing
    /// the last reference acknowledges the frame, so a forgotten `complete()`
    /// cannot stall every later acknowledgement and starve `xrWaitFrame`.
    public final class FrameConsumption: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?

        fileprivate init(_ action: @escaping @Sendable () -> Void) {
            self.action = action
        }

        deinit {
            complete()
        }

        public func complete() {
            lock.lock()
            let pending = action
            action = nil
            lock.unlock()
            pending?()
        }
    }

    enum MessageType: UInt16, CaseIterable {
        case hello = 1
        case helloAck = 2
        case createSwapchain = 3
        case swapchainAck = 4
        case destroySwapchain = 5
        case destroySwapchainAck = 6
        case frameReady = 7
        case teardown = 8
        case headPose = 9
        case controllerMotion = 10
        case buttonState = 11
        case haptic = 12
        case interactionProfile = 13
        case inputReset = 14
        case viewConfig = 15
        case controllerMask = 16
        case frameConsumed = 17
    }

    public static let protocolVersion: UInt16 = 10
    static let tokenLength = 32
    static let maxMessageLength = 4096
    /// The runtime's largest per-eye view; it ignores a larger configured size.
    /// What a Mac can render and encode and a headset decode is chosen below it.
    public static let maximumViewWidth = 4096
    public static let maximumViewHeight = 4096
    /// What the runtime recommends to a game when no valid size is configured.
    public static let defaultViewWidth = 1680
    public static let defaultViewHeight = 1760
    static let maximumRetainedButtonPaths = 64
    /// The runtime's view-config bounds (parseViewConfig in
    /// runtime/pe/control.cpp). It treats a value outside them as a corrupt
    /// connection, so out-of-range calibration must never be sent.
    static let viewConfigIPDRange: ClosedRange<Float> = 0.04...0.09
    static let maximumViewConfigFovAngle: Float = 1.57079633

    public struct FrameView {
        public let swapchainId: UInt64
        public let dxgiFormat: UInt32
        public let imageIndex: UInt32
        public let imageArrayIndex: UInt32
        public let rect: (x: Int32, y: Int32, width: Int32, height: Int32)
        public let surface: IOSurfaceRef
    }

    struct QuadPose {
        let orientation: SIMD4<Float>
        let position: SIMD3<Float>
    }

    struct QuadGeometry {
        static let byteCount = 104
        let flags: UInt32
        let visibility: UInt32
        let size: SIMD2<Float>
        let poses: [QuadPose]

        func visible(in eye: Int) -> Bool {
            visibility == 0 || visibility == UInt32(eye + 1)
        }
    }

    struct FrameQuad {
        let image: FrameView
        let geometry: QuadGeometry
    }

    public struct Frame {
        public let frameNumber: UInt64
        public let displayTime: Int64
        /// Exact ALVR/Quest tracking timestamp selected by the runtime when
        /// it located the views rendered into this frame.
        public let questTrackingTimestampNanoseconds: UInt64
        public let views: [FrameView]
        let fovs: [SIMD4<Float>]
        let quads: [FrameQuad]
    }

    struct FrameReadyHeader {
        static let byteCount = 28

        let frameNumber: UInt64
        let displayTime: Int64
        let questTrackingTimestampNanoseconds: UInt64
        let viewCount: UInt32
        let quadCount: Int
    }

    public struct Swapchain {
        public let id: UInt64
        public let width: UInt32
        public let height: UInt32
        public let dxgiFormat: UInt32
        public let surfaces: [IOSurfaceRef]
    }

    public var onHello: ((_ sessionId: UInt64, _ renderer: String) -> Void)?
    public var onSwapchain: ((Swapchain) -> Void)?
    /// The consumer must invoke `consumed` after it has finished reading the
    /// frame's source IOSurfaces. The callback is one-shot and connection
    /// scoped, so late completions after teardown are harmless.
    public var onFrame: ((_ frame: Frame, _ consumption: FrameConsumption) -> Void)?
    public var onTeardown: (() -> Void)?
    /// A runtime connection was refused (wrong protocol version or token,
    /// malformed Hello). Called on the link's queue with a readable reason.
    public var onProtocolError: ((String) -> Void)?
    /// The streamer prefixes refusal reasons with this on stderr so the
    /// manager can surface them; the game itself only sees a headless session.
    public static let connectionRefusedLogPrefix = "OpenXR runtime connection refused: "
    /// The streamer starts its line for an accepted Hello with this on
    /// stdout: the one sign the manager gets that the game's runtime connected.
    public static let connectedLogPrefix = "OpenXR runtime connected "
    private var hapticHandler: ((_ hand: AlvrHand, _ durationNanoseconds: UInt64,
                                 _ frequency: Float, _ amplitude: Float) -> Void)?

    private let controlFilePath: String
    private let recommendedViewSize: PerEyeResolution?
    private let waitForNegotiatedRefreshRate: Bool
    private let keepAliveWithoutTracking: Bool
    private var idleTimer: DispatchSourceTimer?
    private var lastHeadPoseArrival: UInt64 = 0
    // Confined to queue. The file is the launcher's readiness signal.
    private var negotiatedRefreshRate: Float?
    private var listenerReady = false
    private let queue = DispatchQueue(label: "basalt.runtime-link")
    private let listener: NWListener
    private var connection: NWConnection?
    private var receiveBuffer = Data()
    /// Connections that have not yet sent an authenticated Hello. They never
    /// receive runtime state, and each is dropped after `helloTimeout`.
    private var candidates: [(connection: NWConnection, buffer: Data, serial: UInt64)] = []
    /// When more are waiting, the oldest goes: the runtime sends its Hello
    /// right after connecting, so a silent connection cannot keep it out.
    static let maximumCandidateConnections = 16
    /// Every connection the listener has handed over that has neither
    /// authenticated nor finished closing. Closing takes the system a moment,
    /// so without this count a local process that connects in a loop piles up
    /// thousands of half-closed sockets; at the limit the listener hands over
    /// no more until some are gone.
    private var unauthenticatedConnections = Set<UInt64>()
    private var lastConnectionSerial: UInt64 = 0
    static let maximumUnauthenticatedConnections = 48
    /// The runtime sends its adapter description, at most 127 characters.
    static let maximumRendererTextLength = 128
    var helloTimeout: DispatchTimeInterval = .seconds(5)
    private var helloDone = false
    private var swapchains: [UInt64: Swapchain] = [:]
    private var token = ""
    private var pendingHeadPose: Data?
    private var headPoseSendInFlight = false
    private var pendingControllerMotions: [AlvrHand: Data] = [:]
    private var controllerMotionSendInFlight = false
    private var nextControllerHand = AlvrHand.left
    private var latestButtonPayloads: [UInt64: Data] = [:]
    private var pendingButtonPayloads: [UInt64: Data] = [:]
    private var buttonSendInFlight = false
    private var latestInteractionProfiles: [AlvrHand: UInt64] = [:]
    private var latestViewConfigPayload: Data?
    private var latestControllerMask: UInt32?
    private var latestControllerMaskPayload: Data?
    private var completedFrameNumbers = Set<UInt64>()
    private var lastAcknowledgedFrameNumber: UInt64 = 0

    public init(
        controlFilePath: String,
        recommendedViewSize: PerEyeResolution? = nil,
        waitForNegotiatedRefreshRate: Bool = false,
        keepAliveWithoutTracking: Bool = false
    ) throws {
        if let size = recommendedViewSize,
           size.width > Self.maximumViewWidth || size.height > Self.maximumViewHeight {
            // The runtime would fall back to its maximum, so the game would
            // render at a different size than the streamer encodes.
            throw BasaltError(
                "Per-eye resolution \(size.width)x\(size.height) exceeds the OpenXR "
                + "runtime's \(Self.maximumViewWidth)x\(Self.maximumViewHeight) maximum")
        }
        self.controlFilePath = controlFilePath
        self.recommendedViewSize = recommendedViewSize
        self.waitForNegotiatedRefreshRate = waitForNegotiatedRefreshRate
        self.keepAliveWithoutTracking = keepAliveWithoutTracking
        // FrameConsumed gates the game's xrWaitFrame; never let Nagle hold
        // the tiny ack behind an unacknowledged pose write.
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: 0)!)
        listener = try NWListener(using: parameters)
    }

    /// Binds and accepts the runtime; publishes readiness immediately unless
    /// this link is waiting for the negotiated headset rate.
    public func start() async throws {
        if FileManager.default.fileExists(atPath: controlFilePath) {
            try FileManager.default.removeItem(atPath: controlFilePath)
        }
        var tokenBytes = [UInt8](repeating: 0, count: Self.tokenLength / 2)
        guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes)
                == errSecSuccess else {
            throw BasaltError("SecRandomCopyBytes failed")
        }
        token = tokenBytes.map { String(format: "%02x", $0) }.joined()

        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                var finished = false
                self.listener.newConnectionHandler = { [weak self] newConnection in
                    self?.accept(newConnection)
                }
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self, !finished else { return }
                    switch state {
                    case .ready:
                        finished = true
                        do {
                            guard let port = self.listener.port?.rawValue else {
                                throw BasaltError("runtime link has no bound port")
                            }
                            self.listenerReady = true
                            try self.writeControlFile(port: port)
                            self.startIdleTimer()
                            continuation.resume()
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    case .failed(let error):
                        finished = true
                        continuation.resume(throwing: error)
                    default:
                        break
                    }
                }
                self.listener.start(queue: self.queue)
            }
        }
    }

    /// Called only with the rate returned by ALVR negotiation. In headset
    /// mode no control file is published until this succeeds, so a launcher
    /// cannot start the game with the CLI request or an assumed 72 Hz.
    public func configureRefreshRate(_ rate: Float) async throws {
        guard rate.isFinite, rate >= 0.001, rate <= 240 else {
            throw BasaltError("Invalid negotiated refresh rate")
        }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.negotiatedRefreshRate != rate else {
                    continuation.resume()
                    return
                }
                let previousRate = self.negotiatedRefreshRate
                self.negotiatedRefreshRate = rate
                do {
                    if self.listenerReady, let port = self.listener.port?.rawValue {
                        try self.writeControlFile(port: port)
                    }
                    continuation.resume()
                } catch {
                    self.negotiatedRefreshRate = previousRate
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func writeControlFile(port: UInt16) throws {
        guard !waitForNegotiatedRefreshRate || negotiatedRefreshRate != nil else { return }
        let line = Self.controlFileLine(
            port: port, token: token, recommendedViewSize: recommendedViewSize,
            negotiatedRefreshRate: negotiatedRefreshRate)
        // Publish a complete 0600 file by same-directory atomic rename. This
        // preserves the token's permissions even on the first publication.
        let temporaryPath = controlFilePath + "." + UUID().uuidString + ".tmp"
        defer { try? FileManager.default.removeItem(atPath: temporaryPath) }
        guard FileManager.default.createFile(
            atPath: temporaryPath, contents: Data(line.utf8),
            attributes: [.posixPermissions: 0o600]),
            rename(temporaryPath, controlFilePath) == 0 else {
            throw BasaltError("Could not publish runtime control file at " + controlFilePath)
        }
    }

    static func controlFileLine(
        port: UInt16,
        token: String,
        recommendedViewSize: PerEyeResolution?,
        negotiatedRefreshRate: Float? = nil
    ) -> String {
        var line = "\(port) \(token)"
        if let size = recommendedViewSize {
            line += " \(size.width) \(size.height)"
        } else if negotiatedRefreshRate != nil {
            // Keep field positions fixed; zero dimensions retain the runtime's
            // default view size, including with an older DLL.
            line += " 0 0"
        }
        if let rate = negotiatedRefreshRate {
            precondition(rate.isFinite && rate >= 0.001 && rate <= 240)
            // The v9 DLL reads at most 127 bytes and rejects a fifth field.
            // Start the extension at byte 128: its sscanf still sees exactly
            // four fields; newer DLLs read the entire whitespace-separated line.
            line += String(repeating: " ", count: max(1, 128 - line.utf8.count))
            line += "\(Int((Double(rate) * 1_000).rounded()))"
        }
        return line + "\n"
    }

    public func stop() {
        queue.async {
            self.idleTimer?.cancel()
            self.idleTimer = nil
            for candidate in self.candidates { candidate.connection.cancel() }
            self.candidates.removeAll()
            self.dropConnection()
            self.listener.cancel()
            try? FileManager.default.removeItem(atPath: self.controlFilePath)
        }
    }

    /// The PE receiver has a five-second socket read timeout. While the
    /// headset is away (USB or Wi-Fi reconnecting, headset asleep), a game
    /// submitting no frames receives neither poses nor
    /// FrameConsumed, and would permanently fail that receiver. Repeat the
    /// last view configuration: the runtime stores the same values again, so
    /// the packet changes nothing. InputReset must not be used here: it also
    /// clears the controllers' interaction profile and button states, which
    /// the headset sends only once or on change, so a one-second tracking
    /// pause would leave the controllers dead for the rest of the session.
    /// The streamer enables it on both transports. Fresh tracking suppresses
    /// the packets.
    private func startIdleTimer() {
        guard keepAliveWithoutTracking else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        source.setEventHandler { [weak self] in
            guard let self, self.helloDone, let payload = self.latestViewConfigPayload,
                  DispatchTime.now().uptimeNanoseconds - self.lastHeadPoseArrival >= 1_000_000_000 else { return }
            self.send(type: .viewConfig, payload: payload)
        }
        idleTimer = source
        source.resume()
    }

    /// Publishes ALVR's latest pre-predicted OpenXR head pose. The Quest
    /// timestamp is retained for ordering only; it is a different clock from
    /// the runtime's XrTime. Queue confinement and one-deep replacement keep
    /// tracking from accumulating behind a slow control connection.
    public func publishHeadPose(timestampNanoseconds: UInt64, pose: AlvrHeadPose) {
        guard let payload = Self.headPosePayload(
                timestampNanoseconds: timestampNanoseconds, pose: pose) else {
            return
        }
        queue.async {
            self.lastHeadPoseArrival = DispatchTime.now().uptimeNanoseconds
            self.pendingHeadPose = payload
            self.pumpHeadPose()
        }
    }

    public func publishControllerMotion(timestampNanoseconds: UInt64, hand: AlvrHand,
                                        motion: AlvrControllerMotion) {
        guard let payload = Self.controllerMotionPayload(
                timestampNanoseconds: timestampNanoseconds, hand: hand,
                motion: motion) else { return }
        queue.async {
            self.pendingControllerMotions[hand] = payload
            self.pumpControllerMotion()
        }
    }

    /// Invalidates controller poses omitted from one authoritative ALVR
    /// tracking packet. Present bits never activate a pose by themselves;
    /// the corresponding motion message remains the source of pose data.
    public func publishControllerMask(timestampNanoseconds: UInt64, activeMask: UInt32) {
        guard let payload = Self.controllerMaskPayload(
                timestampNanoseconds: timestampNanoseconds,
                activeMask: activeMask) else { return }
        queue.async {
            let changed = self.latestControllerMask != activeMask
            self.latestControllerMask = activeMask
            self.latestControllerMaskPayload = payload
            if changed && self.helloDone {
                // Presence transitions must not be coalesced behind a stale
                // pending motion for the same hand.
                self.send(type: .controllerMask, payload: payload)
            }
        }
    }

    public func publishButtons(_ entries: [AlvrButtonEntry]) {
        let payloads = entries.compactMap { entry in
            Self.buttonStatePayload(entry).map { (entry.pathID, $0) }
        }
        guard !payloads.isEmpty else { return }
        queue.async {
            for (pathID, payload) in payloads {
                guard Self.retainButtonPayload(
                        pathID: pathID, payload: payload,
                        in: &self.latestButtonPayloads) else { continue }
                self.pendingButtonPayloads[pathID] = payload
            }
            self.pumpButtonState()
        }
    }

    public func publishInteractionProfile(deviceID: UInt64, profileID: UInt64) {
        // The runtime rejects profile 0 as a protocol error.
        guard let hand = AlvrHand(alvrDeviceID: deviceID), profileID != 0 else { return }
        queue.async {
            self.latestInteractionProfiles[hand] = profileID
            if self.helloDone {
                self.send(type: .interactionProfile,
                          payload: Self.interactionProfilePayload(hand: hand,
                                                                  profileID: profileID))
            }
        }
    }

    /// Publishes the headset's calibrated IPD and asymmetric per-eye FOV.
    /// Retaining the most recent value lets a runtime that connects after the
    /// ALVR control handshake receive the same projection configuration.
    public func publishViewsConfig(_ config: AlvrViewsConfig) {
        guard let payload = Self.viewConfigPayload(config) else { return }
        queue.async {
            self.latestViewConfigPayload = payload
            if self.helloDone {
                self.send(type: .viewConfig, payload: payload)
            }
        }
    }

    /// Invalidates input retained from the current ALVR session. A reset is
    /// ordered after any already-submitted tracking/button writes and before
    /// samples from a replacement session. Head tracking then becomes stale
    /// naturally in the runtime; unsent head/controller samples are discarded.
    public func resetInputs() {
        queue.async {
            self.pendingHeadPose = nil
            self.pendingControllerMotions.removeAll()
            self.nextControllerHand = .left
            self.latestButtonPayloads.removeAll()
            self.pendingButtonPayloads.removeAll()
            self.latestInteractionProfiles.removeAll()
            self.latestControllerMask = nil
            self.latestControllerMaskPayload = nil
            if self.helloDone {
                self.send(type: .inputReset, payload: Data())
            }
        }
    }

    public func onHaptic(
        _ handler: @escaping (_ hand: AlvrHand, _ durationNanoseconds: UInt64,
                              _ frequency: Float, _ amplitude: Float) -> Void
    ) {
        queue.async { self.hapticHandler = handler }
    }

    @discardableResult
    static func retainButtonPayload(
        pathID: UInt64,
        payload: Data,
        in payloads: inout [UInt64: Data],
        capacity: Int = maximumRetainedButtonPaths
    ) -> Bool {
        guard payloads[pathID] != nil || payloads.count < capacity else { return false }
        payloads[pathID] = payload
        return true
    }

    static func controllerSendSelection(
        pending: Set<AlvrHand>, preferred: AlvrHand
    ) -> (hand: AlvrHand, next: AlvrHand)? {
        let other: AlvrHand = preferred == .left ? .right : .left
        if pending.contains(preferred) { return (preferred, other) }
        if pending.contains(other) { return (other, preferred) }
        return nil
    }

    static func headPosePayload(
        timestampNanoseconds: UInt64,
        pose: AlvrHeadPose
    ) -> Data? {
        let values = [
            pose.orientationX, pose.orientationY, pose.orientationZ, pose.orientationW,
            pose.positionX, pose.positionY, pose.positionZ,
        ]
        guard values.allSatisfy(\.isFinite) else { return nil }
        let normSquared = values[0] * values[0] + values[1] * values[1]
            + values[2] * values[2] + values[3] * values[3]
        guard normSquared >= 0.25, normSquared <= 2.25 else { return nil }
        let inverseNorm = 1 / sqrt(normSquared)

        var payload = Data()
        payload.appendU64(timestampNanoseconds)
        for value in values.prefix(4) { payload.appendF32(value * inverseNorm) }
        for value in values.suffix(3) { payload.appendF32(value) }
        return payload
    }

    static func controllerMotionPayload(
        timestampNanoseconds: UInt64, hand: AlvrHand,
        motion: AlvrControllerMotion
    ) -> Data? {
        let pose = motion.pose
        let values = [
            pose.orientationX, pose.orientationY, pose.orientationZ, pose.orientationW,
            pose.positionX, pose.positionY, pose.positionZ,
            motion.linearVelocityX, motion.linearVelocityY, motion.linearVelocityZ,
            motion.angularVelocityX, motion.angularVelocityY, motion.angularVelocityZ,
        ]
        guard values.allSatisfy(\.isFinite) else { return nil }
        let normSquared = values[0] * values[0] + values[1] * values[1]
            + values[2] * values[2] + values[3] * values[3]
        guard normSquared >= 0.25, normSquared <= 2.25 else { return nil }
        let inverseNorm = 1 / sqrt(normSquared)

        var payload = Data()
        payload.appendU64(timestampNanoseconds)
        payload.appendU32(hand.rawValue)
        payload.appendU32(0)
        for value in values.prefix(4) { payload.appendF32(value * inverseNorm) }
        for value in values.dropFirst(4) { payload.appendF32(value) }
        return payload
    }

    static func controllerMaskPayload(
        timestampNanoseconds: UInt64, activeMask: UInt32
    ) -> Data? {
        guard activeMask & ~UInt32(3) == 0 else { return nil }
        var payload = Data()
        payload.appendU64(timestampNanoseconds)
        payload.appendU32(activeMask)
        payload.appendU32(0)
        return payload
    }

    static func buttonStatePayload(_ entry: AlvrButtonEntry) -> Data? {
        // The runtime rejects path 0 as a protocol error.
        guard entry.pathID != 0 else { return nil }
        var payload = Data()
        payload.appendU64(entry.pathID)
        switch entry.value {
        case .binary(let value):
            payload.appendU32(0)
            payload.appendF32(value ? 1 : 0)
        case .scalar(let value):
            guard value.isFinite else { return nil }
            payload.appendU32(1)
            payload.appendF32(value)
        }
        return payload
    }

    static func interactionProfilePayload(hand: AlvrHand, profileID: UInt64) -> Data {
        var payload = Data()
        payload.appendU32(hand.rawValue)
        payload.appendU64(profileID)
        return payload
    }

    static func viewConfigPayload(_ config: AlvrViewsConfig) -> Data? {
        guard config.fov.count == 2,
              viewConfigIPDRange.contains(config.ipdMeters) else { return nil }
        let limit = maximumViewConfigFovAngle
        guard config.fov.allSatisfy({ fov in
            fov.left < fov.right && fov.down < fov.up
                && fov.left >= -limit && fov.right <= limit
                && fov.down >= -limit && fov.up <= limit
        }) else { return nil }
        let values = config.fov.flatMap { [$0.left, $0.right, $0.up, $0.down] }

        var payload = Data()
        payload.appendF32(config.ipdMeters)
        for value in values { payload.appendF32(value) }
        return payload
    }

    // MARK: - connection handling (all on `queue`)

    private func accept(_ newConnection: NWConnection) {
        lastConnectionSerial += 1
        let serial = lastConnectionSerial
        unauthenticatedConnections.insert(serial)
        updateNewConnectionLimit()
        // Unauthenticated connections cannot hold a slot the runtime needs:
        // the oldest is dropped when too many are waiting for their Hello.
        if candidates.count >= Self.maximumCandidateConnections {
            dropCandidate(candidates[0].connection)
        }
        candidates.append((newConnection, Data(), serial))
        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self else { return }
            switch state {
            case .cancelled:
                // The connection no longer counts, though Network.framework
                // closes its socket only a moment later.
                self.unauthenticatedConnections.remove(serial)
                self.updateNewConnectionLimit()
            case .failed:
                guard let newConnection else { return }
                self.dropCandidate(newConnection)
                // A replaced connection's late failure must not drop its
                // successor (e.g. a quick OpenXR session restart).
                self.onQueue(ifCurrent: newConnection) { self.dropConnection() }
            default:
                break
            }
        }
        queue.asyncAfter(deadline: .now() + helloTimeout) { [weak self, weak newConnection] in
            guard let self, let newConnection else { return }
            self.dropCandidate(newConnection)
        }
        newConnection.start(queue: queue)
        receiveHello(on: newConnection)
    }

    private func updateNewConnectionLimit() {
        listener.newConnectionLimit = max(
            0, Self.maximumUnauthenticatedConnections - unauthenticatedConnections.count)
    }

    private func dropCandidate(_ candidate: NWConnection) {
        guard let index = candidates.firstIndex(where: { $0.connection === candidate }) else {
            return
        }
        candidates.remove(at: index)
        candidate.cancel()
    }

    /// Reads a candidate until its first message, which must be an
    /// authenticated Hello. Only then may it replace the live connection.
    private func receiveHello(on candidate: NWConnection) {
        candidate.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self, weak candidate] data, _, isComplete, error in
            guard let self, let candidate,
                  let index = self.candidates.firstIndex(where: { $0.connection === candidate })
            else { return }
            if let data { self.candidates[index].buffer.append(data) }
            switch Self.helloFrame(in: self.candidates[index].buffer) {
            case .incomplete:
                if isComplete || error != nil {
                    self.dropCandidate(candidate)
                } else {
                    self.receiveHello(on: candidate)
                }
            case .invalid:
                self.dropCandidate(candidate)
            case .hello(let payload, let remaining):
                let serial = self.candidates[index].serial
                self.candidates.remove(at: index)
                let verdict = Self.helloVerdict(payload, token: self.token)
                guard case .accept(let sessionId, let renderer) = verdict else {
                    if case .refuse(let reason) = verdict { self.onProtocolError?(reason) }
                    candidate.cancel()
                    return
                }
                self.unauthenticatedConnections.remove(serial)
                self.updateNewConnectionLimit()
                self.promote(candidate, sessionId: sessionId, renderer: renderer,
                             remaining: remaining)
                if isComplete || error != nil {
                    self.dropConnection()
                } else {
                    self.receiveMore()
                }
            }
        }
    }

    enum HelloFrame: Equatable {
        case incomplete
        /// The first message is malformed or not a Hello.
        case invalid
        case hello(payload: Data, remaining: Data)
    }

    static func helloFrame(in buffer: Data) -> HelloFrame {
        guard buffer.count >= 6 else { return .incomplete }
        let length = Int(buffer.readU32(at: 0))
        guard length >= 2, length <= maxMessageLength,
              buffer.readU16(at: 4) == MessageType.hello.rawValue else {
            return .invalid
        }
        guard buffer.count >= 4 + length else { return .incomplete }
        let start = buffer.startIndex
        return .hello(
            payload: buffer.subdata(in: (start + 6)..<(start + 4 + length)),
            remaining: buffer.subdata(in: (start + 4 + length)..<buffer.endIndex))
    }

    private func promote(_ candidate: NWConnection, sessionId: UInt64, renderer: String,
                         remaining: Data) {
        dropConnection()
        connection = candidate
        receiveBuffer = remaining
        completeHello(sessionId: sessionId, renderer: renderer)
        if !drainMessages() { dropConnection() }
    }

    /// Runs `body` on `queue` only while `expected` is still the live
    /// connection. Late completions from a dropped connection (failures,
    /// sends, released frames) must never act on its successor.
    private func onQueue(ifCurrent expected: NWConnection, _ body: @escaping () -> Void) {
        queue.async { [weak self, weak expected] in
            guard let self, let expected, self.connection === expected else { return }
            body()
        }
    }

    private func dropConnection() {
        connection?.cancel()
        connection = nil
        // Dropping the dictionary releases every surface retain.
        swapchains.removeAll()
        receiveBuffer.removeAll()
        pendingHeadPose = nil
        headPoseSendInFlight = false
        pendingControllerMotions.removeAll()
        controllerMotionSendInFlight = false
        nextControllerHand = .left
        pendingButtonPayloads.removeAll()
        buttonSendInFlight = false
        completedFrameNumbers.removeAll()
        lastAcknowledgedFrameNumber = 0
        if helloDone {
            helloDone = false
            onTeardown?()
        }
    }

    private func receiveMore() {
        guard let activeConnection = connection else { return }
        activeConnection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self, weak activeConnection] data, _, isComplete, error in
            // Cancelling a dropped connection completes its outstanding
            // receive with an error; that completion must neither drop nor
            // feed bytes into a newer connection.
            guard let self, let activeConnection,
                  self.connection === activeConnection else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                if !self.drainMessages() {
                    self.dropConnection()
                    return
                }
            }
            if isComplete || error != nil {
                self.dropConnection()
                return
            }
            self.receiveMore()
        }
    }

    /// Extracts complete length-framed messages; false on protocol error.
    private func drainMessages() -> Bool {
        while receiveBuffer.count >= 6 {
            let length = receiveBuffer.readU32(at: 0)
            guard length >= 2, length <= Self.maxMessageLength else { return false }
            guard receiveBuffer.count >= 4 + Int(length) else { return true }
            let type = receiveBuffer.readU16(at: 4)
            let payload = receiveBuffer.subdata(in: 6..<(4 + Int(length)))
            receiveBuffer.removeSubrange(0..<(4 + Int(length)))
            guard handle(type: type, payload: payload) else { return false }
        }
        return true
    }

    private func send(type: MessageType, payload: Data) {
        var message = Data()
        message.appendU32(UInt32(2 + payload.count))
        message.appendU16(type.rawValue)
        message.append(payload)
        connection?.send(content: message, completion: .idempotent)
    }

    private func pumpHeadPose() {
        guard helloDone, !headPoseSendInFlight,
              let connection, let payload = pendingHeadPose else {
            return
        }
        pendingHeadPose = nil
        headPoseSendInFlight = true
        var message = Data()
        message.appendU32(UInt32(2 + payload.count))
        message.appendU16(MessageType.headPose.rawValue)
        message.append(payload)
        connection.send(content: message, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection else { return }
            self.onQueue(ifCurrent: connection) {
                self.headPoseSendInFlight = false
                if error != nil { self.dropConnection() } else { self.pumpHeadPose() }
            }
        })
    }

    private func pumpControllerMotion() {
        guard helloDone, !controllerMotionSendInFlight, let connection,
              let selection = Self.controllerSendSelection(
                  pending: Set(pendingControllerMotions.keys),
                  preferred: nextControllerHand),
              let payload = pendingControllerMotions.removeValue(forKey: selection.hand) else {
            return
        }
        nextControllerHand = selection.next
        controllerMotionSendInFlight = true
        var message = Data()
        message.appendU32(UInt32(2 + payload.count))
        message.appendU16(MessageType.controllerMotion.rawValue)
        message.append(payload)
        connection.send(content: message, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection else { return }
            self.onQueue(ifCurrent: connection) {
                self.controllerMotionSendInFlight = false
                if error != nil { self.dropConnection() } else { self.pumpControllerMotion() }
            }
        })
    }

    private func pumpButtonState() {
        guard helloDone, !buttonSendInFlight, let connection,
              let (pathID, payload) = pendingButtonPayloads.first else { return }
        pendingButtonPayloads.removeValue(forKey: pathID)
        buttonSendInFlight = true
        var message = Data()
        message.appendU32(UInt32(2 + payload.count))
        message.appendU16(MessageType.buttonState.rawValue)
        message.append(payload)
        connection.send(content: message, completion: .contentProcessed {
            [weak self, weak connection] error in
            guard let self, let connection else { return }
            self.onQueue(ifCurrent: connection) {
                self.buttonSendInFlight = false
                if error != nil { self.dropConnection() } else { self.pumpButtonState() }
            }
        })
    }

    private func handle(type: UInt16, payload: Data) -> Bool {
        guard helloDone, let message = MessageType(rawValue: type) else { return false }
        switch message {
        case .createSwapchain: return handleCreateSwapchain(payload)
        case .destroySwapchain: return handleDestroySwapchain(payload)
        case .frameReady: return handleFrameReady(payload)
        case .haptic: return handleHaptic(payload)
        case .teardown:
            dropConnection()
            return true
        default:
            return false
        }
    }

    private func completeHello(sessionId: UInt64, renderer: String) {
        helloDone = true
        var ack = Data()
        ack.appendU16(Self.protocolVersion)
        send(type: .helloAck, payload: ack)
        onHello?(sessionId, renderer)
        pumpHeadPose()
        pumpControllerMotion()
        pendingButtonPayloads = latestButtonPayloads
        pumpButtonState()
        for (hand, profileID) in latestInteractionProfiles {
            send(type: .interactionProfile,
                 payload: Self.interactionProfilePayload(hand: hand, profileID: profileID))
        }
        if let latestViewConfigPayload {
            send(type: .viewConfig, payload: latestViewConfigPayload)
        }
        if let latestControllerMaskPayload {
            send(type: .controllerMask, payload: latestControllerMaskPayload)
        }
    }

    enum HelloVerdict: Equatable {
        case accept(sessionId: UInt64, renderer: String)
        /// Not authenticated by the control token: drop without reporting,
        /// so an arbitrary local process cannot raise a user-facing alert.
        case ignore
        /// An authenticated runtime that cannot start a session.
        case refuse(String)
    }

    /// Whether a Hello may start a session. The token is checked first; it
    /// sits at the same offset in every protocol version. A version mismatch
    /// from an authenticated runtime means the bottle's DLL and this streamer
    /// come from different builds; the game then runs headless (a black
    /// headset), so the reason must reach the session log.
    static func helloVerdict(_ payload: Data, token: String) -> HelloVerdict {
        let headerLength = 2 + tokenLength + 8 + 2
        guard payload.count >= 2 + tokenLength,
              String(data: payload.subdata(in: 2..<(2 + tokenLength)),
                     encoding: .ascii) == token else {
            return .ignore
        }
        let version = payload.readU16(at: 0)
        guard version == protocolVersion else {
            return .refuse(
                "OpenXR runtime speaks control protocol v\(version), but this streamer "
                + "speaks v\(protocolVersion): the bottle's basalt_openxr.dll is from a "
                + "different build (from source, run `make runtime-build`, then relaunch)")
        }
        guard payload.count >= headerLength,
              payload.count == headerLength
                + Int(payload.readU16(at: 2 + tokenLength + 8)) else {
            return .refuse("runtime sent a malformed Hello")
        }
        // The renderer text goes to the session log, which the manager reads
        // line by line: it must not be able to start a line of its own.
        return .accept(
            sessionId: payload.readU64(at: 2 + tokenLength),
            renderer: AlvrClientConnectionDecoder.printableText(
                String(data: payload.subdata(in: headerLength..<payload.count),
                       encoding: .utf8) ?? "",
                maximumLength: maximumRendererTextLength))
    }

    private func handleCreateSwapchain(_ payload: Data) -> Bool {
        guard payload.count >= 24 else { return false }
        let id = payload.readU64(at: 0)
        let width = payload.readU32(at: 8)
        let height = payload.readU32(at: 12)
        let format = payload.readU32(at: 16)
        let imageCount = payload.readU32(at: 20)
        guard imageCount > 0, imageCount <= 8,
              payload.count == 24 + Int(imageCount) * 4,
              swapchains[id] == nil else {
            return false
        }
        var surfaces: [IOSurfaceRef] = []
        for index in 0..<Int(imageCount) {
            let surfaceId = payload.readU32(at: 24 + index * 4)
            guard let surface = IOSurfaceLookup(surfaceId),
                  IOSurfaceGetWidth(surface) == Int(width),
                  IOSurfaceGetHeight(surface) == Int(height),
                  Self.isStreamableSwapchainFormat(
                      dxgiFormat: format,
                      iosurfacePixelFormat: IOSurfaceGetPixelFormat(surface)) else {
                return false
            }
            surfaces.append(surface)
        }
        let swapchain = Swapchain(
            id: id, width: width, height: height, dxgiFormat: format,
            surfaces: surfaces)
        swapchains[id] = swapchain
        var ack = Data()
        ack.appendU64(id)
        ack.appendU32(1)  // generation
        send(type: .swapchainAck, payload: ack)
        onSwapchain?(swapchain)
        return true
    }

    private func handleDestroySwapchain(_ payload: Data) -> Bool {
        guard payload.count == 8 else { return false }
        let id = payload.readU64(at: 0)
        guard swapchains.removeValue(forKey: id) != nil else { return false }
        send(type: .destroySwapchainAck, payload: payload)
        return true
    }

    private func handleFrameReady(_ payload: Data) -> Bool {
        guard let header = Self.frameReadyHeader(from: payload) else { return false }
        func image(at base: Int) -> FrameView? {
            let swapchainId = payload.readU64(at: base)
            let imageIndex = payload.readU32(at: base + 8)
            guard let swapchain = swapchains[swapchainId],
                  imageIndex < UInt32(swapchain.surfaces.count) else { return nil }
            return FrameView(
                swapchainId: swapchainId,
                dxgiFormat: swapchain.dxgiFormat,
                imageIndex: imageIndex,
                imageArrayIndex: payload.readU32(at: base + 12),
                rect: (
                    x: Int32(bitPattern: payload.readU32(at: base + 16)),
                    y: Int32(bitPattern: payload.readU32(at: base + 20)),
                    width: Int32(bitPattern: payload.readU32(at: base + 24)),
                    height: Int32(bitPattern: payload.readU32(at: base + 28))),
                surface: swapchain.surfaces[Int(imageIndex)])
        }

        var views: [FrameView] = []
        var fovs: [SIMD4<Float>] = []
        for index in 0..<Int(header.viewCount) {
            let base = FrameReadyHeader.byteCount + index * 76
            if payload.readU64(at: base) != 0 {
                guard let view = image(at: base) else { return false }
                views.append(view)
            }
            if header.quadCount > 0 {
                let fov = Self.frameVector(in: payload, at: base + 60)
                guard fov.x.isFinite, fov.y.isFinite, fov.z.isFinite, fov.w.isFinite,
                      fov.x < fov.y, fov.w < fov.z else { return false }
                fovs.append(fov)
            }
        }
        guard views.count == Int(header.viewCount) ||
                (views.isEmpty && header.viewCount == 2 && header.quadCount > 0)
        else { return false }

        var quads: [FrameQuad] = []
        let quadStart = FrameReadyHeader.byteCount + Int(header.viewCount) * 76 + 4
        for index in 0..<header.quadCount {
            let base = quadStart + index * QuadGeometry.byteCount
            guard let view = image(at: base),
                  let geometry = Self.quadGeometry(in: payload, at: base) else { return false }
            quads.append(FrameQuad(image: view, geometry: geometry))
        }
        let frame = Frame(
            frameNumber: header.frameNumber,
            displayTime: header.displayTime,
            questTrackingTimestampNanoseconds: header.questTrackingTimestampNanoseconds,
            views: views, fovs: fovs, quads: quads)
        guard let onFrame else {
            markFrameConsumed(header.frameNumber)
            return true
        }
        let activeConnection = connection
        let consumption = FrameConsumption { [weak self, weak activeConnection] in
            guard let self, let activeConnection else { return }
            self.onQueue(ifCurrent: activeConnection) {
                guard self.helloDone else { return }
                self.markFrameConsumed(header.frameNumber)
            }
        }
        onFrame(frame, consumption)
        return true
    }

    private func markFrameConsumed(_ frameNumber: UInt64) {
        guard frameNumber > lastAcknowledgedFrameNumber else { return }
        completedFrameNumbers.insert(frameNumber)
        for acknowledged in Self.orderedAcknowledgements(
                completed: &completedFrameNumbers,
                lastAcknowledged: &lastAcknowledgedFrameNumber) {
            var payload = Data()
            payload.appendU64(acknowledged)
            send(type: .frameConsumed, payload: payload)
        }
    }

    static func orderedAcknowledgements(
        completed: inout Set<UInt64>,
        lastAcknowledged: inout UInt64
    ) -> [UInt64] {
        var ready: [UInt64] = []
        while completed.remove(lastAcknowledged + 1) != nil {
            lastAcknowledged += 1
            ready.append(lastAcknowledged)
        }
        return ready
    }

    static func frameReadyHeader(from payload: Data) -> FrameReadyHeader? {
        guard payload.count >= FrameReadyHeader.byteCount else { return nil }
        let viewCount = payload.readU32(at: 24)
        guard viewCount > 0, viewCount <= 2 else { return nil }
        let viewEnd = FrameReadyHeader.byteCount + Int(viewCount) * 76
        var quadCount = 0
        if payload.count != viewEnd {
            guard viewCount == 2, payload.count >= viewEnd + 4 else { return nil }
            quadCount = Int(payload.readU32(at: viewEnd))
            guard (1...16).contains(quadCount),
                  payload.count == viewEnd + 4 + quadCount * QuadGeometry.byteCount
            else { return nil }
        }
        return FrameReadyHeader(
            frameNumber: payload.readU64(at: 0),
            displayTime: Int64(bitPattern: payload.readU64(at: 8)),
            questTrackingTimestampNanoseconds: payload.readU64(at: 16),
            viewCount: viewCount, quadCount: quadCount)
    }

    private static func frameVector(in payload: Data, at base: Int) -> SIMD4<Float> {
        SIMD4<Float>(
            Float(bitPattern: payload.readU32(at: base)),
            Float(bitPattern: payload.readU32(at: base + 4)),
            Float(bitPattern: payload.readU32(at: base + 8)),
            Float(bitPattern: payload.readU32(at: base + 12)))
    }

    static func quadGeometry(in payload: Data, at base: Int) -> QuadGeometry? {
        guard base >= 0, payload.count - base >= QuadGeometry.byteCount else { return nil }
        let flags = payload.readU32(at: base + 32)
        let visibility = payload.readU32(at: base + 36)
        let size = SIMD2(
            Float(bitPattern: payload.readU32(at: base + 40)),
            Float(bitPattern: payload.readU32(at: base + 44)))
        guard flags & ~7 == 0, visibility <= 2,
              size.x.isFinite, size.y.isFinite, size.x > 0, size.y > 0 else { return nil }
        var poses: [QuadPose] = []
        for eye in 0..<2 {
            let offset = base + 48 + eye * 28
            let orientation = frameVector(in: payload, at: offset)
            let position = SIMD3(
                Float(bitPattern: payload.readU32(at: offset + 16)),
                Float(bitPattern: payload.readU32(at: offset + 20)),
                Float(bitPattern: payload.readU32(at: offset + 24)))
            guard (0.98...1.02).contains(simd_length(orientation)),
                  position.x.isFinite, position.y.isFinite, position.z.isFinite
            else { return nil }
            poses.append(QuadPose(orientation: orientation, position: position))
        }
        return QuadGeometry(flags: flags, visibility: visibility, size: size, poses: poses)
    }

    /// BGRA uses CoreVideo's zero-copy Metal view; RGBA uses an IOSurface
    /// Metal view directly. Both require the matching DXGI channel layout.
    static func isStreamableSwapchainFormat(
            dxgiFormat: UInt32, iosurfacePixelFormat: OSType) -> Bool {
        switch dxgiFormat {
        case 87, 91:
            return iosurfacePixelFormat == kCVPixelFormatType_32BGRA
        case 28, 29:
            return iosurfacePixelFormat == kCVPixelFormatType_32RGBA
        default:
            return false
        }
    }

    private func handleHaptic(_ payload: Data) -> Bool {
        guard payload.count == 20,
              let hand = AlvrHand(rawValue: payload.readU32(at: 0)) else {
            return false
        }
        let duration = payload.readU64(at: 4)
        let frequency = payload.readF32(at: 12)
        let amplitude = payload.readF32(at: 16)
        guard frequency.isFinite, frequency >= 0,
              amplitude.isFinite, amplitude >= 0, amplitude <= 1 else {
            return false
        }
        hapticHandler?(hand, duration, frequency, amplitude)
        return true
    }
}

// MARK: - little-endian Data helpers

private extension Data {
    func readU16(at offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) |
            (UInt16(self[startIndex + offset + 1]) << 8)
    }
    func readU32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in (0..<4).reversed() {
            value = (value << 8) | UInt32(self[startIndex + offset + i])
        }
        return value
    }
    func readU64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in (0..<8).reversed() {
            value = (value << 8) | UInt64(self[startIndex + offset + i])
        }
        return value
    }
    func readF32(at offset: Int) -> Float {
        Float(bitPattern: readU32(at: offset))
    }
    mutating func appendU16(_ value: UInt16) {
        append(UInt8(value & 0xff))
        append(UInt8(value >> 8))
    }
    mutating func appendU32(_ value: UInt32) {
        for i in 0..<4 { append(UInt8((value >> (8 * UInt32(i))) & 0xff)) }
    }
    mutating func appendU64(_ value: UInt64) {
        for i in 0..<8 { append(UInt8((value >> (8 * UInt64(i))) & 0xff)) }
    }
    mutating func appendF32(_ value: Float) {
        appendU32(value.bitPattern)
    }
}
