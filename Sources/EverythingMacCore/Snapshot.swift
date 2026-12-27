import Foundation
import Compression
import Darwin

enum SnapshotError: LocalizedError {
    case corrupt
    var errorDescription: String? { "Invalid or incompatible EMIDX snapshot." }
}

enum Snapshot {
    private static let signature = Array("EMIDX".utf8) + [1]
    private static let headerSize = 15
    private static let maximumBytes = 8 * 1024 * 1024 * 1024

    private static func put(_ number: UInt64, into data: inout [UInt8]) {
        var n = number
        while n >= 128 {
            data.append(UInt8(truncatingIfNeeded: n) | 128)
            n >>= 7
        }
        data.append(UInt8(n))
    }

    static func encode(_ table: PackedTable) throws -> Data {
        var payload: [UInt8] = []
        payload.reserveCapacity(table.names.count + table.count * 12)
        put(UInt64(table.count), into: &payload)
        var previous = [UInt8](), current = [UInt8]()
        for i in 0..<table.count {
            if i & 4095 == 0 { try Task.checkCancellation() }
            table.copyPath(i, into: &current)
            var prefix = i > 0 && table.parentIDs[i - 1] == table.parentIDs[i]
                ? table.parentLength(i) : 0
            while prefix < previous.count && prefix < current.count && previous[prefix] == current[prefix] {
                prefix += 1
            }
            put(UInt64(prefix), into: &payload)
            put(UInt64(current.count - prefix), into: &payload)
            payload.append(contentsOf: current[prefix...])
            swap(&previous, &current)
        }
        for byte in 0..<((table.count + 7) / 8) {
            payload.append(UInt8(truncatingIfNeeded: table.directoryBits[byte >> 3] >> ((byte & 7) * 8)))
        }
        for size in table.sizes { put(size < 0 ? 0 : UInt64(size) + 1, into: &payload) }
        for date in table.modified {
            let ms = (date * 1000).rounded()
            put(ms >= 0 && ms < Double(Int64.max) ? UInt64(ms) + 1 : 0, into: &payload)
        }
        try Task.checkCancellation()
        // Compress directly into the final file buffer instead of retaining a
        // payload, a compression buffer and another copy of the compressed data.
        var data = Data(count: headerSize + payload.count)
        let written = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let output = raw.bindMemory(to: UInt8.self)
            return payload.withUnsafeBufferPointer { input in
                compression_encode_buffer(output.baseAddress! + headerSize, input.count, input.baseAddress!,
                                          input.count, nil, COMPRESSION_LZFSE)
            }
        }
        let compressedOK = written > 0 && written < payload.count
        data.replaceSubrange(0..<signature.count, with: signature)
        data[6] = compressedOK ? 1 : 0
        var size = UInt64(payload.count).littleEndian
        withUnsafeBytes(of: &size) { data.replaceSubrange(7..<headerSize, with: $0) }
        if compressedOK { data.count = headerSize + written }
        else { data.replaceSubrange(headerSize..., with: payload) }
        return data
    }

    static func write(_ table: PackedTable, to url: URL) throws {
        try write(encode(table), to: url)
    }

    static func write(_ bytes: Data, to url: URL) throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)
    }

    // Stream into fixed-size chunks. A forged uncompressed length cannot force a large allocation.
    private static func decompress(_ input: Bytes, size: Int) throws -> [UInt8] {
        var output = [UInt8]()
        output.reserveCapacity(min(size, input.count * 2, 64 * 1024 * 1024))
        var block = [UInt8](repeating: 0, count: 256 * 1024)
        try block.withUnsafeMutableBufferPointer { buffer in
            var stream = compression_stream(dst_ptr: buffer.baseAddress!, dst_size: 0,
                                            src_ptr: input.baseAddress!, src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE)
                    != COMPRESSION_STATUS_ERROR else { throw SnapshotError.corrupt }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = input.baseAddress!
            stream.src_size = input.count
            while true {
                try Task.checkCancellation()
                stream.dst_ptr = buffer.baseAddress!
                stream.dst_size = buffer.count
                let before = stream.src_size
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let written = buffer.count - stream.dst_size
                guard status != COMPRESSION_STATUS_ERROR, written <= size - output.count else {
                    throw SnapshotError.corrupt
                }
                output.append(contentsOf: buffer.prefix(written))
                if status == COMPRESSION_STATUS_END { break }
                if written == 0 && before == stream.src_size { throw SnapshotError.corrupt }
            }
            guard stream.src_size == 0, output.count == size else { throw SnapshotError.corrupt }
        }
        return output
    }

    static func decode(_ data: Data) throws -> PackedTable {
        try data.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: UInt8.self)
            guard input.count > headerSize, input.starts(with: signature), input[6] <= 1 else {
                throw SnapshotError.corrupt
            }
            let length = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 7, as: UInt64.self))
            guard length > 0, length <= maximumBytes else { throw SnapshotError.corrupt }
            let body = Bytes(rebasing: input[headerSize...])
            if input[6] == 1 {
                let uncompressed = try decompress(body, size: Int(length))
                return try uncompressed.withUnsafeBufferPointer { try readTable($0) }
            }
            guard body.count == length else { throw SnapshotError.corrupt }
            return try readTable(body)
        }
    }

    private struct Reader {
        let bytes: Bytes
        var position = 0
        mutating func next() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard position < bytes.count else { throw SnapshotError.corrupt }
                let byte = bytes[position]
                position += 1
                if shift == 63 && byte > 1 { throw SnapshotError.corrupt }
                result |= UInt64(byte & 127) << shift
                if byte < 128 { return result }
            }
            throw SnapshotError.corrupt
        }
    }

    private static func readTable(_ bytes: Bytes) throws -> PackedTable {
        var reader = Reader(bytes: bytes)
        let count = try reader.next()
        guard count <= bytes.count / 5 else { throw SnapshotError.corrupt }
        let rows = Int(count)
        var table = PackedTable()
        table.reserve(min(rows, 1_000_000), nameBytes: min(bytes.count, 32 * 1024 * 1024))
        var path = [UInt8]()
        var expanded = 0
        for i in 0..<rows {
            if i & 4095 == 0 { try Task.checkCancellation() }
            let common = try reader.next(), suffix = try reader.next()
            guard common <= path.count, suffix > 0,
                  suffix <= bytes.count - reader.position,
                  common + suffix <= UInt64(PATH_MAX),
                  expanded + Int(common + suffix) <= maximumBytes else {
                throw SnapshotError.corrupt
            }
            let end = reader.position + Int(suffix)
            let tail = bytes[reader.position..<end]
            // Both paths have the same first 'common' bytes. Compare the tails
            // before overwriting the previous path in our reusable buffer.
            guard path[Int(common)...].lexicographicallyPrecedes(tail), !tail.contains(0) else {
                throw SnapshotError.corrupt
            }
            path.removeLast(path.count - Int(common))
            path.append(contentsOf: tail)
            expanded += path.count
            reader.position = end
            guard path.first == 47, String(bytes: path, encoding: .utf8) != nil else {
                throw SnapshotError.corrupt
            }
            path.withUnsafeBufferPointer { table.appendPath($0) }
        }
        let bitmap = (rows + 7) / 8
        guard bytes.count - reader.position >= bitmap + rows * 2 else { throw SnapshotError.corrupt }
        for i in 0..<bitmap { table.setDirectoryByte(bytes[reader.position + i], at: i) }
        reader.position += bitmap
        for i in 0..<rows {
            let size = try reader.next()
            guard size <= UInt64(Int64.max) + 1 else { throw SnapshotError.corrupt }
            table.sizes.append(size == 0 || table.isDirectory(i) ? -1 : Int64(size - 1))
        }
        for i in 0..<rows {
            if i & 4095 == 0 { try Task.checkCancellation() }
            let time = try reader.next()
            guard time <= UInt64(Int64.max) + 1 else { throw SnapshotError.corrupt }
            table.modified.append(time == 0 ? .nan : Double(time - 1) / 1000)
        }
        guard reader.position == bytes.count else { throw SnapshotError.corrupt }
        return table
    }
}
