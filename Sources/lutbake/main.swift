import ArgumentParser
import Darwin
import Dispatch
import Foundation
import LUTEngine

@inline(__always)
func writeStderr(_ s: String) {
    FileHandle.standardError.write(Data(s.utf8))
}

final class AggregateProgress: @unchecked Sendable {
    private let startTime = Date()
    private var completedSource: TimeInterval = 0
    private let lock = NSLock()

    func record(clipDuration: TimeInterval) -> (totalSource: TimeInterval, ratio: Double) {
        lock.lock(); defer { lock.unlock() }
        completedSource += clipDuration
        let elapsed = max(Date().timeIntervalSince(startTime), 0.001)
        return (completedSource, completedSource / elapsed)
    }
}

final class ActiveOutputs: @unchecked Sendable {
    private var urls: Set<URL> = []
    private let lock = NSLock()

    func add(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        urls.insert(url)
    }

    func remove(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        urls.remove(url)
    }

    func drain() -> [URL] {
        lock.lock(); defer { lock.unlock() }
        let snapshot = Array(urls)
        urls.removeAll()
        return snapshot
    }
}

/// Keeps DispatchSourceSignal references alive for the lifetime of the process.
nonisolated(unsafe) var installedSignalSources: [DispatchSourceSignal] = []

func installCleanupSignalHandlers(active: ActiveOutputs) {
    let handler: (Int32, Int32) -> Void = { signo, exitCode in
        signal(signo, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: signo, queue: .global())
        src.setEventHandler {
            let partials = active.drain()
            writeStderr("\n\nInterrupted — cleaning up \(partials.count) partial output(s)...\n")
            for url in partials {
                try? FileManager.default.removeItem(at: url)
                writeStderr("  removed: \(url.lastPathComponent)\n")
            }
            Darwin.exit(exitCode)
        }
        src.resume()
        installedSignalSources.append(src)
    }
    handler(SIGINT, 130)
    handler(SIGTERM, 143)
}

func formatDuration(_ seconds: Double) -> String {
    let s = max(0, seconds)
    if s < 60 { return String(format: "%.1fs", s) }
    let totalSeconds = Int(s.rounded())
    let h = totalSeconds / 3600
    let m = (totalSeconds % 3600) / 60
    let sec = totalSeconds % 60
    if h > 0 { return "\(h)h \(m)m \(sec)s" }
    return "\(m)m \(sec)s"
}

