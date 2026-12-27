import Foundation

public enum AppPaths {
    public static let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                        in: .userDomainMask)[0]
        .appendingPathComponent("EverythingMac", isDirectory: true)
    public static let snapshot = support.appendingPathComponent("index.emidx")
    public static let exclusions = support.appendingPathComponent("excluded-directories.json")
}

public enum Paths {
    public static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        // Lexical normalization preserves /private paths and never resolves a symlink.
        let absolute = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
        var components = [Substring]()
        for part in absolute.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if !components.isEmpty { components.removeLast() }
            } else {
                components.append(part)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    public static func normalized(_ paths: [String]) -> [String] {
        Set(paths.map(normalize).filter { !$0.isEmpty }).sorted()
    }

    public static func contains(_ path: String, in root: String) -> Bool {
        root == "/" ? path.hasPrefix("/") : (path == root || path.hasPrefix(root + "/"))
    }

    public static func outermost(_ paths: [String]) -> [String] {
        var roots = [String]()
        for path in normalized(paths) where !roots.contains(where: { contains(path, in: $0) }) {
            roots.append(path)
        }
        return roots
    }
}

public struct DirectoryExclusions: Sendable {
    public static let packages: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "appex", "qlgenerator", "mdimporter",
        "xcodeproj", "xcworkspace"
    ]
    private static let ignoredNames: Set<String> = [
        "node_modules", ".npm", ".pnpm-store", ".yarn", "bower_components", ".cargo",
        ".rustup", "Pods", "Carthage", "site-packages", ".venv", "__pycache__", ".pytest_cache",
        ".mypy_cache", ".ruff_cache", ".tox", "DerivedData", "Caches", ".gradle", ".swiftpm",
        ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".git", ".svn", ".hg",
        ".terraform", ".vagrant", ".idea", ".vscode", ".vs", ".Trash", ".Spotlight-V100",
        ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems"
    ]
    private static let systemRoots = ["/System", "/usr", "/private/var"]
    public let directories: [String]
    private let userSet: Set<String>

    public init(_ directories: [String] = []) {
        self.directories = Paths.normalized(directories)
        userSet = Set(self.directories)
    }

    public static func isPackage(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        return packages.contains(name[name.index(after: dot)...].lowercased())
    }

    // During traversal, the parent has already passed all checks.
    func skipsChild(path: String, name: String, parent: String, isDirectory: Bool) -> Bool {
        if userSet.contains(path) || Self.systemRoots.contains(path) { return true }
        guard isDirectory else { return false }
        return Self.ignoredNames.contains(name) || (name == "pkg" && parent.hasSuffix("/go"))
    }

    // An event can arrive for a descendant without an event for its parent.
    public func excludes(_ path: String, isDirectory: Bool = true) -> Bool {
        if Self.systemRoots.contains(where: { Paths.contains(path, in: $0) }) ||
            directories.contains(where: { Paths.contains(path, in: $0) }) { return true }
        let parts = path.split(separator: "/")
        for (i, part) in parts.enumerated() {
            let ancestor = i < parts.count - 1
            if !ancestor && !isDirectory { break }
            let name = String(part)
            if Self.ignoredNames.contains(name) || (part == "pkg" && i > 0 && parts[i - 1] == "go") ||
                (ancestor && Self.isPackage(name)) { return true }
        }
        return false
    }

    public static func load(from url: URL = AppPaths.exclusions) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return Self(try JSONDecoder().decode([String].self, from: Data(contentsOf: url)))
    }

    public func save(to url: URL = AppPaths.exclusions) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(directories).write(to: url, options: .atomic)
    }
}

public enum FileType: String, CaseIterable, Sendable {
    case all = "All", files = "Files", folders = "Folders"
}

public struct SearchFilters: Equatable, Sendable {
    public var type: FileType
    public var root: String?
    public var skipped: [String]

    public init(type: FileType = .all, root: String? = nil, skipped: [String] = []) {
        self.type = type
        self.root = root
        self.skipped = skipped
    }

    public var count: Int { (type == .all ? 0 : 1) + (root == nil ? 0 : 1) + skipped.count }
}

public struct FileRecord: Sendable, Equatable, Identifiable {
    public let path: String
    public let isDirectory: Bool
    public let size: Int64?
    public let modified: Date?
    public var id: String { path }
    public var name: String {
        let bytes = path.utf8
        guard let slash = bytes.lastIndex(of: 47) else { return path }
        let start = bytes.index(after: slash)
        if start == bytes.endIndex { return path.split(separator: "/").last.map(String.init) ?? "/" }
        return String(decoding: bytes[start...], as: UTF8.self)
    }

    public init(path: String, isDirectory: Bool = false, size: Int64? = nil, modified: Date? = nil) {
        self.path = path
        self.isDirectory = isDirectory
        self.size = isDirectory ? nil : size
        self.modified = modified
    }
}

public typealias SearchResult = FileRecord
