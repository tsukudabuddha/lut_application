import ArgumentParser
import Foundation
import LUTEngine

@inline(__always)
func writeStderr(_ s: String) {
    FileHandle.standardError.write(Data(s.utf8))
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

        let items = try processor.discover(
            inputDirectory: inputURL,
            outputDirectory: outputURL,
            outputExtension: settings.container.fileExtension
        )

        writeStderr("Found \(items.count) source video(s) in \(inputURL.path)\n")
        if items.isEmpty { return }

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
        let batchStart = Date()

        let results = try await processor.run(
            items: items,
            outputDirectory: outputURL,
            itemStarted: { item, clipDuration in
                writeStderr("→ \(item.input.lastPathComponent) (\(formatDuration(clipDuration)) clip)\n")
            },
            itemFinished: { result in
                let n = counter.increment()
                let prefix = "[\(n)/\(total)]"
                switch result.status {
                case .completed(let processingTime, let clipDuration):
                    let ratio = clipDuration > 0 ? clipDuration / processingTime : 0
                    let ratioStr = ratio > 0 ? String(format: "%.1f×", ratio) : "—"
                    writeStderr(
                        "\(prefix) ✓ \(result.item.input.lastPathComponent) "
                        + "(\(formatDuration(clipDuration)) clip → \(formatDuration(processingTime)), \(ratioStr) realtime)\n"
                    )
                case .skipped(let reason):
                    writeStderr(
                        "\(prefix) - \(result.item.input.lastPathComponent) [\(reason)]\n"
                    )
                case .failed(let err):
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