@main
struct Lutbake: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lutbake",
        abstract: "Apply a 3D .cube LUT to a batch of videos on Apple Silicon GPU."
    )

    @Option(name: [.short, .long], help: "Input directory containing source videos.")
    var input: String

    @Option(name: [.short, .long], help: "Output directory for processed videos.")
    var output: String

    @Option(name: [.short, .long], help: "Path to a .cube LUT file.")
    var lut: String

    @Option(name: [.short, .long], help: "Parallel jobs (default: auto, capped at cores/2).")
    var jobs: Int?

    @Flag(name: [.short, .long], help: "Overwrite existing output files.")
    var force: Bool = false

    @Flag(help: "Process the smallest source files first (uses file size as a duration proxy).")
    var smallFirst: Bool = false

    @Flag(help: "Print what would happen without processing anything.")
    var dryRun: Bool = false

    func run() async throws {
        let inputURL = URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
        let outputURL = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
        let lutURL = URL(fileURLWithPath: (lut as NSString).expandingTildeInPath)

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: inputURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw ValidationError("Input is not a directory: \(inputURL.path)")
        }
        guard FileManager.default.fileExists(atPath: lutURL.path) else {
            throw ValidationError("LUT file not found: \(lutURL.path)")
        }

        writeStderr("Parsing LUT: \(lutURL.lastPathComponent)\n")
        let parsed = try CubeLUTParser.parse(contentsOf: lutURL)
        writeStderr("  → \(parsed.dimension)³ cube\(parsed.title.map { ", title: \"\($0)\"" } ?? "")\n")

        let settings = EncoderSettings.default
        let processor = BatchProcessor(
            lut: parsed,
            encoderSettings: settings,
            jobs: jobs,
            force: force
        )

        var items = try processor.discover(
            inputDirectory: inputURL,
            outputDirectory: outputURL,
            outputExtension: settings.container.fileExtension
        )

        writeStderr("Found \(items.count) source video(s) in \(inputURL.path)\n")
        if items.isEmpty { return }

        if smallFirst {
            let sized = items.map { item -> (BatchItem, Int64) in
                let size = (try? FileManager.default.attributesOfItem(atPath: item.input.path)[.size] as? Int64) ?? 0
                return (item, size)
            }
            items = sized.sorted { $0.1 < $1.1 }.map { $0.0 }
            writeStderr("Ordering smallest first (by file size)\n")
        } else {
            let dated = items.map { item -> (BatchItem, Date) in
                let date = (try? FileManager.default.attributesOfItem(atPath: item.input.path)[.creationDate] as? Date) ?? .distantPast
                return (item, date)
            }
            items = dated.sorted { $0.1 < $1.1 }.map { $0.0 }
            writeStderr("Ordering by creation date (oldest first)\n")
        }

        if dryRun {
            for item in items {
                let exists = FileManager.default.fileExists(atPath: item.output.path)
                let marker = exists && !force ? "[skip]" : "[bake]"
                print("\(marker) \(item.input.lastPathComponent) → \(item.output.path)")
            }
            return
        }

        let total = items.count
        let counter = AtomicCounter()
        let aggregate = AggregateProgress()
        let active = ActiveOutputs()
        let batchStart = Date()
        installCleanupSignalHandlers(active: active)

        let results = try await processor.run(
            items: items,
            outputDirectory: outputURL,
            itemStarted: { item, clipDuration in
                active.add(item.output)
                writeStderr("→ \(item.input.lastPathComponent) (\(formatDuration(clipDuration)) clip)\n")
            },
            itemFinished: { result in
                active.remove(result.item.output)
                let n = counter.increment()
                let prefix = "[\(n)/\(total)]"
                switch result.status {
                case .completed(let processingTime, let clipDuration):
                    let perJobRatio = clipDuration > 0 ? clipDuration / processingTime : 0
                    let perJobStr = perJobRatio > 0 ? String(format: "%.1f×", perJobRatio) : "—"
                    let (totalSource, aggRatio) = aggregate.record(clipDuration: clipDuration)
                    let aggStr = String(format: "%.1f×", aggRatio)
                    writeStderr(
                        "\(prefix) ✓ \(result.item.input.lastPathComponent) "
                        + "(\(formatDuration(clipDuration)) clip → \(formatDuration(processingTime)), \(perJobStr) per-job)  "
                        + "[aggregate: \(formatDuration(totalSource)) at \(aggStr) realtime]\n"
                    )
                case .skipped(let reason):
                    writeStderr(
                        "\(prefix) - \(result.item.input.lastPathComponent) [\(reason)]\n"
                    )
                case .failed(let err):
                    try? FileManager.default.removeItem(at: result.item.output)
                    writeStderr(
                        "\(prefix) ✗ \(result.item.input.lastPathComponent): \(err)\n"
                    )
                }
            }
        )

        let elapsed = Date().timeIntervalSince(batchStart)
        let succeeded = results.filter { if case .completed = $0.status { return true } else { return false } }.count
        let skipped = results.filter { if case .skipped = $0.status { return true } else { return false } }.count
        let failed = results.filter { if case .failed = $0.status { return true } else { return false } }.count

        let totalSourceDuration = results.reduce(0.0) { acc, r in
            if case .completed(_, let clipDuration) = r.status { return acc + clipDuration }
            return acc
        }
        let aggregateRatio = elapsed > 0 ? totalSourceDuration / elapsed : 0
        let aggregateSummary = succeeded > 0 && totalSourceDuration > 0
            ? " — baked \(formatDuration(totalSourceDuration)) of source at \(String(format: "%.1f×", aggregateRatio)) realtime"
            : ""

        writeStderr(
            "\nDone in \(formatDuration(elapsed)) — "
            + "\(succeeded) baked, \(skipped) skipped, \(failed) failed"
            + aggregateSummary + "\n"
        )

        if failed > 0 {
            throw ExitCode(1)
        }
    }
}

final class AtomicCounter: @unchecked Sendable {
    private var value: Int = 0
    private let lock = NSLock()
    func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}
