import Foundation

struct Candidate: Sendable {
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

    private func subtree(_ key: [UInt8]) -> IndexSet {
        var rows = IndexSet(integersIn: table.descendants(key))
        // The exact directory and its descendants need not be contiguous.
        // For example, /A.old sorts between /A and /A/child.
        if let row = table.row(key) { rows.insert(row) }
        return rows
    }

    private func scanRanges(_ plan: SearchPlan) -> [[Range<Int>]] {
        var rows = plan.root.map(subtree) ?? IndexSet(integersIn: 0..<table.count)
        for key in plan.skipped { rows.subtract(subtree(key)) }
        if !invalid.isEmpty { rows.subtract(invalid) }
        if rows.isEmpty { return [] }

        let workers = min(4, ProcessInfo.processInfo.activeProcessorCount, (rows.count + 49_999) / 50_000)
        let target = (rows.count + workers - 1) / workers
        var parts = [[Range<Int>]]()
        var part = [Range<Int>]()
        var room = target
        for range in rows.rangeView {
            var start = range.lowerBound
            while start < range.upperBound {
                let end = min(start + room, range.upperBound)
                part.append(start..<end)
                room -= end - start
                if room == 0 {
                    parts.append(part)
                    part = []
                    room = target
                }
                start = end
            }
        }
        if !part.isEmpty { parts.append(part) }
        return parts
    }

    private func scan(_ ranges: [Range<Int>], plan: SearchPlan, limit: Int) -> [Candidate] {
        var top = TopK(limit: limit)
        let needsPath = !plan.query.paths.isEmpty
        var lastParent: UInt32?
        var pathCheck = SearchPlan.PathCheck.pass
        var scratch = [UInt8]()
        let first = plan.query.names.first ?? plan.query.paths.first
        let exactLength = first?.wildcard == false ? first?.bytes.count : nil
        let pathOnlyWithSlash = plan.query.names.isEmpty && plan.firstPathHasSlash
        var blocks = 0

        return table.names.withUnsafeBufferPointer { buffer in
            for range in ranges {
                var block = range.lowerBound & ~63
                while block < range.upperBound {
                    defer { block += 64 }
                    if blocks & 63 == 0 && Task.isCancelled { return [] }
                    blocks += 1
                    let directories = table.directoryBits[block >> 6]
                    var bits = UInt64.max
                    if plan.type == .folders { bits = directories }
                    if plan.type == .files { bits = ~directories }
                    if top.heap.count == limit && top.heap[0].rank == 0 && top.heap[0].directory {
                        bits &= directories
                    }
                    if block < range.lowerBound { bits &= UInt64.max << (range.lowerBound - block) }
                    if block + 64 > range.upperBound { bits &= UInt64.max >> (block + 64 - range.upperBound) }
                    for bucket in plan.buckets {
                        bits &= table.grams[block + bucket]
                        if bits == 0 { break }
                    }

                    while bits != 0 {
                        let row = block + bits.trailingZeroBitCount
                        bits &= bits - 1
                        let start = table.offsets[row], end = table.offsets[row + 1]
                        let length = end - start + table.parentLength(row)
                        let directory = directories & (1 &<< row) != 0
                        // We visit rows in ascending order. With an equal score, type and
                        // path length the new row can never displace an earlier one.
                        if top.heap.count == limit {
                            let worst = top.heap[0]
                            let bestRank: Int
                            if pathOnlyWithSlash && end - start != 1 {
                                bestRank = 2
                            } else {
                                bestRank = exactLength == nil || exactLength == end - start ? 0 : 1
                            }
                            if bestRank > worst.rank { continue }
                            if bestRank == worst.rank {
                                if !directory && worst.directory { continue }
                                if directory == worst.directory && length >= worst.length { continue }
                            }
                        }
                        if needsPath {
                            let id = table.parentIDs[row]
                            if id != lastParent {
                                lastParent = id
                                table.copyParent(row, into: &scratch)
                                pathCheck = scratch.withUnsafeBufferPointer(plan.checkParent)
                            }
                            if pathCheck == .reject { continue }
                        }
                        let name = Bytes(rebasing: buffer[start..<end])
                        guard let rank = plan.nameRank(name, requirePathMatch: pathCheck == .name) else { continue }
                        if pathCheck == .full {
                            scratch.append(contentsOf: name)
                            let matches = scratch.withUnsafeBufferPointer(plan.matchesPath)
                            scratch.removeLast(name.count)
                            if !matches { continue }
                        }
                        top.insert(Candidate(rank: rank, directory: directory, length: length, row: row, extra: nil))
                    }
                }
            }
            return top.heap
        }
    }

    private func searchBase(_ plan: SearchPlan, limit: Int) async -> [Candidate] {
        let ranges = scanRanges(plan)
        if ranges.isEmpty { return [] }
        if ranges.count == 1 { return scan(ranges[0], plan: plan, limit: limit) }
        return await withTaskGroup(of: [Candidate].self) { group in
            for part in ranges {
                group.addTask { scan(part, plan: plan, limit: limit) }
            }
            var best = TopK(limit: limit)
            for await chunk in group {
                if Task.isCancelled { return [] }
                for item in chunk { best.insert(item) }
            }
            return best.heap
        }
    }

    func search(_ plan: SearchPlan, limit: Int, cached: [Candidate]?) async -> (base: [Candidate], results: [SearchResult]) {
        let base: [Candidate]
        if let cached { base = cached } else { base = await searchBase(plan, limit: limit) }
        if Task.isCancelled { return ([], []) }
        var best = TopK(limit: limit, heap: base)
        for (i, record) in overlay.values.enumerated() {
            if i & 4095 == 0 && Task.isCancelled { return ([], []) }
            var path = record.path
            path.withUTF8 { bytes in
                if let rank = plan.rank(path: bytes, directory: record.isDirectory) {
                    best.insert(Candidate(rank: rank, directory: record.isDirectory,
                                          length: bytes.count, row: .max, extra: record))
                }
            }
        }
        let sorted = best.heap.sorted { $0.better(than: $1) }
        if Task.isCancelled { return ([], []) }
        return (base, sorted.map { $0.extra ?? table.result($0.row) })
    }
}
