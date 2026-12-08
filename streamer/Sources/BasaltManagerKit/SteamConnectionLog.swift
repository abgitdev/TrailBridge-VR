import Foundation

public enum SteamConnectionState: Equatable, Sendable {
    case waiting
    case loggedOff
    case loggedOn
}

/// Reads Steam's append-only connection log without treating an old login
/// from a previous client process as readiness for a new cold start.
public enum SteamConnectionLog {
    public static func state(in data: Data, after offset: Int = 0) -> SteamConnectionState {
        latestStatus(in: text(in: data, after: offset))?.state ?? .waiting
    }

    fileprivate static func text(in data: Data, after offset: Int) -> String {
        let safeOffset = data.count >= offset ? max(0, offset) : 0
        return String(decoding: data.dropFirst(safeOffset), as: UTF8.self)
    }

    fileprivate static func latestStatus(in text: String) -> (state: SteamConnectionState, marker: Range<String.Index>)? {
        let loggedOff = text.range(of: "[Logged Off,", options: .backwards)
        let loggedOn = text.range(of: "[Logged On,", options: .backwards)
        if let loggedOn, loggedOff.map({ $0.lowerBound < loggedOn.lowerBound }) ?? true {
            return (.loggedOn, loggedOn)
        }
        return loggedOff.map { (.loggedOff, $0) }
    }
}

public struct SteamConnectionMonitor: Equatable, Sendable {
    private struct PendingSignOut: Equatable, Sendable {
        let offset: Int
        let since: Date
    }

    public private(set) var state: SteamConnectionState = .waiting
    public private(set) var signedOut = false
    private var lastReportedState: SteamConnectionState = .waiting
    private var lastSignOutOffset: Int?
    private var pendingSignOut: PendingSignOut?

    public init() {}

    public mutating func observe(_ data: Data?, after offset: Int, now: Date,
                                 redactedWith redactor: DiagnosticRedactor) -> String? {
        let text = data.map { SteamConnectionLog.text(in: $0, after: offset) } ?? ""
        let status = SteamConnectionLog.latestStatus(in: text)
        state = status?.state ?? .waiting
        guard let status else {
            pendingSignOut = nil
            return nil
        }
        if status.state == .loggedOn {
            lastReportedState = .loggedOn
            pendingSignOut = nil
            signedOut = false
            return nil
        }

        let lastSignIn = text.range(of: "[Logged On,", options: .backwards,
                                    range: text.startIndex..<status.marker.lowerBound)
        let signOut = lastSignIn.flatMap {
            text.range(of: "[Logged Off,", range: $0.upperBound..<text.endIndex)
        } ?? status.marker
        let before = text[..<signOut.lowerBound]
        let signOutOffset = before.utf8.count
        guard lastReportedState == .loggedOn || (lastSignIn != nil && signOutOffset > (lastSignOutOffset ?? -1))
        else { return nil }

        let tail = text[signOut.lowerBound...]
        let current = tail.prefix { !$0.isNewline }
        guard current.contains("]") else { return nil }
        if pendingSignOut?.offset != signOutOffset {
            pendingSignOut = PendingSignOut(offset: signOutOffset, since: now)
            signedOut = false
        }
        guard let pendingSignOut, now.timeIntervalSince(pendingSignOut.since) >= 3 else { return nil }
        self.pendingSignOut = nil
        lastReportedState = .loggedOff
        lastSignOutOffset = signOutOffset
        signedOut = true

        let previous = before.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .dropLast().last
        let previousStatus = previous.flatMap { Self.safeStatus(redactor.redact(String($0))) }
        guard let currentStatus = Self.safeStatus(redactor.redact(String(current))) else { return nil }
        return [previousStatus, currentStatus].compactMap { $0 }.joined(separator: " / ")
    }

    private static func safeStatus(_ text: String) -> String? {
        guard let range = text.range(
            of: #"\[Logged (?:On|Off),[ \t]*[0-9]{1,3},[ \t]*[0-9]{1,3}[ \t]*\]"#,
            options: .regularExpression) else { return nil }
        return String(text[range])
    }
}
