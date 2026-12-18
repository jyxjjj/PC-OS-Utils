import AVFoundation
import MetalKit
import VideoToolbox

private func check(_ status: OSStatus) throws {
    if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
}

private final class Movie {
    let writer: AVAssetWriter
    var input: AVAssetWriterInput.SampleBufferReceiver?
    var frames = 0

    init(url: URL) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    }

    func append(_ sample: CMSampleBuffer) throws {
        if input == nil {
            let track = AVAssetWriterInput(
                mediaType: .video, outputSettings: nil,
                sourceFormatHint: CMSampleBufferGetFormatDescription(sample))
            track.mediaTimeScale = 120
            let receiver = writer.inputReceiver(for: track)
            try writer.start()
            input = receiver
            writer.startSession(atSourceTime: .zero)
        }
        nonisolated(unsafe) let copy = try CMSampleBuffer(copying: sample)
        let ready = CMReadySampleBuffer(unsafeBuffer: copy)
        while try !input!.appendImmediately(ready) {
            Thread.sleep(forTimeInterval: 0.001)
        }
        frames += 1
    }

    func cancel() {
        guard input != nil, writer.status != .completed else { return }
        writer.cancelWriting()
        if writer.status == .failed, unlink(writer.outputURL.path(percentEncoded: false)) != 0, errno != ENOENT {
            perror("Failed to remove incomplete recording")
        }
    }

    func finish() throws {
        guard frames == 1200 else { throw CocoaError(.fileWriteUnknown) }
        input!.finish()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if let error = writer.error { throw error }
    }
}

private func scheduleReadings(gpu: io_service_t, start: Double) -> [() -> HardwareSample] {
    let sampling = DispatchQueue(label: "Jarvis.sampling", qos: .userInitiated)
    return (0 ..< 10).map { second -> () -> HardwareSample in
        var sample: HardwareSample!
        let task = DispatchWorkItem {
            let remaining = start + Double(second) - CACurrentMediaTime()
            if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
            sample = HardwareSample(gpu: gpu)
        }
        sampling.async(execute: task)
        return {
            task.wait()
            return sample
        }
    }
}

