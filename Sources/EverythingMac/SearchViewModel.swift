import SwiftUI
import AppKit
import EverythingMacCore

@MainActor
final class SearchViewModel: ObservableObject {
    enum Status { case idle, indexing, ready, failed(String) }
    enum Hint { case none, short, conflict }
    static let limit = 100

    @Published var text = "" { didSet { search(debounce: true) } }
    @Published var filters = SearchFilters() { didSet { search(debounce: true) } }
    @Published var selection = Set<String>()
    @Published var order = [KeyPathComparator<SearchResult>]()
    @Published var needsAccess = false
    @Published private(set) var results = [SearchResult]()
    @Published private(set) var hint = Hint.none
    @Published private(set) var status = Status.idle
    @Published private(set) var progress: ScanProgress?
    @Published private(set) var indexed = 0
    @Published private(set) var excluded = [String]()
    @Published private(set) var editingIndex = false

    var displayed: [SearchResult] { order.isEmpty ? results : results.sorted(using: order) }
    var indexing: Bool { if case .indexing = status { return true }; return false }
    var canEdit: Bool { !indexing && !editingIndex && settingsLoaded }
    var resultText: String {
        switch hint {
        case .conflict: return "0 results — conflicting type filters"
        case .short: return "Type at least 3 characters to search"
        case .none: return results.count == 1 ? "1 result" : "\(results.count) results"
        }
    }

    private let index = FileIndex()
    private let watcher = FileEventWatcher()
    private var roots = [String]()
    private var ignoredVolumes = [String]()
    private var activeRules: DirectoryExclusions { DirectoryExclusions(excluded + ignoredVolumes) }
    private var settingsLoaded = false
    private var started = false
    private var closing = false
    private var generation = 0
    private var rebuildPending = false
    private var pending = [String: Bool]()
    private var buildTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var editTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    func start() {
        guard !started else { return }
        started = true
        rebuild(loadFirst: true)
    }

