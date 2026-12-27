import Foundation

public enum IndexChange: Sendable {
    case update(FileRecord)
    case replace(path: String, records: [FileRecord])
}

public actor FileIndex {
    private let snapshotURL: URL
    private var table = PackedTable()
    private var invalid = IndexSet()
    private var overlay = [String: FileRecord]()
    private var exclusions = DirectoryExclusions()
    private var changes = 0
    private var lastSave = Date()
    private var revision: UInt64 = 0
    private var recent: (plan: SearchPlan, limit: Int, base: [Candidate])?

    public init(snapshotURL: URL = AppPaths.snapshot) {
        self.snapshotURL = snapshotURL
    }

    public var count: Int { table.count - invalid.count + overlay.count }

    private func install(_ next: PackedTable) {
        revision &+= 1
        recent = nil
        table = next
        invalid = IndexSet()
        overlay = [:]
        changes = 0
        lastSave = Date()
    }

    @discardableResult
    public func load(exclusions: DirectoryExclusions = DirectoryExclusions()) throws -> Bool {
        self.exclusions = exclusions
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else { return false }
        let next = try Snapshot.decode(Data(contentsOf: snapshotURL, options: .mappedIfSafe))
        try Task.checkCancellation()
        install(next)
        removeSubtrees(Set(exclusions.directories))
        return count > 0
    }

    public func finishBulkIndex(_ records: [FileRecord],
                                exclusions: DirectoryExclusions = DirectoryExclusions()) throws {
        try Task.checkCancellation()
        // A cancelled scan or failed write must leave the last usable generation intact.
        var next = try PackedTable.sorted(records)
        var omitted = IndexSet()
        for path in exclusions.directories {
            let key = Array(path.utf8)
            if let row = next.row(key) { omitted.insert(row) }
            omitted.insert(integersIn: next.descendants(key))
        }
        if !omitted.isEmpty { next = try next.merging([:], invalid: omitted) }
        try Snapshot.write(next, to: snapshotURL)
        self.exclusions = exclusions
        install(next)
    }

    private func removeSubtrees(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        let previous = count
        for path in paths {
            let key = Array(path.utf8)
            if let row = table.row(key) { invalid.insert(row) }
            invalid.insert(integersIn: table.descendants(key))
        }
        // Check each overlay key once even if a batch contains thousands of deletions.
        let removed = overlay.keys.filter { path in
            if paths.count == 1 { return Paths.contains(path, in: paths.first!) }
            if paths.contains(path) || paths.contains("/") { return true }
            var ancestor = path[...]
            while let slash = ancestor.lastIndex(of: "/"), slash != ancestor.startIndex {
                ancestor = ancestor[..<slash]
                if paths.contains(String(ancestor)) { return true }
            }
            return false
        }
        for name in removed { overlay.removeValue(forKey: name) }
        changes += previous - count
    }

    private func update(_ record: FileRecord) {
        if overlay[record.path] == record { return }
        if let row = table.row(Array(record.path.utf8)) { invalid.insert(row) }
        overlay[record.path] = record
        changes += 1
    }

    @discardableResult
    public func apply(_ batch: [IndexChange]) -> Bool {
        let before = changes
        var removals = Set<String>()
        for change in batch {
            switch change {
            case .update(let record):
                if exclusions.excludes(record.path, isDirectory: record.isDirectory) {
                    removals.insert(record.path)
                } else {
                    if !removals.isEmpty {
                        removeSubtrees(removals)
                        removals.removeAll(keepingCapacity: true)
                    }
                    update(record)
                }
            case .replace(let path, let records):
                removals.insert(path)
                if records.isEmpty { continue }
                removeSubtrees(removals)
                removals.removeAll(keepingCapacity: true)
                for record in records where !exclusions.excludes(record.path, isDirectory: record.isDirectory) {
                    update(record)
                }
            }
        }
        removeSubtrees(removals)
        if changes != before { revision &+= 1 }
        return changes != before
    }

    public func setExclusions(_ rules: DirectoryExclusions) {
        revision &+= 1
        exclusions = rules
        removeSubtrees(Set(rules.directories))
    }

    public func search(_ query: SearchQuery, filters: SearchFilters = SearchFilters(),
                       limit: Int = 1_000) async -> [SearchResult] {
        guard limit > 0, !Task.isCancelled, !query.conflicts(with: filters.type) else { return [] }
        let plan = SearchPlan(query: query, filters: filters, permanent: exclusions.directories)
        let reader = IndexReader(table: table, invalid: invalid, overlay: overlay)
        let version = revision
        // Between installs base rows can only disappear. If none of the last
        // winners disappeared, new filesystem events only require an overlay scan.
        var cached: [Candidate]?
        if let recent, recent.limit == limit, recent.plan == plan,
           !recent.base.contains(where: { invalid.contains($0.row) }) {
            cached = recent.base
        }
        let found = await reader.search(plan, limit: limit, cached: cached)
        guard !Task.isCancelled else { return [] }
        if revision == version && limit <= 1_000 {
            recent = (plan, limit, found.base)
        }
        return found.results
    }

    public func checkpoint(now: Date = Date()) async throws {
        guard changes >= 5_000 && now.timeIntervalSince(lastSave) >= 60 else { return }
        try await flush()
    }

    // Let searches read the current table and overlay while compaction and LZFSE run.
    private nonisolated func prepare(_ view: IndexReader) async throws -> (PackedTable, Data) {
        let next = try view.table.merging(view.overlay, invalid: view.invalid)
        return (next, try Snapshot.encode(next))
    }

    public func flush() async throws {
        while changes > 0 {
            let version = revision
            let view = IndexReader(table: table, invalid: invalid, overlay: overlay)
            let (next, bytes) = try await prepare(view)
            try Task.checkCancellation()
            guard version == revision else { continue }
            try Snapshot.write(bytes, to: snapshotURL)
            install(next)
        }
    }
}
