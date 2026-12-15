import Foundation
import Darwin

public struct ScanProgress: Sendable {
    public let scope: String
    public let count: Int
}

private actor ScanBuffer {
    private var records: [FileRecord] = []
    let onProgress: @Sendable (ScanProgress) async -> Void

    init(_ onProgress: @escaping @Sendable (ScanProgress) async -> Void) {
        self.onProgress = onProgress
    }

    func add(_ batch: [FileRecord], scope: String) async {
        records.append(contentsOf: batch)
        await onProgress(ScanProgress(scope: scope, count: records.count))
    }

    func take() -> [FileRecord] {
        defer { records = [] }
        return records
    }
}

public struct FileScanner: Sendable {
    public let exclusions: DirectoryExclusions
    let batchSize: Int
    private let workers = max(2, min(12, ProcessInfo.processInfo.activeProcessorCount))

    public init(exclusions: DirectoryExclusions = DirectoryExclusions(), batchSize: Int = 20_000) {
        self.exclusions = exclusions
        self.batchSize = max(1, batchSize)
    }

    public static func mountedVolumes() -> (roots: [String], ignored: [String]) {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsBrowsableKey, .isHiddenKey]
        let manager = FileManager.default
        let visible = manager.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                options: .skipHiddenVolumes) ?? []
        let roots = visible.compactMap { url -> String? in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsLocal == true, values.volumeIsBrowsable != false,
                  values.isHidden != true else { return nil }
            return url.path
        }
        // Traversing / also reaches mounted volumes. Prune ineligible mount points there.
        let all = manager.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        let builtIn = DirectoryExclusions()
        let ignored = all.map(\.path).filter { path in
            path != "/" && !roots.contains(path) && !builtIn.excludes(path)
        }
        return (roots.isEmpty ? ["/"] : Paths.outermost(roots), Paths.outermost(ignored))
    }

    private func metadata(_ path: String) -> FileRecord? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return nil }
        let directory = kind == S_IFDIR
        guard access(path, directory ? R_OK | X_OK : R_OK) == 0 else { return nil }
        let time = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return FileRecord(path: path, isDirectory: directory, size: directory ? nil : info.st_size,
                          modified: Date(timeIntervalSince1970: time))
    }

    // Read one directory at a time, retaining neither dirent pointers nor open parent handles.
    private func visit(_ path: String, scope: String, next: inout [String],
                       batch: inout [FileRecord], output: ScanBuffer) async throws {
        guard let dir = opendir(path) else { return }
        defer { closedir(dir) }
        let prefix = path == "/" ? path : path + "/"
        while let entry = readdir(dir) {
            try Task.checkCancellation()
            let kind = Int32(entry.pointee.d_type)
            if kind != DT_DIR && kind != DT_REG && kind != DT_UNKNOWN { continue }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: length + 1) { String(validatingUTF8: $0) }
            }
            guard let name, name != ".", name != ".." else { continue }
            let child = prefix + name
            if kind != DT_UNKNOWN && exclusions.skipsChild(path: child, name: name, parent: path,
                                                           isDirectory: kind == DT_DIR) { continue }
            guard let record = metadata(child) else { continue }
            if kind == DT_UNKNOWN && exclusions.skipsChild(path: child, name: name, parent: path,
                                                          isDirectory: record.isDirectory) { continue }
            batch.append(record)
            if record.isDirectory && !DirectoryExclusions.isPackage(name) { next.append(child) }
            if batch.count >= batchSize {
                await output.add(batch, scope: scope)
                batch.removeAll(keepingCapacity: true)
            }
        }
    }

    private func depthFirst(_ scope: String, into output: ScanBuffer) async throws {
        var pending = [scope], batch = [FileRecord]()
        batch.reserveCapacity(batchSize)
        while let path = pending.popLast() {
            try Task.checkCancellation()
            try await visit(path, scope: scope, next: &pending, batch: &batch, output: output)
        }
        if !batch.isEmpty { await output.add(batch, scope: scope) }
    }

    public func scan(roots: [String],
                     progress: @escaping @Sendable (ScanProgress) async -> Void = { _ in })
        async throws -> [FileRecord] {
        let output = ScanBuffer(progress)
        var frontier = [String](), batch = [FileRecord]()
        for root in Paths.outermost(roots) {
            try Task.checkCancellation()
            guard let record = metadata(root),
                  !exclusions.excludes(root, isDirectory: record.isDirectory) else { continue }
            batch.append(record)
            if record.isDirectory && !DirectoryExclusions.isPackage(record.name) { frontier.append(root) }
        }
        for _ in 0..<6 {
            if frontier.isEmpty || frontier.count >= workers * 2 { break }
            var next = [String]()
            for scope in frontier {
                try Task.checkCancellation()
                try await visit(scope, scope: scope, next: &next, batch: &batch, output: output)
            }
            frontier = next
        }
        if !batch.isEmpty { await output.add(batch, scope: roots.first ?? "/") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var active = 0
            for scope in frontier {
                if active == workers { try await group.next(); active -= 1 }
                try Task.checkCancellation()
                group.addTask { try await depthFirst(scope, into: output) }
                active += 1
            }
            try await group.waitForAll()
        }
        try Task.checkCancellation()
        return await output.take()
    }

    public func changes(for events: [FileEvent]) async throws -> [IndexChange] {
        var changes = [IndexChange]()
        for event in FileEvent.merged(events) {
            try Task.checkCancellation()
            let path = event.path
            guard !exclusions.excludes(path, isDirectory: false), let record = metadata(path),
                  !exclusions.excludes(path, isDirectory: record.isDirectory) else {
                changes.append(.replace(path: path, records: []))
                continue
            }
            if event.recursive {
                let replacement = record.isDirectory ? try await scan(roots: [path]) : [record]
                changes.append(.replace(path: path, records: replacement))
            } else {
                changes.append(.update(record))
            }
        }
        return changes
    }
}