    private func search(debounce: Bool = false) {
        searchTask?.cancel()
        let query = SearchQuery(text)
        let filter = filters
        hint = query.conflicts(with: filter.type) ? .conflict : (query.meetsMinimumLength ? .none : .short)
        guard hint == .none && !indexing && !closing else {
            if !selection.isEmpty { selection.removeAll() }
            if !results.isEmpty { results = [] }
            return
        }
        searchTask = Task {
            if debounce {
                do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return }
            }
            let matches = await index.search(query, filters: filter, limit: Self.limit)
            guard !Task.isCancelled, matches != results else { return }
            if !selection.isEmpty { selection.formIntersection(matches.map(\.path)) }
            results = matches
        }
    }

    func rebuild(loadFirst: Bool = false) {
        guard !closing else { return }
        if editingIndex { rebuildPending = true; return }
        generation += 1
        let current = generation
        watcher.stop()
        let previousBuild = buildTask, previousEvents = eventTask
        previousBuild?.cancel()
        previousEvents?.cancel()
        eventTask = nil
        pending.removeAll()
        progress = nil
        status = .indexing
        search()
        buildTask = Task { [self] in
            await previousBuild?.value
            await previousEvents?.value
            guard !Task.isCancelled else { return }
            do {
                let environment = await FileOperations.startup()
                try Task.checkCancellation()
                roots = environment.roots
                ignoredVolumes = environment.ignored
                needsAccess = environment.needsAccess
                let settings = try await FileOperations.readExclusions()
                try Task.checkCancellation()
                settingsLoaded = true
                excluded = settings.directories
                let rules = activeRules
                var loaded = false
                if loadFirst { loaded = (try? await index.load(exclusions: rules)) == true }
                try Task.checkCancellation()
                if !loaded {
                    let records = try await FileScanner(exclusions: rules).scan(roots: roots) { [weak self] update in
                        await self?.showProgress(update, generation: current)
                    }
                    try Task.checkCancellation()
                    try await index.finishBulkIndex(records, exclusions: rules)
                }
                try Task.checkCancellation()
                try listen(current)
                status = .ready
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed(error.localizedDescription)
                if settingsLoaded && !roots.isEmpty { try? listen(current) }
            }
            let total = await index.count
            guard !Task.isCancelled else { return }
            indexed = total
            progress = nil
            buildTask = nil
            search()
            drainEvents()
        }
    }

    private func showProgress(_ next: ScanProgress, generation id: Int) {
        if generation == id && !closing && next.count >= (progress?.count ?? 0) { progress = next }
    }

    private func listen(_ id: Int) throws {
        try watcher.start(roots: roots) { [weak self] batch in
            Task { @MainActor in
                guard let self, self.generation == id && !self.closing else { return }
                switch batch {
                case .rebuild:
                    self.rebuild()
                case .changes(let events):
                    for event in events {
                        self.pending[event.path] = event.recursive || self.pending[event.path] == true
                    }
                    self.drainEvents()
                }
            }
        }
    }

    private func drainEvents() {
        guard !editingIndex, !closing, buildTask == nil, eventTask == nil, !pending.isEmpty else { return }
        let scanner = FileScanner(exclusions: activeRules)
        eventTask = Task {
            while !pending.isEmpty && !editingIndex {
                let events = pending.map { FileEvent($0.key, recursive: $0.value) }
                pending.removeAll()
                do {
                    let changes = try await scanner.changes(for: events)
                    try Task.checkCancellation()
                    if await index.apply(changes) {
                        let total = await index.count
                        try Task.checkCancellation()
                        indexed = total
                        search()
                    }
                    try await index.checkpoint()
                } catch {
                    guard !Task.isCancelled else { return }
                    status = .failed(error.localizedDescription)
                }
                if Task.isCancelled { return }
            }
            eventTask = nil
        }
    }

    // Serialize user changes with event batches. Never cancel an in-flight Trash operation.
    private func edit(_ operation: @escaping @MainActor () async throws -> Void) {
        guard canEdit && !closing else { return }
        editingIndex = true
        let prior = eventTask
        editTask = Task {
            await prior?.value
            do {
                try await operation()
            } catch {
                status = .failed(error.localizedDescription)
                alert("Could not update the index", message: error.localizedDescription)
            }
            indexed = await index.count
            search()
            editingIndex = false
            editTask = nil
            if rebuildPending {
                rebuildPending = false
                rebuild()
            } else {
                drainEvents()
            }
        }
    }

    func changeExclusions(_ paths: [String]) {
        let rules = DirectoryExclusions(paths)
        guard rules.directories != excluded else { return }
        let restored = excluded.filter { !rules.directories.contains($0) && !rules.excludes($0) }
        edit { [self] in
            try await FileOperations.saveExclusions(rules)
            excluded = rules.directories
            await index.setExclusions(activeRules)
            indexed = await index.count
            search()
            if !restored.isEmpty {
                let scanner = FileScanner(exclusions: activeRules)
                let changes = try await scanner.changes(for: Paths.outermost(restored).map {
                    FileEvent($0, recursive: true)
                })
                await index.apply(changes)
                indexed = await index.count
                search()
            }
            try await index.flush()
        }
    }

    func trash(_ paths: Set<String>) {
        edit { [self] in
            let outcome = await FileOperations.trash(Array(paths))
            await index.apply(outcome.moved.map { .replace(path: $0, records: []) })
            selection = selection.filter { item in
                !outcome.moved.contains(where: { Paths.contains(item, in: $0) })
            }
            indexed = await index.count
            search()
            if !outcome.errors.isEmpty {
                alert("Could not move some items to Trash", message: outcome.errors.joined(separator: "\n\n"))
            }
            try await index.checkpoint()
        }
    }

    func target(_ ids: Set<String>) -> String? {
        displayed.first(where: { ids.contains($0.path) })?.path
    }

    func open(_ path: String) {
        if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) {
            alert("Could not open item", message: path)
        }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func copy(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    func directories(multiple: Bool) -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = multiple
        panel.prompt = "Choose"
        return panel.runModal() == .OK ? Paths.normalized(panel.urls.map(\.path)) : []
    }

    func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    private func alert(_ title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    func shutdown() async {
        closing = true
        generation += 1
        watcher.stop()
        searchTask?.cancel()
        buildTask?.cancel()
        await buildTask?.value
        await eventTask?.value
        await editTask?.value
        do { try await index.flush() }
        catch { alert("Could not save the index", message: error.localizedDescription) }
    }
}
