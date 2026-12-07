import CoreVideo
import IOSurface
import Metal
import XCTest
@testable import BasaltCore

final class RuntimeStereoComposerTests: XCTestCase {
    private final class FrameStore: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [RuntimeStereoComposer.ComposedFrame] = []

        func append(_ frame: RuntimeStereoComposer.ComposedFrame?) {
            guard let frame else { return }
            lock.lock()
            frames.append(frame)
            lock.unlock()
        }

        func first() -> RuntimeStereoComposer.ComposedFrame? {
            lock.lock()
            defer { lock.unlock() }
            return frames.first
        }

        func removeAll() {
            lock.lock()
            frames.removeAll()
            lock.unlock()
        }
    }

    private func pixelBuffer(b: UInt8, g: UInt8, r: UInt8, a: UInt8) throws
        -> CVPixelBuffer
    {
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var maybeBuffer: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                nil, 1, 1, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary, &maybeBuffer),
            kCVReturnSuccess)
        let buffer = try XCTUnwrap(maybeBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        bytes[0] = b
        bytes[1] = g
        bytes[2] = r
        bytes[3] = a
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    func testQuadClipCoordinatesUseEyeOffsetAndAsymmetricFov() {
        let pose = RuntimeLink.QuadPose(
            orientation: SIMD4(0, 0, 0, 1), position: SIMD3(0.1, 0, -2))
        let corners = RuntimeStereoComposer.quadCorners(
            pose: pose, size: SIMD2(2, 1), fov: SIMD4(-atan(0.5), atan(1.5), atan(1), -atan(1)))
        XCTAssertEqual(corners.count, 4)
        XCTAssertEqual(corners[0].x / corners[0].w, -0.95, accuracy: 0.0001)
        XCTAssertEqual(corners[1].x / corners[1].w, 0.05, accuracy: 0.0001)
        XCTAssertEqual(corners[0].y / corners[0].w, 0.25, accuracy: 0.0001)
        XCTAssertEqual(corners[3].y / corners[3].w, -0.25, accuracy: 0.0001)

        let tilted = RuntimeLink.QuadPose(
            orientation: SIMD4(0, sin(Float.pi / 8), 0, cos(Float.pi / 8)),
            position: pose.position)
        let tiltedCorners = RuntimeStereoComposer.quadCorners(
            pose: tilted, size: SIMD2(2, 1), fov: SIMD4(-0.75, 0.75, 0.75, -0.75))
        XCTAssertLessThan(tiltedCorners[0].w, tiltedCorners[1].w)
    }

    func testQuadLayerOrderVisibilityAndSRGBBlend() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let composer = try RuntimeStereoComposer(perEyeWidth: 1, height: 1)
        let blue = try pixelBuffer(b: 255, g: 0, r: 0, a: 0)
        let red = try pixelBuffer(b: 0, g: 0, r: 128, a: 128)
        let pose = RuntimeLink.QuadPose(
            orientation: SIMD4(0, 0, 0, 1), position: SIMD3(0, 0, -1))
        func quad(_ buffer: CVPixelBuffer, flags: UInt32, visibility: UInt32) throws
            -> RuntimeLink.FrameQuad
        {
            let surface = try XCTUnwrap(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue())
            return RuntimeLink.FrameQuad(
                image: RuntimeLink.FrameView(
                    swapchainId: 1, dxgiFormat: 91, imageIndex: 0, imageArrayIndex: 0,
                    rect: (0, 0, 1, 1), surface: surface),
                geometry: RuntimeLink.QuadGeometry(
                    flags: flags, visibility: visibility, size: SIMD2(2, 2), poses: [pose, pose]))
        }
        let fov = SIMD4<Float>(-0.7, 0.7, 0.7, -0.7)
        let quads = [try quad(blue, flags: 0, visibility: 1),
                     try quad(red, flags: 6, visibility: 0)]
        let outputs = FrameStore()
        let completed = expectation(description: "quad-only Metal composition")
        XCTAssertTrue(composer.composeAsync(frame: RuntimeLink.Frame(
            frameNumber: 1, displayTime: 1, questTrackingTimestampNanoseconds: 1,
            views: [], fovs: [fov, fov], quads: quads
        )) { frame in
            outputs.append(frame)
            completed.fulfill()
        })
        wait(for: [completed], timeout: 2)
        let result = try XCTUnwrap(outputs.first()?.pixelBuffer)
        CVPixelBufferLockBaseAddress(result, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(result, .readOnly) }
        let pixels = CVPixelBufferGetBaseAddress(result)!.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(Double(pixels[0]), 187, accuracy: 2)
        XCTAssertEqual(Double(pixels[2]), 93, accuracy: 2)
        XCTAssertEqual(pixels[3], 255)
        XCTAssertEqual(pixels[4], 0)
        XCTAssertEqual(Double(pixels[6]), 93, accuracy: 2)
        XCTAssertEqual(pixels[7], 255)
    }

    func testQuadBlendsOverProjectionWithoutMultiplyingPremultipliedRGB() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let composer = try RuntimeStereoComposer(perEyeWidth: 1, height: 1)
        let projection = try pixelBuffer(b: 255, g: 0, r: 0, a: 0)
        let overlay = try pixelBuffer(b: 0, g: 0, r: 128, a: 128)
        func view(_ buffer: CVPixelBuffer) throws -> RuntimeLink.FrameView {
            RuntimeLink.FrameView(
                swapchainId: 1, dxgiFormat: 87, imageIndex: 0, imageArrayIndex: 0,
                rect: (0, 0, 1, 1),
                surface: try XCTUnwrap(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()))
        }
        let eye = try view(projection)
        let pose = RuntimeLink.QuadPose(
            orientation: SIMD4(0, 0, 0, 1), position: SIMD3(0, 0, -1))
        let quad = RuntimeLink.FrameQuad(
            image: try view(overlay),
            geometry: RuntimeLink.QuadGeometry(
                flags: 2, visibility: 2, size: SIMD2(2, 2), poses: [pose, pose]))
        let fov = SIMD4<Float>(-0.7, 0.7, 0.7, -0.7)
        let outputs = FrameStore()
        let completed = expectation(description: "projection and quad Metal composition")
        XCTAssertTrue(composer.composeAsync(frame: RuntimeLink.Frame(
            frameNumber: 1, displayTime: 1, questTrackingTimestampNanoseconds: 1,
            views: [eye, eye], fovs: [fov, fov], quads: [quad]
        )) { frame in
            outputs.append(frame)
            completed.fulfill()
        })
        wait(for: [completed], timeout: 2)
        let result = try XCTUnwrap(outputs.first()?.pixelBuffer)
        CVPixelBufferLockBaseAddress(result, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(result, .readOnly) }
        let pixels = CVPixelBufferGetBaseAddress(result)!.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(pixels[0], 255)
        XCTAssertEqual(pixels[2], 0)
        XCTAssertEqual(Double(pixels[4]), 187, accuracy: 2)
        XCTAssertEqual(Double(pixels[6]), 188, accuracy: 2)
        XCTAssertEqual(pixels[7], 255)
    }

    func testOpaqueProjectionPreservesRGBWhenSourceAlphaIsZero() throws {
        let composer = try RuntimeStereoComposer(perEyeWidth: 1, height: 1)
        let left = try pixelBuffer(b: 0, g: 0, r: 255, a: 0)
        let right = try pixelBuffer(b: 0, g: 255, r: 0, a: 0)
        let completed = expectation(description: "asynchronous Metal composition")
        let outputs = FrameStore()
        XCTAssertTrue(composer.composeAsync(
            left: try XCTUnwrap(CVPixelBufferGetIOSurface(left)?.takeUnretainedValue()),
            right: try XCTUnwrap(CVPixelBufferGetIOSurface(right)?.takeUnretainedValue())
        ) { frame in
            outputs.append(frame)
            completed.fulfill()
        })
        wait(for: [completed], timeout: 2)
        let pixelBuffer = try XCTUnwrap(outputs.first()?.pixelBuffer)

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let bytes = CVPixelBufferGetBaseAddress(pixelBuffer)!
            .assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[2], 240)
        XCTAssertLessThan(bytes[1], 15)
        XCTAssertGreaterThan(bytes[3], 240)
        XCTAssertGreaterThan(bytes[5], 240)
        XCTAssertLessThan(bytes[6], 15)
        XCTAssertGreaterThan(bytes[7], 240)
    }

    func testRGBAIOSurfacesComposeToBGRAWithoutColorConversion() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device")
        }
        let composer = try RuntimeStereoComposer(perEyeWidth: 1, height: 1)
        let completed = expectation(description: "RGBA IOSurface composition")
        let outputs = FrameStore()

        func surface(r: UInt8, g: UInt8, b: UInt8, a: UInt8) throws -> IOSurfaceRef {
            let bytesPerRow = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, 4)
            let properties: [CFString: Any] = [
                kIOSurfaceWidth: 1,
                kIOSurfaceHeight: 1,
                kIOSurfaceBytesPerElement: 4,
                kIOSurfaceBytesPerRow: bytesPerRow,
                kIOSurfacePixelFormat: kCVPixelFormatType_32RGBA,
            ]
            let surface = try XCTUnwrap(IOSurfaceCreate(properties as CFDictionary))
            XCTAssertEqual(IOSurfaceLock(surface, [], nil), 0)
            let bytes = try XCTUnwrap(IOSurfaceGetBaseAddress(surface))
                .assumingMemoryBound(to: UInt8.self)
            bytes[0] = r
            bytes[1] = g
            bytes[2] = b
            bytes[3] = a
            XCTAssertEqual(IOSurfaceUnlock(surface, [], nil), 0)
            return surface
        }

        // Drop the caller's source references before waiting for GPU completion.
        try autoreleasepool {
            let left = try surface(r: 32, g: 96, b: 160, a: 0)
            let right = try surface(r: 210, g: 70, b: 15, a: 17)
            XCTAssertTrue(composer.composeAsync(left: left, right: right) { frame in
                outputs.append(frame)
                completed.fulfill()
            })
        }
        wait(for: [completed], timeout: 2)
        let output = try XCTUnwrap(outputs.first()?.pixelBuffer)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(output), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(output, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(output))
            .assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: bytes, count: 8)),
                       [160, 96, 32, 255, 15, 70, 210, 255])
    }

    func testEyeRectsCropASharedSideBySideImage() throws {
        let composer = try RuntimeStereoComposer(perEyeWidth: 1, height: 1)
        // One image holding both eyes: left half blue, right half red.
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var maybeSource: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                nil, 2, 1, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary, &maybeSource),
            kCVReturnSuccess)
        let source = try XCTUnwrap(maybeSource)
        CVPixelBufferLockBaseAddress(source, [])
        let sourceBytes = CVPixelBufferGetBaseAddress(source)!
            .assumingMemoryBound(to: UInt8.self)
        sourceBytes[0] = 255
        sourceBytes[1] = 0
        sourceBytes[2] = 0
        sourceBytes[3] = 255
        sourceBytes[4] = 0
        sourceBytes[5] = 0
        sourceBytes[6] = 255
        sourceBytes[7] = 255
        CVPixelBufferUnlockBaseAddress(source, [])

        let completed = expectation(description: "cropped composition")
        let outputs = FrameStore()
        XCTAssertTrue(composer.composeAsync(
            left: source, right: source,
            leftRect: SIMD4<Float>(0, 0, 1, 1),
            rightRect: SIMD4<Float>(1, 0, 1, 1)
        ) { frame in
            outputs.append(frame)
            completed.fulfill()
        })
        wait(for: [completed], timeout: 2)
        let composed = try XCTUnwrap(outputs.first()?.pixelBuffer)

        CVPixelBufferLockBaseAddress(composed, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(composed, .readOnly) }
        let bytes = CVPixelBufferGetBaseAddress(composed)!
            .assumingMemoryBound(to: UInt8.self)
        // Each eye samples its own rect instead of the whole image.
        XCTAssertGreaterThan(bytes[0], 240)
        XCTAssertLessThan(bytes[2], 15)
        XCTAssertLessThan(bytes[4], 15)
        XCTAssertGreaterThan(bytes[6], 240)
    }

    func testSourceRectKeepsAFlippedAxis() {
        // OpenComposite passes an OpenVR game's flipped bounds as a rect that
        // starts at the far edge with a negative extent.
        XCTAssertEqual(RuntimeStereoComposer.sourceRect((x: 0, y: 1408, width: 1344, height: -1408)),
                       SIMD4<Float>(0, 1408, 1344, -1408))
        XCTAssertEqual(RuntimeStereoComposer.sourceRect((x: 672, y: 0, width: 672, height: 704)),
                       SIMD4<Float>(672, 0, 672, 704))
        // A zero extent means the whole image.
        XCTAssertEqual(RuntimeStereoComposer.sourceRect((x: 0, y: 0, width: 0, height: 0)), SIMD4<Float>(0, 0, 0, 0))
        XCTAssertEqual(RuntimeStereoComposer.sourceRect((x: 5, y: 5, width: 10, height: 0)), SIMD4<Float>(0, 0, 0, 0))
    }

    func testAFlippedEyeRectShowsTheImageTheRightWayUp() throws {
        let composer = try RuntimeStereoComposer(perEyeWidth: 1, height: 2)
        // A one-pixel-wide image: blue on top, red below.
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var maybeSource: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                nil, 1, 2, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary, &maybeSource),
            kCVReturnSuccess)
        let source = try XCTUnwrap(maybeSource)
        CVPixelBufferLockBaseAddress(source, [])
        let sourceBytes = CVPixelBufferGetBaseAddress(source)!
            .assumingMemoryBound(to: UInt8.self)
        let sourceRow = CVPixelBufferGetBytesPerRow(source)
        for (offset, value) in [UInt8(255), 0, 0, 255].enumerated() { sourceBytes[offset] = value }
        for (offset, value) in [UInt8(0), 0, 255, 255].enumerated() { sourceBytes[sourceRow + offset] = value }
        CVPixelBufferUnlockBaseAddress(source, [])

        let completed = expectation(description: "flipped composition")
        let outputs = FrameStore()
        // The left eye's rect is flipped vertically; the right eye's is not.
        XCTAssertTrue(composer.composeAsync(
            left: source, right: source,
            leftRect: RuntimeStereoComposer.sourceRect((x: 0, y: 2, width: 1, height: -2)),
            rightRect: RuntimeStereoComposer.sourceRect((x: 0, y: 0, width: 1, height: 2))
        ) { frame in
            outputs.append(frame)
            completed.fulfill()
        })
        wait(for: [completed], timeout: 2)
        let composed = try XCTUnwrap(outputs.first()?.pixelBuffer)

        CVPixelBufferLockBaseAddress(composed, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(composed, .readOnly) }
        let bytes = CVPixelBufferGetBaseAddress(composed)!
            .assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(composed)
        // BGRA: blue is byte 0, red byte 2. The flipped left eye shows red on top.
        XCTAssertGreaterThan(bytes[2], 240, "left eye, top")
        XCTAssertLessThan(bytes[0], 15, "left eye, top")
        XCTAssertGreaterThan(bytes[row + 0], 240, "left eye, bottom")
        XCTAssertLessThan(bytes[row + 2], 15, "left eye, bottom")
        // The right eye keeps blue on top.
        XCTAssertGreaterThan(bytes[4], 240, "right eye, top")
        XCTAssertLessThan(bytes[6], 15, "right eye, top")
        XCTAssertGreaterThan(bytes[row + 6], 240, "right eye, bottom")
    }

    func testCompositionHasStrictTwoFrameBoundAndReusesReleasedSlot() throws {
        let composer = try RuntimeStereoComposer(perEyeWidth: 1, height: 1)
        let source = try pixelBuffer(b: 0, g: 0, r: 0, a: 255)
        let outputs = FrameStore()
        let firstTwo = expectation(description: "first two frames complete")
        firstTwo.expectedFulfillmentCount = RuntimeStereoComposer.maximumFramesInFlight

        for _ in 0..<RuntimeStereoComposer.maximumFramesInFlight {
            XCTAssertTrue(composer.composeAsync(left: source, right: source) { frame in
                outputs.append(frame)
                firstTwo.fulfill()
            })
        }
        XCTAssertFalse(composer.composeAsync(left: source, right: source) { _ in
            XCTFail("a third in-flight frame must not be admitted")
        })
        wait(for: [firstTwo], timeout: 2)

        outputs.removeAll()
        let reused = expectation(description: "released slot is reusable")
        XCTAssertTrue(composer.composeAsync(left: source, right: source) { frame in
            XCTAssertNotNil(frame)
            reused.fulfill()
        })
        wait(for: [reused], timeout: 2)
    }
}
