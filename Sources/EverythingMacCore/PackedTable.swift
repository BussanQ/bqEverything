import Foundation

// Rows are still ordered by the original, unmodified UTF-8 path. Store a shared
// directory prefix (including the slash) once per run of siblings. Names stay
// contiguous so a name query never needs to walk a parent path.
struct PackedTable: Sendable {
    private(set) var names = [UInt8]()
    private(set) var offsets = [0]
    private var parents = [UInt8]()
    private var parentOffsets = [0]
    private var sharedLengths = [UInt16]()
    private var lastParent = [UInt8]()
    private(set) var parentIDs = [UInt32]()
    private(set) var grams = [UInt64]()
    private(set) var directoryBits = [UInt64]()
    var sizes = [Int64]()
    var modified = [Double]()
    var count: Int { parentIDs.count }

    mutating func reserve(_ rows: Int, nameBytes: Int) {
        offsets.reserveCapacity(rows + 1)
        parentIDs.reserveCapacity(rows)
        grams.reserveCapacity((rows + 63) & ~63)
        directoryBits.reserveCapacity((rows + 63) / 64)
        sizes.reserveCapacity(rows)
        modified.reserveCapacity(rows)
        names.reserveCapacity(nameBytes)
    }

    @inline(__always)
    func isDirectory(_ row: Int) -> Bool {
        directoryBits[row >> 6] & (1 &<< row) != 0
    }

    mutating func setDirectoryByte(_ byte: UInt8, at index: Int) {
        directoryBits[index >> 3] |= UInt64(byte) << ((index & 7) * 8)
    }

    @inline(__always)
    func parentLength(_ row: Int) -> Int {
        let id = Int(parentIDs[row])
        return Int(sharedLengths[id]) + parentOffsets[id + 1] - parentOffsets[id]
    }

    // Each group of 16 directories references its first prefix directly.
    // No chain traversal is required, even for a random binary-search probe.
    private func parentParts(_ row: Int) -> (head: Range<Int>, tail: Range<Int>) {
        let id = Int(parentIDs[row])
        let start = parentOffsets[id & ~15]
        return (start..<(start + Int(sharedLengths[id])), parentOffsets[id]..<parentOffsets[id + 1])
    }

    private mutating func appendParent(_ parent: Bytes) {
        if sharedLengths.isEmpty || !lastParent.elementsEqual(parent) {
            let id = sharedLengths.count
            let anchor = id & ~15
            var shared = 0
            if id != anchor {
                let start = parentOffsets[anchor]
                let limit = min(parent.count, parentOffsets[anchor + 1] - start, Int(UInt16.max))
                while shared < limit && parent[shared] == parents[start + shared] { shared += 1 }
            }
            sharedLengths.append(UInt16(shared))
            parents.append(contentsOf: parent[shared...])
            parentOffsets.append(parents.count)
            lastParent.removeAll(keepingCapacity: true)
            lastParent.append(contentsOf: parent)
        }
        parentIDs.append(UInt32(sharedLengths.count - 1))
    }

    func copyParent(_ row: Int, into buffer: inout [UInt8]) {
        let (head, tail) = parentParts(row)
        buffer.removeAll(keepingCapacity: true)
        parents.withUnsafeBufferPointer { bytes in
            buffer.append(contentsOf: Bytes(rebasing: bytes[head]))
            buffer.append(contentsOf: Bytes(rebasing: bytes[tail]))
        }
    }

    func copyPath(_ row: Int, into buffer: inout [UInt8]) {
        copyParent(row, into: &buffer)
        buffer.append(contentsOf: names[offsets[row]..<offsets[row + 1]])
    }

    func result(_ row: Int) -> SearchResult {
        var bytes = [UInt8]()
        copyPath(row, into: &bytes)
        return FileRecord(path: String(decoding: bytes, as: UTF8.self), isDirectory: isDirectory(row),
                          size: sizes[row] == -1 ? nil : sizes[row],
                          modified: modified[row].isFinite ? Date(timeIntervalSince1970: modified[row]) : nil)
    }

    // Compare the original UTF-8 pieces directly, without decoding or allocating.
    private func compare(_ row: Int, to key: [UInt8]) -> Int {
        let (head, tail) = parentParts(row)
        for j in 0..<min(head.count, key.count) {
            let byte = parents[head.lowerBound + j]
            if byte != key[j] { return Int(byte) - Int(key[j]) }
        }
        if head.count > key.count { return 1 }
        for j in 0..<min(tail.count, key.count - head.count) {
            let byte = parents[tail.lowerBound + j]
            if byte != key[head.count + j] { return Int(byte) - Int(key[head.count + j]) }
        }
        let shared = head.count + tail.count
        if shared > key.count { return 1 }
        let start = offsets[row], length = offsets[row + 1] - start
        for j in 0..<min(length, key.count - shared) {
            let byte = names[start + j]
            if byte != key[shared + j] { return Int(byte) - Int(key[shared + j]) }
        }
        return shared + length - key.count
    }

