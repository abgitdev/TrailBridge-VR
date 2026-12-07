import CoreVideo
import Foundation
import IOSurface
import Metal
import simd

/// Composes the OpenXR runtime's two per-eye images into ALVR's side-by-side
/// stereo layout. Unlike `StereoFrameComposer` (which centers a duplicated
/// desktop using IPD/FOV calibration), each game image already bakes its
/// eye's projection, so each one simply fills its half of the output.
public final class RuntimeStereoComposer: @unchecked Sendable {
    /// Keeps a preallocated compositor output unavailable until its downstream
    /// consumer (VideoToolbox in production) has finished with it.
    public final class ComposedFrame: @unchecked Sendable {
        fileprivate let output: Output
        private weak var composer: RuntimeStereoComposer?

        public var pixelBuffer: CVPixelBuffer { output.pixelBuffer }

        fileprivate init(output: Output, composer: RuntimeStereoComposer) {
            self.output = output
            self.composer = composer
        }

        deinit { composer?.recycle(output) }
    }

    /// A preallocated output and its Metal view, both made once at init.
    fileprivate struct Output {
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture
        let overlayTarget: MTLTexture
    }

    /// Retains the backing storage and, for BGRA, the CoreVideo texture view.
    private struct Source {
        let surface: IOSurfaceRef?
        let pixelBuffer: CVPixelBuffer?
        let cvTexture: CVMetalTexture?
        let texture: MTLTexture
    }

    public static let maximumFramesInFlight = 2

    public let perEyeWidth: Int
    public let height: Int
    public var outputWidth: Int { perEyeWidth * 2 }

    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let quadPipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let completionQueue = DispatchQueue(
        label: "basalt.runtime-stereo-composer.completions")
    private let outputLock = NSLock()
    /// Preallocated outputs not currently in composition or downstream use.
    private var availableOutputs: [Output] = []