@MainActor
func recordBoot(_ hud: HUD, hlg: Bool, full: Bool) throws {
    let timestamp = DateFormatter()
    timestamp.locale = Locale(identifier: "en_US_POSIX")
    timestamp.dateFormat = "yyyyMMdd-HHmmss"
    let transfer = hlg ? "HLG" : "PQ"
    let range = full ? "Full" : "Limited"
    let filename = "\(transfer)-\(range)-\(timestamp.string(from: Date())).mp4"
    let url = URL.moviesDirectory.appending(path: filename)
    let movie = try Movie(url: url)
    defer { movie.cancel() }
    let renderer = hud.renderer!
    let device = renderer.device
    let library = try embeddedLibrary(device: device, section: "__recording")
    let linearize = try device.makeComputePipelineState(function: requireResource(library.makeFunction(name: "linearize"), "linearize"))
    let constants = MTLFunctionConstantValues()
    var useHLG = hlg
    var fullRange = full
    constants.setConstantValue(&useHLG, type: .bool, index: 0)
    constants.setConstantValue(&fullRange, type: .bool, index: 1)
    let function = try library.makeFunction(name: "encodeVideo", constantValues: constants)
    let pipeline = try device.makeComputePipelineState(function: function)
    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba16Float,
        width: 6016, height: 3384, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead, .shaderWrite]
    desc.storageMode = .private
    let image = requireResource(device.makeTexture(descriptor: desc), "recording texture")
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = image
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)

    var cache: CVMetalTextureCache?
    try check(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache))
    let format = full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    let attributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: format,
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
    ]
    let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
    var encoder: VTCompressionSession?
    try check(
        VTCompressionSessionCreate(
            allocator: nil, width: 3840, height: 2160, codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: attributes as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: { @Sendable ref, _, status, _, sample in
                let movie = Unmanaged<Movie>.fromOpaque(ref!).takeUnretainedValue()
                do {
                    try check(status)
                    guard let sample else { throw CocoaError(.fileWriteUnknown) }
                    try movie.append(sample)
                } catch {
                    movie.cancel()
                    fail("Recording failed: \(error.localizedDescription)")
                }
            }, refcon: Unmanaged.passUnretained(movie).toOpaque(), compressionSessionOut: &encoder))
    let session = encoder!
    defer { VTCompressionSessionInvalidate(session) }
    let settings: [(CFString, CFTypeRef)] = [
        (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel),
        (kVTCompressionPropertyKey_ExpectedFrameRate, 120 as NSNumber),
        (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
        (kVTCompressionPropertyKey_RealTime, kCFBooleanFalse),
        (kVTCompressionPropertyKey_MaxKeyFrameInterval, 240 as NSNumber),
        (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020),
        (kVTCompressionPropertyKey_TransferFunction, hlg ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
        (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020),
        (kVTCompressionPropertyKey_ConstantBitRate, 64_000_000 as NSNumber),
    ]
    for (key, value) in settings { try check(VTSessionSetProperty(session, key: key, value: value)) }
    try check(VTCompressionSessionPrepareToEncodeFrames(session))
    let pool = requireResource(VTCompressionSessionGetPixelBufferPool(session), "video pixel buffer pool")
    let tick = CMTime(value: 1, timescale: 120)
    let start = CACurrentMediaTime()
    let readings = scheduleReadings(gpu: hud.gpu, start: start)
    hud.start = start
    hud.lastFrame = hud.start
    var pending = [(command: MTLCommandBuffer, submit: () throws -> Void)]()
    defer { pending.last?.command.waitUntilCompleted() }
    for i in 0 ..< 1200 {
        if i % 120 == 0 {
            hud.sample(readings[i / 120]())
        }
        try autoreleasepool {
            var buffer: CVPixelBuffer?
            try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer))
            let pixel = buffer!
            func plane(_ index: Int, _ format: MTLPixelFormat) throws -> CVMetalTexture {
                var texture: CVMetalTexture?
                try check(
                    CVMetalTextureCacheCreateTextureFromImage(
                        nil, cache!, pixel, nil, format,
                        CVPixelBufferGetWidthOfPlane(pixel, index), CVPixelBufferGetHeightOfPlane(pixel, index),
                        index, &texture))
                return texture!
            }
            let y = try plane(0, .r16Unorm)
            let uv = try plane(1, .rg16Unorm)
            let time = CMTime(value: Int64(i), timescale: 120)
            let frame = hud.prepareFrame(now: hud.start + time.seconds, pixels: image.width)
            let cmd = renderer.encode(pass, frame)
            guard let linear = cmd.makeComputeCommandEncoder() else { throw CocoaError(.fileWriteUnknown) }
            linear.setComputePipelineState(linearize)
            linear.setTexture(image, index: 0)
            linear.dispatchThreads(
                MTLSize(width: image.width, height: image.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            linear.endEncoding()
            guard let compute = cmd.makeComputeCommandEncoder() else { throw CocoaError(.fileWriteUnknown) }
            compute.setComputePipelineState(pipeline)
            compute.setTexture(image, index: 0)
            compute.setTexture(CVMetalTextureGetTexture(y), index: 1)
            compute.setTexture(CVMetalTextureGetTexture(uv), index: 2)
            compute.dispatchThreads(
                MTLSize(width: 1920, height: 1080, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            compute.endEncoding()
            cmd.commit()
            pending.append((cmd, {
                withExtendedLifetime((y, uv)) {
                    if cmd.status != .completed { cmd.waitUntilCompleted() }
                }
                if let error = cmd.error { throw error }
                try check(
                    VTCompressionSessionEncodeFrame(
                        session, imageBuffer: pixel, presentationTimeStamp: time,
                        duration: tick, frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil))
            }))
            if pending.count == Renderer.frameCount {
                try pending.removeFirst().submit()
            }
        }
    }
    while !pending.isEmpty { try pending.removeFirst().submit() }
    try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
    try movie.finish()
}