    func lowerBound(_ key: [UInt8]) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if compare(mid, to: key) < 0 { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func row(_ key: [UInt8]) -> Int? {
        let row = lowerBound(key)
        return row < count && compare(row, to: key) == 0 ? row : nil
    }

    func descendants(_ key: [UInt8]) -> Range<Int> {
        if key == [47] { return 0..<count }
        return lowerBound(key + [47])..<lowerBound(key + [48])
    }

    mutating func appendPath(_ path: Bytes) {
        var start = path.count
        while start > 0 && path[start - 1] != 47 { start -= 1 }
        if path.count == 1 { start = 0 } // The name of / is /.
        let row = count
        appendParent(Bytes(rebasing: path[..<start]))
        names.append(contentsOf: path[start...])
        offsets.append(names.count)

        // Transpose the per-name trigram signatures. Each UInt64 selects up
        // to 64 rows. Hash collisions only trigger an extra exact match.
        let block = row & ~63
        if row == block {
            directoryBits.append(0)
            grams.append(contentsOf: repeatElement(0, count: 64))
        }
        if path.count - start >= 3 {
            let bit = UInt64(1) &<< row
            var a = asciiLower(path[start]), b = asciiLower(path[start + 1])
            for index in (start + 2)..<path.count {
                let c = asciiLower(path[index])
                grams[block + gramBucket(a, b, c)] |= bit
                a = b
                b = c
            }
        }
    }

    private mutating func append(_ record: FileRecord) {
        var path = record.path
        let row = count
        path.withUTF8 { appendPath($0) }
        if record.isDirectory { directoryBits[row >> 6] |= 1 &<< row }
        sizes.append(record.size ?? -1)
        modified.append(record.modified?.timeIntervalSince1970 ?? .nan)
    }

    private mutating func append(row: Int, from other: PackedTable, scratch: inout [UInt8]) {
        other.copyPath(row, into: &scratch)
        let next = count
        scratch.withUnsafeBufferPointer { appendPath($0) }
        if other.isDirectory(row) { directoryBits[next >> 6] |= 1 &<< next }
        sizes.append(other.sizes[row])
        modified.append(other.modified[row])
    }

    static func sorted(_ records: [FileRecord]) throws -> Self {
        var table = Self()
        var comparisons = 0
        // Sort row numbers instead of making a second copy of every FileRecord.
        var order = Array(records.indices)
        try order.sort {
            comparisons &+= 1
            if comparisons & 0x3fff == 0 { try Task.checkCancellation() }
            return records[$0].path.utf8.lexicographicallyPrecedes(records[$1].path.utf8)
        }
        table.reserve(order.count, nameBytes: order.count * 24)
        for i in order.indices {
            if i & 4095 == 0 { try Task.checkCancellation() }
            let record = records[order[i]]
            if i + 1 == order.count || !record.path.utf8.elementsEqual(records[order[i + 1]].path.utf8) {
                table.append(record)
            }
        }
        return table
    }

    func merging(_ overlay: [String: FileRecord], invalid: IndexSet) throws -> Self {
        guard !invalid.isEmpty || !overlay.isEmpty else { return self }
        var comparisons = 0
        let extra = try overlay.values.sorted {
            comparisons &+= 1
            if comparisons & 0x3fff == 0 { try Task.checkCancellation() }
            return $0.path.utf8.lexicographicallyPrecedes($1.path.utf8)
        }
        var table = Self()
        table.reserve(count - invalid.count + extra.count, nameBytes: names.count + extra.count * 24)
        var j = 0
        var key = extra.isEmpty ? [] : Array(extra[0].path.utf8)
        var scratch = [UInt8]()
        for i in 0..<count {
            if i & 4095 == 0 { try Task.checkCancellation() }
            if invalid.contains(i) { continue }
            while j < extra.count && compare(i, to: key) > 0 {
                if j & 4095 == 0 { try Task.checkCancellation() }
                table.append(extra[j])
                j += 1
                if j < extra.count { key = Array(extra[j].path.utf8) }
            }
            table.append(row: i, from: self, scratch: &scratch)
        }
        while j < extra.count {
            if j & 4095 == 0 { try Task.checkCancellation() }
            table.append(extra[j])
            j += 1
        }
        return table
    }
}
