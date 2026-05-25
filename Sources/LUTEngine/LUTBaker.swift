import AVFoundation
import CoreImage
import CoreVideo

/// Processes a single video file by applying a 3D LUT through Core Image.
///
/// One instance can be reused across many videos — the `CIContext` and parsed
/// LUT data are the expensive bits and are constructed once.
public final class LUTBaker: @unchecked Sendable {
    private let lut: CubeLUT
    private let settings: EncoderSettings
    private let ciContext: CIContext

    public init(lut: CubeLUT, encoderSettings: EncoderSettings = .default) {
        self.lut = lut
        self.settings = encoderSettings
        // Disable implicit color management so the LUT operates on the source's
        // raw code values — matches ffmpeg `lut3d` and avoids fighting the LUT
        // with an extra Rec.709 → linear conversion on log-encoded footage.
        self.ciContext = CIContext(options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
            .useSoftwareRenderer: false,
        ])
    }

    public func process(
        input: URL,
        output: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let asset = AVURLAsset(url: input)

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw LUTEngineError.noVideoTrack(input)
        }
        let audioTrack = (try? await asset.loadTracks(withMediaType: .audio))?.first

        let (naturalSize, preferredTransform, nominalFrameRate) = try await {
            async let size = videoTrack.load(.naturalSize)
            async let xform = videoTrack.load(.preferredTransform)
            async let fps = videoTrack.load(.nominalFrameRate)
            return try await (size, xform, fps)
        }()
        let duration = try await asset.load(.duration)

        let outputWidth = Int(abs(naturalSize.width))
        let outputHeight = Int(abs(naturalSize.height))
        let fps = nominalFrameRate > 0 ? nominalFrameRate : 30

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw LUTEngineError.readerSetupFailed(underlying: error)
        }

        let videoReaderSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
        ]
        let videoReaderOutput = AVAssetReaderTrackOutput(
            track: videoTrack, outputSettings: videoReaderSettings
        )
        videoReaderOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoReaderOutput) else {
            throw LUTEngineError.readerSetupFailed(underlying: nil)
        }
        reader.add(videoReaderOutput)

        var audioReaderOutput: AVAssetReaderTrackOutput?
        var audioChannels = 2
        var audioSampleRate: Double = 48000
        if let audioTrack, settings.includeAudio {
            if let asbd = try? await audioTrack.load(.formatDescriptions).first
                .flatMap({ CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }) {
                audioChannels = Int(asbd.mChannelsPerFrame)
                audioSampleRate = asbd.mSampleRate
            }
            let ao = AVAssetReaderTrackOutput(
                track: audioTrack,
                outputSettings: settings.audioReaderSettings()
            )
            ao.alwaysCopiesSampleData = false
            guard reader.canAdd(ao) else {
                throw LUTEngineError.readerSetupFailed(underlying: nil)
            }
            reader.add(ao)
            audioReaderOutput = ao
        }

        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: output, fileType: settings.container.fileType)
        } catch {
            throw LUTEngineError.writerSetupFailed(underlying: error)
        }

        let videoSettings = settings.videoOutputSettings(
            width: outputWidth, height: outputHeight, fps: fps
        )
        let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoWriterInput.expectsMediaDataInRealTime = false
        videoWriterInput.transform = preferredTransform

        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outputWidth,
            kCVPixelBufferHeightKey as String: outputHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoWriterInput,
            sourcePixelBufferAttributes: adaptorAttrs
        )
        guard writer.canAdd(videoWriterInput) else {
            throw LUTEngineError.writerSetupFailed(underlying: nil)
        }
        writer.add(videoWriterInput)

        var audioWriterInput: AVAssetWriterInput?
        if audioReaderOutput != nil {
            let ai = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: settings.audioWriterSettings(
                    channels: audioChannels,
                    sampleRate: audioSampleRate
                )
            )
            ai.expectsMediaDataInRealTime = false
            guard writer.canAdd(ai) else {
                throw LUTEngineError.writerSetupFailed(underlying: nil)
            }
            writer.add(ai)
            audioWriterInput = ai
        }

        let lutFilter = CIFilter(name: "CIColorCube")!
        lutFilter.setValue(lut.dimension, forKey: "inputCubeDimension")
        lutFilter.setValue(lut.data, forKey: "inputCubeData")

        // Copy container metadata (creation date, location, camera tags) so the
        // baked file is indistinguishable from the original to Photos/Finder.
        // Best-effort: any per-format failure just drops that subset.
        var sourceMetadata: [AVMetadataItem] = []
        if let common = try? await asset.load(.commonMetadata) {
            sourceMetadata.append(contentsOf: common)
        }
        if let formats = try? await asset.load(.availableMetadataFormats) {
            for format in formats {
                if let items = try? await asset.loadMetadata(for: format) {
                    sourceMetadata.append(contentsOf: items)
                }
            }
        }
        // The capture time often lives only in mvhd.creation_time (exposed as
        // AVAsset.creationDate), not as a metadata item. Re-emit it explicitly
        // in both the common and QuickTime keyspaces so Photos/Finder pick it up.
        if let creationDateItem = try? await asset.load(.creationDate),
           let date = try? await creationDateItem.load(.dateValue) {
            let commonItem = AVMutableMetadataItem()
            commonItem.identifier = .commonIdentifierCreationDate
            commonItem.value = date as NSDate
            sourceMetadata.append(commonItem)

            let qtItem = AVMutableMetadataItem()
            qtItem.identifier = .quickTimeMetadataCreationDate
            qtItem.value = ISO8601DateFormatter().string(from: date) as NSString
            qtItem.dataType = kCMMetadataBaseDataType_UTF8 as String
            sourceMetadata.append(qtItem)
        }
        if !sourceMetadata.isEmpty {
            writer.metadata = sourceMetadata
        }

        guard reader.startReading() else {
            throw LUTEngineError.readerSetupFailed(underlying: reader.error)
        }
        guard writer.startWriting() else {
            throw LUTEngineError.writerSetupFailed(underlying: writer.error)
        }
        writer.startSession(atSourceTime: .zero)

        let durationSeconds = max(duration.seconds, 0.001)
        let videoQueue = DispatchQueue(label: "lut.video", qos: .userInitiated)
        let audioQueue = DispatchQueue(label: "lut.audio", qos: .userInitiated)

        let ciContextRef = ciContext

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await Self.driveVideo(
                    reader: reader,
                    readerOutput: videoReaderOutput,
                    writerInput: videoWriterInput,
                    adaptor: adaptor,
                    lutFilter: lutFilter,
                    ciContext: ciContextRef,
                    queue: videoQueue,
                    durationSeconds: durationSeconds,
                    progress: progress
                )
            }
            if let audioReaderOutput, let audioWriterInput {
                group.addTask {
                    try await Self.driveAudio(
                        readerOutput: audioReaderOutput,
                        writerInput: audioWriterInput,
                        queue: audioQueue
                    )
                }
            }
            try await group.waitForAll()
        }

        if reader.status == .failed {
            throw LUTEngineError.processingFailed(
                reason: reader.error?.localizedDescription ?? "reader failed"
            )
        }

        await writer.finishWriting()
        if writer.status == .failed {
            throw LUTEngineError.processingFailed(
                reason: writer.error?.localizedDescription ?? "writer failed"
            )
        }

        var sourceCreationDate: Date?
        if let item = try? await asset.load(.creationDate) {
            sourceCreationDate = try? await item.load(.dateValue)
        }
        // Patch first — the patcher opens the file for writing, which would
        // otherwise reset the filesystem modification time copied below.
        await Self.patchOutputTimestamps(
            output: output,
            inputForFallback: input,
            preferredCreationDate: sourceCreationDate
        )
        Self.copyFilesystemTimestamps(from: input, to: output)
    }

    private static func patchOutputTimestamps(
        output: URL,
        inputForFallback: URL,
        preferredCreationDate: Date?
    ) async {
        // Resolve a best-effort capture date: explicit metadata first, then
        // filesystem birthtime, then modification time.
        var creationDate: Date? = preferredCreationDate
        var modificationDate: Date?
        let resolved = inputForFallback.resolvingSymlinksInPath()
        if let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path) {
            if creationDate == nil { creationDate = attrs[.creationDate] as? Date }
            modificationDate = attrs[.modificationDate] as? Date
        }
        if modificationDate == nil { modificationDate = creationDate }
        guard let creation = creationDate, let modification = modificationDate else { return }
        try? MP4TimestampPatcher.patch(
            url: output,
            creationDate: creation,
            modificationDate: modification
        )
    }

    private static func copyFilesystemTimestamps(from source: URL, to destination: URL) {
        // Resolve symlinks so we read the real file's birthtime, not the link's.
        let resolved = source.resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path) else {
            return
        }
        var preserve: [FileAttributeKey: Any] = [:]
        if let d = attrs[.creationDate] { preserve[.creationDate] = d }
        if let d = attrs[.modificationDate] { preserve[.modificationDate] = d }
        if !preserve.isEmpty {
            try? FileManager.default.setAttributes(preserve, ofItemAtPath: destination.path)
        }
    }

    private static func driveVideo(
        reader: AVAssetReader,
        readerOutput: AVAssetReaderTrackOutput,
        writerInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        lutFilter: CIFilter,
        ciContext: CIContext,
        queue: DispatchQueue,
        durationSeconds: Double,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let guardRef = ContinuationGuard<Void>()
        return try await withCheckedThrowingContinuation { cont in
            guardRef.set(cont)
            writerInput.requestMediaDataWhenReady(on: queue) {
                while writerInput.isReadyForMoreMediaData {
                    autoreleasepool {
                        if reader.status == .failed {
                            writerInput.markAsFinished()
                            guardRef.resume(throwing: LUTEngineError.processingFailed(
                                reason: reader.error?.localizedDescription ?? "reader failed"
                            ))
                            return
                        }
                        guard let sampleBuffer = readerOutput.copyNextSampleBuffer() else {
                            writerInput.markAsFinished()
                            guardRef.resume(returning: ())
                            return
                        }
                        guard let inputBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                            return
                        }
                        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

                        let inputImage = CIImage(
                            cvPixelBuffer: inputBuffer,
                            options: [.colorSpace: NSNull()]
                        )
                        lutFilter.setValue(inputImage, forKey: kCIInputImageKey)
                        guard let outImage = lutFilter.outputImage else { return }

                        guard let pool = adaptor.pixelBufferPool else {
                            writerInput.markAsFinished()
                            guardRef.resume(throwing: LUTEngineError.processingFailed(
                                reason: "missing pixel buffer pool"
                            ))
                            return
                        }
                        var outBuffer: CVPixelBuffer?
                        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuffer)
                        guard status == kCVReturnSuccess, let outBuffer else { return }

                        ciContext.render(
                            outImage,
                            to: outBuffer,
                            bounds: outImage.extent,
                            colorSpace: nil
                        )
                        adaptor.append(outBuffer, withPresentationTime: pts)

                        if let progress {
                            progress(min(pts.seconds / durationSeconds, 1.0))
                        }
                    }
                    // If the guard already fired, stop spinning.
                    if guardRef.isResolved { return }
                }
            }
        }
    }

    private static func driveAudio(
        readerOutput: AVAssetReaderTrackOutput,
        writerInput: AVAssetWriterInput,
        queue: DispatchQueue
    ) async throws {
        let guardRef = ContinuationGuard<Void>()
        return try await withCheckedThrowingContinuation { cont in
            guardRef.set(cont)
            writerInput.requestMediaDataWhenReady(on: queue) {
                while writerInput.isReadyForMoreMediaData {
                    guard let sampleBuffer = readerOutput.copyNextSampleBuffer() else {
                        writerInput.markAsFinished()
                        guardRef.resume(returning: ())
                        return
                    }
                    writerInput.append(sampleBuffer)
                    if guardRef.isResolved { return }
                }
            }
        }
    }
}

/// Thread-safe one-shot resolver for a continuation. AVFoundation's
/// requestMediaDataWhenReady block can be invoked multiple times, and we must
/// resume exactly once even if completion races with an error path.
private final class ContinuationGuard<T>: @unchecked Sendable {
    private var continuation: CheckedContinuation<T, Error>?
    private var resolved = false
    private let lock = NSLock()

    func set(_ c: CheckedContinuation<T, Error>) {
        lock.lock(); defer { lock.unlock() }
        continuation = c
    }

    var isResolved: Bool {
        lock.lock(); defer { lock.unlock() }
        return resolved
    }

    func resume(returning value: T) {
        lock.lock()
        guard !resolved else { lock.unlock(); return }
        resolved = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        guard !resolved else { lock.unlock(); return }
        resolved = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(throwing: error)
    }
}
