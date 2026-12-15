import Foundation

private struct Candidate {
    let rank: Int
    let directory: Bool
    let length: Int
    let row: Int
    let extra: FileRecord?

    func better(than other: Self) -> Bool {
        if rank != other.rank { return rank < other.rank }
        if directory != other.directory { return directory }
        if length != other.length { return length < other.length }
        if row != other.row { return row < other.row }
        guard let extra, let rhs = other.extra else { return false }
        return extra.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
    }
}

// Worst candidate at the root. A noncompetitive match never enters the buffer.
private struct TopK {
    let limit: Int
    var heap: [Candidate] = []

    mutating func insert(_ value: Candidate) {
        if heap.count < limit {
            var i = heap.count
            heap.append(value)
            while i > 0 {
                let parent = (i - 1) / 2
                guard heap[parent].better(than: value) else { break }
                heap[i] = heap[parent]
                i = parent
            }
            heap[i] = value
        } else if value.better(than: heap[0]) {
            var i = 0
            while i * 2 + 1 < limit {
                var worse = i * 2 + 1
                if worse + 1 < limit && heap[worse].better(than: heap[worse + 1]) { worse += 1 }
                guard value.better(than: heap[worse]) else { break }
                heap[i] = heap[worse]
                i = worse
            }
            heap[i] = value
        }
    }
}

struct IndexReader: Sendable {
    let table: PackedTable
    let invalid: IndexSet
    let overlay: [String: FileRecord]

    private func scan(_ range: Range<Int>, plan: SearchPlan, limit: Int, includeOverlay: Bool) -> [Candidate] {
        var top = TopK(limit: limit)
        let hasInvalid = !invalid.isEmpty
        table.bytes.withUnsafeBufferPointer { buffer in
            for row in range {
                if row & 4095 == 0 && Task.isCancelled { return }
                if hasInvalid && invalid.contains(row) { continue }
                let path = Bytes(rebasing: buffer[table.offsets[row]..<table.offsets[row + 1]])
                let dir = table.directories[row]
                if let rank = plan.rank(path: path, directory: dir) {
                    top.insert(Candidate(rank: rank, directory: dir, length: path.count,
                                         row: row, extra: nil))
                }
            }
        }
        if includeOverlay && !Task.isCancelled {
            for (i, record) in overlay.values.enumerated() {
                if i & 4095 == 0 && Task.isCancelled { return [] }
                var path = record.path
                path.withUTF8 { bytes in
                    if let rank = plan.rank(path: bytes, directory: record.isDirectory) {
                        top.insert(Candidate(rank: rank, directory: record.isDirectory,
                                             length: bytes.count, row: .max, extra: record))
                    }
                }
            }
        }
        return top.heap
    }

    func search(_ plan: SearchPlan, limit: Int) async -> [SearchResult] {
        let workers = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount,
                                 (table.count + 49_999) / 50_000))
        return await withTaskGroup(of: [Candidate].self) { group in
            for w in 0..<workers {
                let start = table.count * w / workers
                let end = table.count * (w + 1) / workers
                group.addTask {
                    scan(start..<end, plan: plan, limit: limit, includeOverlay: w == 0)
                }
            }
            var best = TopK(limit: limit)
            for await chunk in group {
                if Task.isCancelled { return [] }
                for item in chunk { best.insert(item) }
            }
            let sorted = best.heap.sorted { $0.better(than: $1) }
            if Task.isCancelled { return [] }
            return sorted.map { $0.extra ?? table.result($0.row) }
        }
    }
}
