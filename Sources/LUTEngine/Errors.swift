import Foundation

public enum LUTEngineError: Error, CustomStringConvertible {
    case invalidCubeFile(reason: String)
    case readerSetupFailed(underlying: Error?)
    case writerSetupFailed(underlying: Error?)
    case noVideoTrack(URL)
    case processingFailed(reason: String)
    case inputDirectoryUnreadable(URL)
    case outputDirectoryUncreatable(URL, underlying: Error)

    public var description: String {
        switch self {
        case .invalidCubeFile(let reason):
            return "Invalid .cube LUT file: \(reason)"
        case .readerSetupFailed(let err):
            return "Failed to set up AVAssetReader" + (err.map { ": \($0)" } ?? "")
        case .writerSetupFailed(let err):
            return "Failed to set up AVAssetWriter" + (err.map { ": \($0)" } ?? "")
        case .noVideoTrack(let url):
            return "No video track found in \(url.lastPathComponent)"
        case .processingFailed(let reason):
            return "Processing failed: \(reason)"
        case .inputDirectoryUnreadable(let url):
            return "Cannot read input directory: \(url.path)"
        case .outputDirectoryUncreatable(let url, let err):
            return "Cannot create output directory \(url.path): \(err)"
        }
    }
}
