import XCTest
@testable import LUTEngine

final class CubeLUTParserTests: XCTestCase {
    func testParsesIdentity2x2x2Cube() throws {
        let cube = """
        # a 2x2x2 identity cube
        TITLE "identity"
        LUT_3D_SIZE 2
        DOMAIN_MIN 0.0 0.0 0.0
        DOMAIN_MAX 1.0 1.0 1.0
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        """
        let parsed = try CubeLUTParser.parse(text: cube)
        XCTAssertEqual(parsed.dimension, 2)
        XCTAssertEqual(parsed.title, "identity")
        XCTAssertEqual(parsed.data.count, 2 * 2 * 2 * 4 * MemoryLayout<Float>.size)

        let floats: [Float] = parsed.data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
        // entry 0 (R=0,G=0,B=0)
        XCTAssertEqual(floats[0], 0); XCTAssertEqual(floats[1], 0); XCTAssertEqual(floats[2], 0); XCTAssertEqual(floats[3], 1)
        // entry 1 (R=1,G=0,B=0)
        XCTAssertEqual(floats[4], 1); XCTAssertEqual(floats[5], 0); XCTAssertEqual(floats[6], 0); XCTAssertEqual(floats[7], 1)
        // entry 7 (R=1,G=1,B=1)
        let last = 7 * 4
        XCTAssertEqual(floats[last + 0], 1)
        XCTAssertEqual(floats[last + 1], 1)
        XCTAssertEqual(floats[last + 2], 1)
        XCTAssertEqual(floats[last + 3], 1)
    }

    func testNormalizesDomain() throws {
        // Domain [0, 1023] (10-bit code values) → all entries map into [0, 1].
        let cube = """
        LUT_3D_SIZE 2
        DOMAIN_MIN 0 0 0
        DOMAIN_MAX 1023 1023 1023
        0 0 0
        1023 0 0
        0 1023 0
        1023 1023 0
        0 0 1023
        1023 0 1023
        0 1023 1023
        1023 1023 1023
        """
        let parsed = try CubeLUTParser.parse(text: cube)
        let floats: [Float] = parsed.data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
        XCTAssertEqual(floats[4], 1, accuracy: 1e-6)   // R of entry 1
        XCTAssertEqual(floats[7 * 4 + 2], 1, accuracy: 1e-6) // B of entry 7
    }

    func testThrowsOnMissingSize() {
        let cube = "1.0 0.0 0.0\n"
        XCTAssertThrowsError(try CubeLUTParser.parse(text: cube))
    }

    func testThrowsOnWrongSampleCount() {
        let cube = """
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 0.0 0.0
        """
        XCTAssertThrowsError(try CubeLUTParser.parse(text: cube))
    }

    func testThrowsOnUnsupported1D() {
        let cube = """
        LUT_1D_SIZE 16
        0.0 0.0 0.0
        """
        XCTAssertThrowsError(try CubeLUTParser.parse(text: cube))
    }
}
