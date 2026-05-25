import Foundation

/// Patches the `mvhd` (movie header) and each `tkhd` (track header)
/// creation/modification time in an MP4/MOV file.
///
/// AVAssetWriter has no public API to set these fields and always stamps "now",
/// so cross-platform tools (ffprobe, players that read mvhd directly) see the
/// wrong capture date even when the higher-level metadata atoms are correct.
/// This patcher walks the box structure and overwrites the timestamps in place.
enum MP4TimestampPatcher {
    enum PatchError: Error {
        case structureInvalid(String)
    }

    /// MP4/QuickTime epoch is 1904-01-01 00:00:00 UTC.
    private static let epochOffset: UInt64 = 2_082_844_800

    /// Box types that contain a 1-byte version + 3-byte flags + (creation_time, modification_time)
    /// at the start of their payload.
    private static let timestampBoxes: Set<String> = ["mvhd", "tkhd", "mdhd"]

    /// Container boxes whose payload is a sequence of child boxes worth recursing into.
    private static let containerBoxes: Set<String> = ["moov", "trak", "mdia", "edts", "minf", "dinf", "stbl"]

    static func patch(url: URL, creationDate: Date, modificationDate: Date) throws {
        let creation = mp4Time(from: creationDate)
        let modification = mp4Time(from: modificationDate)

        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()

        guard let moov = try findBox(handle: handle, type: "moov", in: 0..<fileSize) else {
            throw PatchError.structureInvalid("no moov box")
        }
        try patchRecursively(
            handle: handle,
            in: moov.payloadStart..<(moov.offset + moov.size),
            creation: creation,
            modification: modification
        )
    }

    private static func patchRecursively(
        handle: FileHandle,
        in range: Range<UInt64>,
        creation: UInt64,
        modification: UInt64
    ) throws {
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            guard let box = try readBoxHeader(handle: handle, at: cursor) else { break }
            if box.size == 0 { break }
            if timestampBoxes.contains(box.type) {
                try patchVersionedTimestamps(
                    handle: handle,
                    payloadStart: box.payloadStart,
                    creation: creation,
                    modification: modification
                )
            } else if containerBoxes.contains(box.type) {
                try patchRecursively(
                    handle: handle,
                    in: box.payloadStart..<(box.offset + box.size),
                    creation: creation,
                    modification: modification
                )
            }
            cursor = box.offset + box.size
        }
    }

    private static func mp4Time(from date: Date) -> UInt64 {
        let unix = max(0, date.timeIntervalSince1970)
        return UInt64(unix) + epochOffset
    }

    private struct Box {
        let type: String
        let offset: UInt64
        let size: UInt64
        let payloadStart: UInt64
    }

    private static func readBoxHeader(handle: FileHandle, at offset: UInt64) throws -> Box? {
        try handle.seek(toOffset: offset)
        guard let header = try handle.read(upToCount: 8), header.count == 8 else { return nil }
        let size32 = header.withUnsafeBytes { ptr -> UInt32 in
            UInt32(bigEndian: ptr.load(as: UInt32.self))
        }
        guard let type = String(data: header.subdata(in: 4..<8), encoding: .ascii) else {
            return nil
        }
        if size32 == 1 {
            guard let large = try handle.read(upToCount: 8), large.count == 8 else { return nil }
            let size64 = large.withUnsafeBytes { ptr -> UInt64 in
                UInt64(bigEndian: ptr.load(as: UInt64.self))
            }
            return Box(type: type, offset: offset, size: size64, payloadStart: offset + 16)
        } else if size32 == 0 {
            let fileSize = try handle.seekToEnd()
            return Box(type: type, offset: offset, size: fileSize - offset, payloadStart: offset + 8)
        } else {
            return Box(type: type, offset: offset, size: UInt64(size32), payloadStart: offset + 8)
        }
    }

    private static func findBox(
        handle: FileHandle,
        type: String,
        in range: Range<UInt64>
    ) throws -> Box? {
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            guard let box = try readBoxHeader(handle: handle, at: cursor) else { return nil }
            if box.type == type {
                return box
            }
            // Defensive: prevent infinite loop on malformed zero-size box
            if box.size == 0 { return nil }
            cursor = box.offset + box.size
        }
        return nil
    }

    private static func patchVersionedTimestamps(
        handle: FileHandle,
        payloadStart: UInt64,
        creation: UInt64,
        modification: UInt64
    ) throws {
        try handle.seek(toOffset: payloadStart)
        guard let versionByte = try handle.read(upToCount: 1), versionByte.count == 1 else {
            throw PatchError.structureInvalid("truncated header at \(payloadStart)")
        }
        let version = versionByte[0]
        let timesOffset = payloadStart + 4  // skip 1 byte version + 3 bytes flags
        try handle.seek(toOffset: timesOffset)
        if version == 1 {
            var bytes = Data(count: 16)
            var c = creation.bigEndian
            var m = modification.bigEndian
            withUnsafeBytes(of: &c) { src in
                bytes.replaceSubrange(0..<8, with: Array(src))
            }
            withUnsafeBytes(of: &m) { src in
                bytes.replaceSubrange(8..<16, with: Array(src))
            }
            try handle.write(contentsOf: bytes)
        } else {
            let creation32 = UInt32(min(creation, UInt64(UInt32.max))).bigEndian
            let modification32 = UInt32(min(modification, UInt64(UInt32.max))).bigEndian
            var bytes = Data(count: 8)
            var c = creation32
            var m = modification32
            withUnsafeBytes(of: &c) { src in
                bytes.replaceSubrange(0..<4, with: Array(src))
            }
            withUnsafeBytes(of: &m) { src in
                bytes.replaceSubrange(4..<8, with: Array(src))
            }
            try handle.write(contentsOf: bytes)
        }
    }
}