    public init(perEyeWidth: Int, height: Int) throws {
        guard perEyeWidth > 0, height > 0 else {
            throw BasaltError("Invalid stereo output dimensions")
        }
        self.perEyeWidth = perEyeWidth
        self.height = height
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            throw BasaltError("Metal is unavailable for runtime stereo composition")
        }
        let source = """
        #include <metal_stdlib>
        using namespace metal;

        kernel void composeOpaqueStereo(
            texture2d<float, access::sample> left [[texture(0)]],
            texture2d<float, access::sample> right [[texture(1)]],
            texture2d<float, access::write> output [[texture(2)]],
            constant float4& leftRect [[buffer(0)]],
            constant float4& rightRect [[buffer(1)]],
            uint2 position [[thread_position_in_grid]])
        {
            if (position.x >= output.get_width() ||
                position.y >= output.get_height()) {
                return;
            }
            constexpr sampler linearSampler(
                coord::normalized, address::clamp_to_edge, filter::linear);
            const uint eyeWidth = output.get_width() / 2;
            const bool rightEye = position.x >= eyeWidth;
            const uint localX = rightEye ? position.x - eyeWidth : position.x;
            const float2 localUv = float2(
                (float(localX) + 0.5f) / float(eyeWidth),
                (float(position.y) + 0.5f) / float(output.get_height()));
            // OpenXR gives each eye a pixel rect inside the submitted image (a
            // UE4 title sends both eyes as one wide texture), so sample only
            // that rect and stretch it to fill the eye. A negative extent
            // flips that axis: the rect then starts at its far edge. A
            // zero-sized rect means the view covers the whole image.
            const float4 rect = rightEye ? rightRect : leftRect;
            const float2 sourceSize = rightEye
                ? float2(float(right.get_width()), float(right.get_height()))
                : float2(float(left.get_width()), float(left.get_height()));
            const float2 uv = (rect.z != 0.0f && rect.w != 0.0f)
                ? (rect.xy + localUv * rect.zw) / sourceSize
                : localUv;
            const float3 rgb = rightEye
                ? right.sample(linearSampler, uv).rgb
                : left.sample(linearSampler, uv).rgb;
            output.write(float4(rgb, 1.0f), position);
        }

        struct QuadVertex {
            float4 position [[position]];
            float2 uv;
        };

        vertex QuadVertex quadVertex(
            uint vertexID [[vertex_id]], constant float4* corners [[buffer(0)]])
        {
            return {corners[vertexID], float2(vertexID & 1, vertexID >> 1)};
        }

        fragment float4 quadFragment(
            QuadVertex input [[stage_in]], texture2d<float> image [[texture(0)]],
            constant float4& rect [[buffer(0)]], constant uint& flags [[buffer(1)]])
        {
            constexpr sampler linearSampler(
                coord::normalized, address::clamp_to_edge, filter::linear);
            const float2 dimensions = float2(image.get_width(), image.get_height());
            const float2 end = rect.xy + rect.zw;
            const float2 pixel = clamp(rect.xy + input.uv * rect.zw,
                min(rect.xy, end) + 0.5f, max(rect.xy, end) - 0.5f);
            float4 color = image.sample(linearSampler, pixel / dimensions);
            if ((flags & 2u) == 0u) {
                color.a = 1.0f;
            } else if ((flags & 4u) != 0u) {
                color.rgb *= color.a;
            }
            return color;
        }
        """
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: source, options: nil)
        } catch {
            throw BasaltError("Could not compile runtime stereo compositor: \(error)")
        }
        guard let function = library.makeFunction(name: "composeOpaqueStereo") else {
            throw BasaltError("Runtime stereo compositor function is missing")
        }
        do {
            pipeline = try device.makeComputePipelineState(function: function)
        } catch {
            throw BasaltError("Could not create runtime stereo compositor: \(error)")
        }
        let quadDescriptor = MTLRenderPipelineDescriptor()
        quadDescriptor.vertexFunction = library.makeFunction(name: "quadVertex")
        quadDescriptor.fragmentFunction = library.makeFunction(name: "quadFragment")
        let color = quadDescriptor.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm_srgb
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        quadPipeline = try device.makeRenderPipelineState(descriptor: quadDescriptor)
        self.commandQueue = commandQueue

        var maybeTextureCache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(
            nil, nil, device, nil, &maybeTextureCache)
        guard cacheStatus == kCVReturnSuccess, let textureCache = maybeTextureCache else {
            throw BasaltError("CVMetalTextureCacheCreate failed (\(cacheStatus))")
        }
        self.textureCache = textureCache

        // The fixed outputs below are the reuse mechanism, so they are
        // created directly rather than drawn from a pixel-buffer pool.
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        for _ in 0..<Self.maximumFramesInFlight {
            var maybeOutput: CVPixelBuffer?
            let outputStatus = CVPixelBufferCreate(
                nil, perEyeWidth * 2, height, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary, &maybeOutput)
            guard outputStatus == kCVReturnSuccess, let output = maybeOutput else {
                throw BasaltError(
                    "Could not preallocate stereo compositor output (\(outputStatus))")
            }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: outputWidth, height: height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = [.shaderWrite, .renderTarget, .pixelFormatView]
            guard let surface = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue(),
                  let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0),
                  let overlayTarget = texture.makeTextureView(pixelFormat: .bgra8Unorm_srgb)
            else {
                throw BasaltError("Could not create Metal views of the compositor output")
            }
            availableOutputs.append(
                Output(pixelBuffer: output, texture: texture, overlayTarget: overlayTarget))
        }
    }

    private static func metalTexture(
        for buffer: CVPixelBuffer, in cache: CVMetalTextureCache
    ) -> (CVMetalTexture, MTLTexture)? {
        var maybeTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, .bgra8Unorm,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),
            0, &maybeTexture)
        guard status == kCVReturnSuccess,
              let cvTexture = maybeTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else {
            return nil
        }
        return (cvTexture, texture)
    }

    private func source(for buffer: CVPixelBuffer) -> Source? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let (cvTexture, texture) = Self.metalTexture(for: buffer, in: textureCache)
        else { return nil }
        return Source(surface: nil, pixelBuffer: buffer, cvTexture: cvTexture, texture: texture)
    }

    private func source(for surface: IOSurfaceRef) -> Source? {
        switch IOSurfaceGetPixelFormat(surface) {
        case kCVPixelFormatType_32BGRA:
            var maybeBuffer: Unmanaged<CVPixelBuffer>?
            guard CVPixelBufferCreateWithIOSurface(
                nil, surface, nil, &maybeBuffer) == kCVReturnSuccess,
                  let buffer = maybeBuffer?.takeRetainedValue() else { return nil }
            return source(for: buffer)
        case kCVPixelFormatType_32RGBA:
            // CoreVideo cannot wrap DXMT's RGBA layout. Metal can read the
            // IOSurface directly; use UNORM for raw passthrough, including
            // sRGB swapchains, just as the BGRA cache path does.
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface),
                mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = commandQueue.device.makeTexture(
                descriptor: descriptor, iosurface: surface, plane: 0) else { return nil }
            return Source(surface: surface, pixelBuffer: nil, cvTexture: nil, texture: texture)
        default:
            return nil
        }
    }

    /// An eye's pixel rect from the runtime as `composeAsync` takes it. A
    /// negative extent flips that axis, as OpenComposite passes an OpenVR
    /// game's flipped texture bounds. A zero extent yields the zero rect,
    /// which samples the whole image.
    public static func sourceRect(
        _ rect: (x: Int32, y: Int32, width: Int32, height: Int32)
    ) -> SIMD4<Float> {
        guard rect.width != 0, rect.height != 0 else { return SIMD4<Float>(0, 0, 0, 0) }
        return SIMD4<Float>(Float(rect.x), Float(rect.y), Float(rect.width), Float(rect.height))
    }

    /// Scales each eye to fill its half without blocking the runtime-link
    /// receive queue. At most two output surfaces can be in composition or
    /// downstream encoding at once; callers drop a new frame when this method
    /// returns false instead of extending latency.
    ///
    /// `completion` runs in command-buffer order after Metal has finished
    /// reading both source IOSurfaces. Retain the returned `ComposedFrame`
    /// until the encoder callback fires so its preallocated output slot cannot
    /// be overwritten while VideoToolbox is still consuming it.
    @discardableResult
    public func composeAsync(
        left: CVPixelBuffer,
        right: CVPixelBuffer,
        leftRect: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0),
        rightRect: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0),
        completion: @escaping @Sendable (ComposedFrame?) -> Void
    ) -> Bool {
        composeAsync(
            left: source(for: left), right: source(for: right),
            leftRect: leftRect, rightRect: rightRect, completion: completion)
    }

    /// Accepts runtime surfaces without requiring CoreVideo to wrap RGBA.
    @discardableResult
    public func composeAsync(
        left: IOSurfaceRef,
        right: IOSurfaceRef,
        leftRect: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0),
        rightRect: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0),
        completion: @escaping @Sendable (ComposedFrame?) -> Void
    ) -> Bool {
        composeAsync(
            left: source(for: left), right: source(for: right),
            leftRect: leftRect, rightRect: rightRect, completion: completion)
    }

    @discardableResult
    public func composeAsync(
        frame: RuntimeLink.Frame,
        completion: @escaping @Sendable (ComposedFrame?) -> Void
    ) -> Bool {
        let left = frame.views.first
        let right = frame.views.last
        return composeAsync(
            left: left.flatMap { source(for: $0.surface) },
            right: right.flatMap { source(for: $0.surface) },
            leftRect: left.map { Self.sourceRect($0.rect) } ?? .zero,
            rightRect: right.map { Self.sourceRect($0.rect) } ?? .zero,
            frame: frame, completion: completion)
    }

    static func quadCorners(
        pose: RuntimeLink.QuadPose, size: SIMD2<Float>, fov: SIMD4<Float>
    ) -> [SIMD4<Float>] {
        let rotation = simd_quatf(vector: simd_normalize(pose.orientation))
        let facing = rotation.act(SIMD3<Float>(0, 0, 1))
        guard simd_dot(facing, pose.position) < 0 else { return [] }
        let left = tan(fov.x)
        let right = tan(fov.y)
        let top = tan(fov.z)
        let bottom = tan(fov.w)
        return [SIMD2<Float>(-1, 1), SIMD2<Float>(1, 1),
                SIMD2<Float>(-1, -1), SIMD2<Float>(1, -1)].map { corner in
            let local = corner * size * 0.5
            let point = pose.position + rotation.act(SIMD3<Float>(local.x, local.y, 0))
            let depth = -point.z
            return SIMD4(
                (2 * point.x - (right + left) * depth) / (right - left),
                (2 * point.y - (top + bottom) * depth) / (top - bottom),
                depth - 0.001, depth)
        }
    }

    private func overlay(
        _ frame: RuntimeLink.Frame, on output: Output, commandBuffer: MTLCommandBuffer
    ) -> Bool {
        let device = commandQueue.device
        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]!
        attachment.texture = output.overlayTarget
        attachment.loadAction = frame.views.isEmpty ? .clear : .load
        attachment.clearColor = MTLClearColorMake(0, 0, 0, 1)
        attachment.storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass)
        else { return false }
        defer { encoder.endEncoding() }
        encoder.setRenderPipelineState(quadPipeline)
        for quad in frame.quads {
            let image = quad.image.surface
            let format: MTLPixelFormat
            switch quad.image.dxgiFormat {
            case 28: format = .rgba8Unorm
            case 29: format = .rgba8Unorm_srgb
            case 87: format = .bgra8Unorm
            case 91: format = .bgra8Unorm_srgb
            default: return false
            }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: IOSurfaceGetWidth(image),
                height: IOSurfaceGetHeight(image), mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor, iosurface: image, plane: 0)
            else { return false }
            var rect = Self.sourceRect(quad.image.rect)
            var flags = quad.geometry.flags
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 0)
            encoder.setFragmentBytes(&flags, length: MemoryLayout.size(ofValue: flags), index: 1)
            for eye in 0..<2 where quad.geometry.visible(in: eye) {
                let corners = Self.quadCorners(
                    pose: quad.geometry.poses[eye], size: quad.geometry.size, fov: frame.fovs[eye])
                guard !corners.isEmpty else { continue }
                encoder.setViewport(MTLViewport(
                    originX: Double(eye * perEyeWidth), originY: 0,
                    width: Double(perEyeWidth), height: Double(height), znear: 0, zfar: 1))
                encoder.setScissorRect(MTLScissorRect(
                    x: eye * perEyeWidth, y: 0, width: perEyeWidth, height: height))
                corners.withUnsafeBytes { bytes in
                    encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
                }
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }
        return true
    }

    private func composeAsync(
        left: Source?, right: Source?,
        leftRect: SIMD4<Float>, rightRect: SIMD4<Float>,
        frame: RuntimeLink.Frame? = nil,
        completion: @escaping @Sendable (ComposedFrame?) -> Void
    ) -> Bool {
        guard let output = reserveOutput() else { return false }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            recycle(output)
            return false
        }
        if frame?.views.isEmpty != true {
            guard let left, let right,
                  let encoder = commandBuffer.makeComputeCommandEncoder() else {
                recycle(output)
                return false
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(left.texture, index: 0)
            encoder.setTexture(right.texture, index: 1)
            encoder.setTexture(output.texture, index: 2)
            var leftRectValue = leftRect
            var rightRectValue = rightRect
            encoder.setBytes(
                &leftRectValue, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setBytes(
                &rightRectValue, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            let threadWidth = pipeline.threadExecutionWidth
            let threadHeight = max(
                1, pipeline.maxTotalThreadsPerThreadgroup / threadWidth)
            encoder.dispatchThreads(
                MTLSize(width: outputWidth, height: height, depth: 1),
                threadsPerThreadgroup: MTLSize(
                    width: threadWidth, height: threadHeight, depth: 1))
            encoder.endEncoding()
        }
        if let frame, !frame.quads.isEmpty,
           !overlay(frame, on: output, commandBuffer: commandBuffer) {
            recycle(output)
            return false
        }
        // CVMetalTextureCacheCreateTextureFromImage requires callers to keep
        // each CVMetalTexture alive until the GPU finishes with it; the system
        // does not retain it. Hold both Sources until then, including the
        // RGBA MTLTextures and their IOSurfaces or the BGRA wrappers/buffers.
        // The reserved output stays alive through `output`.
        let gpuResources = (left, right)
        commandBuffer.addCompletedHandler { [weak self] buffer in
            withExtendedLifetime(gpuResources) {}
            guard let self else {
                completion(nil)
                return
            }
            self.completionQueue.async {
                guard buffer.status == .completed else {
                    self.recycle(output)
                    completion(nil)
                    return
                }
                completion(ComposedFrame(output: output, composer: self))
            }
        }
        commandBuffer.commit()
        return true
    }

    private func reserveOutput() -> Output? {
        outputLock.lock()
        defer { outputLock.unlock() }
        return availableOutputs.popLast()
    }

    fileprivate func recycle(_ output: Output) {
        outputLock.lock()
        availableOutputs.append(output)
        outputLock.unlock()
    }
}
