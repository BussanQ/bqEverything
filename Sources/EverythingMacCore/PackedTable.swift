import Foundation

// The final offset is a sentinel, so row lengths need no separate column.
struct PackedTable: Sendable {
    var bytes = [UInt8]()
    var offsets = [0]
    var directories = [Bool]()
    var sizes = [Int64]()
    var modified = [Double]()
    var count: Int { offsets.count - 1 }

    mutating func reserve(_ rows: Int, bytes byteCount: Int) {
        offsets.reserveCapacity(rows + 1)
        directories.reserveCapacity(rows)
        sizes.reserveCapacity(rows)
        modified.reserveCapacity(rows)
        bytes.reserveCapacity(byteCount)
    }

    func path(_ row: Int) -> ArraySlice<UInt8> {
        bytes[offsets[row]..<offsets[row + 1]]
    }

    func result(_ row: Int) -> SearchResult {
        FileRecord(path: String(decoding: path(row), as: UTF8.self), isDirectory: directories[row],
                   size: sizes[row] == -1 ? nil : sizes[row],
                   modified: modified[row].isFinite ? Date(timeIntervalSince1970: modified[row]) : nil)
    }

    func lowerBound(_ key: [UInt8]) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if path(mid).lexicographicallyPrecedes(key) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    func row(_ key: [UInt8]) -> Int? {
        let row = lowerBound(key)
        return row < count && path(row).elementsEqual(key) ? row : nil
    }

    func descendants(_ key: [UInt8]) -> Range<Int> {
        if key == [47] { return 0..<count }
        // '/' + 1 bounds every byte string beginning with key followed by '/'.
        return lowerBound(key + [47])..<lowerBound(key + [48])
    }

    mutating func append(_ record: FileRecord) {
        bytes.append(contentsOf: record.path.utf8)
        offsets.append(bytes.count)
        directories.append(record.isDirectory)
        sizes.append(record.size ?? -1)
        modified.append(record.modified?.timeIntervalSince1970 ?? .nan)
    }

    mutating func append(row: Int, from other: PackedTable) {
        bytes.append(contentsOf: other.path(row))
        offsets.append(bytes.count)
        directories.append(other.directories[row])
        sizes.append(other.sizes[row])
        modified.append(other.modified[row])
    }

    static func sorted(_ records: [FileRecord]) throws -> Self {
        var table = Self()
        var comparisons = 0
        var ordered = records
        try ordered.sort {
            comparisons &+= 1
            if comparisons & 0x3fff == 0 { try Task.checkCancellation() }
            return $0.path.utf8.lexicographicallyPrecedes($1.path.utf8)
        }
        table.reserve(ordered.count, bytes: ordered.reduce(0) { $0 + $1.path.utf8.count })
        for i in ordered.indices {
            if i & 4095 == 0 { try Task.checkCancellation() }
            if i + 1 == ordered.count || !ordered[i].path.utf8.elementsEqual(ordered[i + 1].path.utf8) {
                table.append(ordered[i])
            }
        }
        return table
    }

    func merging(_ overlay: [String: FileRecord], invalid: IndexSet) throws -> Self {
        guard !invalid.isEmpty || !overlay.isEmpty else { return self }
        let extra = try Self.sorted(Array(overlay.values))
        var table = Self()
        table.reserve(count - invalid.count + extra.count, bytes: bytes.count + extra.bytes.count)
        var j = 0
        for i in 0..<count {
            if i & 4095 == 0 { try Task.checkCancellation() }
            if invalid.contains(i) { continue }
            while j < extra.count && extra.path(j).lexicographicallyPrecedes(path(i)) {
                table.append(row: j, from: extra)
                j += 1
            }
            table.append(row: i, from: self)
        }
        while j < extra.count {
            if j & 4095 == 0 { try Task.checkCancellation() }
            table.append(row: j, from: extra)
            j += 1
        }
        return table
    }
}
