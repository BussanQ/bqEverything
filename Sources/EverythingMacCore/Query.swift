import Foundation

public struct SearchQuery: Sendable {
    public let caseSensitive: Bool
    public let wholeWord: Bool
    public let type: FileType
    public let meetsMinimumLength: Bool
    let names: [Term]
    let paths: [Term]

    public init(_ input: String) {
        let tokens = input.split(whereSeparator: \.isWhitespace)
        let sensitive = tokens.contains { $0.lowercased() == "-i" }
        let whole = tokens.contains { $0.lowercased() == "-w" }
        caseSensitive = sensitive
        wholeWord = whole
        var type = FileType.all
        var names = [Term](), paths = [Term]()
        var allowed = false
        for token in tokens {
            var value = token
            var path = false
            if token.lowercased() == "-i" || token.lowercased() == "-w" { continue }
            if let colon = token.firstIndex(of: ":") {
                let suffix = token[token.index(after: colon)...]
                switch token[..<colon].lowercased() {
                case "file", "files": type = .files; value = suffix
                case "folder", "folders": type = .folders; value = suffix
                case "path": path = true; value = suffix
                default: break
                }
            }
            guard !value.isEmpty else { continue }
            let term = Term(String(value), sensitive: sensitive, whole: whole)
            if value.filter({ $0 != "*" }).count >= 3 || (whole && !term.wildcard) {
                allowed = true
            }
            if path { paths.append(term) } else { names.append(term) }
        }
        self.names = names
        self.paths = paths
        self.type = type
        self.meetsMinimumLength = allowed || (names.isEmpty && paths.isEmpty)
    }

    public func conflicts(with filter: FileType) -> Bool {
        type != .all && filter != .all && type != filter
    }
}

typealias Bytes = UnsafeBufferPointer<UInt8>

struct Term: Sendable {
    let bytes: [UInt8]
    let wildcard: Bool
    let sensitive: Bool
    let whole: Bool

    init(_ text: String, sensitive: Bool, whole: Bool) {
        self.sensitive = sensitive
        self.whole = whole
        wildcard = text.utf8.contains(42)
        if sensitive {
            bytes = Array(text.utf8)
        } else if text.utf8.allSatisfy({ $0 < 128 }) {
            bytes = Array(text.lowercased().utf8)
        } else {
            bytes = Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased().utf8)
        }
    }

    @inline(__always)
    private func fold(_ b: UInt8) -> UInt8 {
        !sensitive && b >= 65 && b <= 90 ? (b | 32) : b
    }

    // Decode only the scalars immediately adjacent to a potential whole-word match.
    private func isWord(_ value: Bytes, at index: Int) -> Bool {
        guard value.indices.contains(index) else { return false }
        let byte = value[index]
        if byte < 128 {
            return byte == 95 || (byte >= 48 && byte <= 57) ||
                (byte | 32 >= 97 && byte | 32 <= 122)
        }
        var start = index
        while start > 0 && value[start] & 0xC0 == 0x80 { start -= 1 }
        var iterator = value[start...].makeIterator()
        var decoder = UTF8()
        guard case .scalarValue(let scalar) = decoder.decode(&iterator) else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default: return false
        }
    }

    // Returns the first valid substring offset. Glob matches are anchored at both ends.
    func firstMatch(_ value: Bytes) -> Int? {
        if wildcard { return glob(value) ? 0 : nil }
        let n = bytes.count
        guard n <= value.count else { return nil }
        if n == 0 { return 0 }
        let first = bytes[0]
        for i in 0...(value.count - n) where fold(value[i]) == first {
            var j = 1
            while j < n && fold(value[i + j]) == bytes[j] { j += 1 }
            if j == n && (!whole || (!isWord(value, at: i - 1) && !isWord(value, at: i + n))) {
                return i
            }
        }
        return nil
    }

    private func glob(_ value: Bytes) -> Bool {
        var i = 0, j = 0, star = -1, retry = 0
        while i < value.count {
            if j < bytes.count && bytes[j] == 42 {
                star = j
                retry = i
                j += 1
            } else if j < bytes.count && bytes[j] == fold(value[i]) {
                i += 1
                j += 1
            } else if star >= 0 {
                retry += 1
                i = retry
                j = star + 1
            } else {
                return false
            }
        }
        while j < bytes.count && bytes[j] == 42 { j += 1 }
        return j == bytes.count
    }
}

struct SearchPlan: Sendable {
    let query: SearchQuery
    let type: FileType
    let root: [UInt8]?
    let skipped: [[UInt8]]

    init(query: SearchQuery, filters: SearchFilters, permanent: [String]) {
        self.query = query
        type = query.type == .all ? filters.type : query.type
        root = filters.root.flatMap { $0.isEmpty ? nil : Array(Paths.normalize($0).utf8) }
        skipped = Paths.normalized(filters.skipped + permanent).map { Array($0.utf8) }
    }

    private func contains(_ path: Bytes, root: [UInt8]) -> Bool {
        if root.count == 1 && root[0] == 47 { return path.first == 47 }
        return path.count >= root.count && (path.count == root.count || path[root.count] == 47) &&
            path.starts(with: root)
    }

    func rank(path: Bytes, directory: Bool) -> Int? {
        if type != .all && (type == .folders) != directory { return nil }
        if let root, !contains(path, root: root) { return nil }
        for excluded in skipped where contains(path, root: excluded) { return nil }
        let names = query.names, paths = query.paths
        if names.isEmpty && paths.isEmpty { return 0 }
        for term in paths where term.firstMatch(path) == nil { return nil }
        var start = path.count
        while start > 0 && path[start - 1] != 47 { start -= 1 }
        if path.count == 1 { start = 0 }
        let name = Bytes(rebasing: path[start...])
        for term in names.dropFirst() where term.firstMatch(name) == nil { return nil }
        guard let term = names.first ?? paths.first else { return 0 }
        guard let offset = term.firstMatch(name) else { return names.isEmpty ? 2 : nil }
        if offset != 0 { return 2 }
        return term.wildcard || term.bytes.count == name.count ? 0 : 1
    }
}
