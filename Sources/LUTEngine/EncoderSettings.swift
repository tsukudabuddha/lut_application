import AVFoundation

/// Encoder configuration for the output video file.
///
/// Exposed as a struct so a future GUI can present codec / bitrate / container
/// pickers without changing the engine surface.
public struct EncoderSettings: Sendable {
    public enum Codec: Sendable {
        case hevc
        case h264
        case proRes422
        case proRes422HQ
    }

    public enum Container: Sendable {
        case mp4
        case mov

        var fileType: AVFileType {
            switch self {
            case .mp4: return .mp4
            case .mov: return .mov
            }
        }

        public var fileExtension: String {
            switch self {
            case .mp4: return "mp4"
            case .mov: return "mov"
            }
        }
    }

    public var codec: Codec
    public var container: Container
    /// Bits per pixel per frame. Multiplied by width * height * fps to get target bitrate.
    /// 0.1 gives ~50 Mbps at 4K30, ~25 Mbps at 1080p60 — a reasonable high-quality default.
    /// Ignored for ProRes (which is quality-tier based).
    public var bitsPerPixelPerFrame: Double
    /// Re-encode audio (decode → AAC) rather than dropping it. MP4 passthrough of
    /// arbitrary source codecs is fragile, so we decode/re-encode by default.
    public var includeAudio: Bool
    /// Target AAC bitrate when audio is included.
    public var audioBitrate: Int

    public init(
        codec: Codec = .hevc,
        container: Container = .mp4,
        bitsPerPixelPerFrame: Double = 0.1,
        includeAudio: Bool = true,
        audioBitrate: Int = 192_000
    ) {
        self.codec = codec
        self.container = container
        self.bitsPerPixelPerFrame = bitsPerPixelPerFrame
        self.includeAudio = includeAudio
        self.audioBitrate = audioBitrate
    }

    public static let `default` = EncoderSettings()

    func videoOutputSettings(width: Int, height: Int, fps: Float) -> [String: Any] {
        let avCodec: AVVideoCodecType
        switch codec {
        case .hevc: avCodec = .hevc
        case .h264: avCodec = .h264
        case .proRes422: avCodec = .proRes422
        case .proRes422HQ: avCodec = .proRes422HQ
        }

        var settings: [String: Any] = [
            AVVideoCodecKey: avCodec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]

        if codec == .hevc || codec == .h264 {
            let targetBitrate = Int(Double(width * height) * Double(max(fps, 1)) * bitsPerPixelPerFrame)
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: targetBitrate,
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
            ]
        }

        // Tag output as Rec.709 so players don't guess at the color space.
        settings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        return settings
    }

    func audioReaderSettings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    func audioWriterSettings(channels: Int, sampleRate: Double) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: max(1, channels),
            AVSampleRateKey: sampleRate > 0 ? sampleRate : 48000,
            AVEncoderBitRateKey: audioBitrate,
        ]
    }
}
