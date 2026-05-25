import AVFoundation
import Foundation

public struct BatchItem: Sendable {
    public let input: URL
    public let output: URL
}

public enum BatchItemStatus: Sendable {
    case skipped(reason: String)
    case completed(processingTime: TimeInterval, clipDuration: TimeInterval)
    case failed(error: String)
}

public struct BatchItemResult: Sendable {
    public let item: BatchItem
    public let status: BatchItemStatus
}

/// Orchestrates LUT processing across a directory of videos.
public final class BatchProcessor: @unchecked Sendable {
    public static let supportedExtensions: Set<String> = [
        "mp4", "mov", "m4v", "MP4", "MOV", "M4V",
    ]

    private let baker: LUTBaker
    private let jobs: Int
    private let force: Bool

    public init(
        lut: CubeLUT,
        encoderSettings: EncoderSettings = .default,
        jobs: Int? = nil,
        force: Bool = false
    ) {
        self.baker = LUTBaker(lut: lut, encoderSettings: encoderSettings)
        let auto = max(1, min(4, ProcessInfo.processInfo.processorCount / 2))
        self.jobs = max(1, jobs ?? auto)
        self.force = force
    }

    public func discover(
        inputDirectory: URL,
        outputDirectory: URL,
        outputExtension: String
    ) throws -> [BatchItem] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: inputDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw LUTEngineError.inputDirectoryUnreadable(inputDirectory)
        }
        return entries
            .filter { Self.supportedExtensions.contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { input in
                let outputName = input.deletingPathExtension().lastPathComponent
                    + "." + outputExtension
                return BatchItem(
                    input: input,
                    output: outputDirectory.appendingPathComponent(outputName)
                )
            }
    }

    public func run(
        items: [BatchItem],
        outputDirectory: URL,
        itemStarted: (@Sendable (BatchItem, TimeInterval) -> Void)? = nil,
        itemFinished: (@Sendable (BatchItemResult) -> Void)? = nil
    ) async throws -> [BatchItemResult] {
        do {
            try FileManager.default.createDirectory(
                at: outputDirectory, withIntermediateDirectories: true
            )
        } catch {
            throw LUTEngineError.outputDirectoryUncreatable(outputDirectory, underlying: error)
        }

        var results: [BatchItemResult] = []
        results.reserveCapacity(items.count)

        let force = self.force
        let baker = self.baker
        let concurrency = jobs

        // Manual concurrency control: keep at most `concurrency` tasks in flight.
        try await withThrowingTaskGroup(of: BatchItemResult.self) { group in
            var iterator = items.makeIterator()
            var inFlight = 0

            func addNext() -> Bool {
                guard let item = iterator.next() else { return false }
                inFlight += 1
                group.addTask {
                    if !force && FileManager.default.fileExists(atPath: item.output.path) {
                        let result = BatchItemResult(
                            item: item, status: .skipped(reason: "output exists")
                        )
                        itemFinished?(result)
                        return result
                    }
                    let probeAsset = AVURLAsset(url: item.input)
                    let clipDuration = (try? await probeAsset.load(.duration).seconds) ?? 0
                    itemStarted?(item, clipDuration)
                    let start = Date()
                    do {
                        try await baker.process(input: item.input, output: item.output)
                        let result = BatchItemResult(
                            item: item,
                            status: .completed(
                                processingTime: Date().timeIntervalSince(start),
                                clipDuration: clipDuration
                            )
                        )
                        itemFinished?(result)
                        return result
                    } catch {
                        let result = BatchItemResult(
                            item: item,
                            status: .failed(error: String(describing: error))
                        )
                        itemFinished?(result)
                        return result
                    }
                }
                return true
            }

            for _ in 0..<concurrency {
                if !addNext() { break }
            }

            while let result = try await group.next() {
                results.append(result)
                inFlight -= 1
                _ = addNext()
            }
            _ = inFlight
        }

        return results
    }
}
