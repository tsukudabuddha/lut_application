import Foundation

/// A parsed 3D .cube LUT, laid out in the float32 RGBA order CIColorCube expects.
///
/// CIColorCube indexes the data with R varying fastest, then G, then B — which
/// matches the row order specified by the Adobe .cube spec, so the parser writes
/// entries in file order and only pads the alpha channel.
public struct CubeLUT: Sendable {
    public let dimension: Int
    /// Float32 RGBA samples, `dimension^3 * 4` entries, in [0, 1] after domain remap.
    public let data: Data
    public let title: String?

    public init(dimension: Int, data: Data, title: String? = nil) {
        self.dimension = dimension
        self.data = data
        self.title = title
    }
}

public enum CubeLUTParser {
    public static func parse(contentsOf url: URL) throws -> CubeLUT {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try parse(text: text)
    }

    public static func parse(text: String) throws -> CubeLUT {
        var dimension: Int?
        var title: String?
        var domainMin = SIMD3<Float>(repeating: 0)
        var domainMax = SIMD3<Float>(repeating: 1)
        var samples: [SIMD3<Float>] = []

        for rawLine in text.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let first = tokens.first else { continue }

            switch first.uppercased() {
            case "TITLE":
                title = line
                    .dropFirst("TITLE".count)
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            case "LUT_3D_SIZE":
                guard tokens.count >= 2, let n = Int(tokens[1]), (2...256).contains(n) else {
                    throw LUTEngineError.invalidCubeFile(reason: "bad LUT_3D_SIZE: \(line)")
                }
                dimension = n
                samples.reserveCapacity(n * n * n)
            case "LUT_1D_SIZE":
                throw LUTEngineError.invalidCubeFile(reason: "1D LUTs are not supported")
            case "DOMAIN_MIN":
                guard tokens.count >= 4,
                      let r = Float(tokens[1]),
                      let g = Float(tokens[2]),
                      let b = Float(tokens[3]) else {
                    throw LUTEngineError.invalidCubeFile(reason: "bad DOMAIN_MIN: \(line)")
                }
                domainMin = SIMD3<Float>(r, g, b)
            case "DOMAIN_MAX":
                guard tokens.count >= 4,
                      let r = Float(tokens[1]),
                      let g = Float(tokens[2]),
                      let b = Float(tokens[3]) else {
                    throw LUTEngineError.invalidCubeFile(reason: "bad DOMAIN_MAX: \(line)")
                }
                domainMax = SIMD3<Float>(r, g, b)
            default:
                guard tokens.count >= 3,
                      let r = Float(tokens[0]),
                      let g = Float(tokens[1]),
                      let b = Float(tokens[2]) else {
                    throw LUTEngineError.invalidCubeFile(reason: "unparseable line: \(line)")
                }
                samples.append(SIMD3<Float>(r, g, b))
            }
        }

        guard let n = dimension else {
            throw LUTEngineError.invalidCubeFile(reason: "missing LUT_3D_SIZE")
        }
        let expected = n * n * n
        guard samples.count == expected else {
            throw LUTEngineError.invalidCubeFile(
                reason: "expected \(expected) samples, got \(samples.count)"
            )
        }

        let range = domainMax - domainMin
        // Avoid divide-by-zero on a malformed file; treat zero range as identity.
        let safeRange = SIMD3<Float>(
            range.x == 0 ? 1 : range.x,
            range.y == 0 ? 1 : range.y,
            range.z == 0 ? 1 : range.z
        )

        var floats = [Float](repeating: 0, count: expected * 4)
        for (i, s) in samples.enumerated() {
            let normalized = (s - domainMin) / safeRange
            let base = i * 4
            floats[base] = normalized.x
            floats[base + 1] = normalized.y
            floats[base + 2] = normalized.z
            floats[base + 3] = 1
        }

        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubeLUT(dimension: n, data: data, title: title)
    }
}
