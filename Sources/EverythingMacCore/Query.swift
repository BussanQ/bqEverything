import Foundation

public struct SearchQuery: Sendable, Equatable {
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

@inline(__always)
func asciiLower(_ b: UInt8) -> UInt8 {
    b >= 65 && b <= 90 ? (b | 32) : b
}

// Disk and query bytes must use the same coarse filter even in case-sensitive
// mode. The exact matcher below is authoritative for case and word boundaries.
@inline(__always)
func gramBucket(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Int {
    let triple = UInt32(a) << 16 | UInt32(b) << 8 | UInt32(c)
    return Int((triple &* 0x9e3779b1) >> 26)
}

struct Term: Sendable, Equatable {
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
        sensitive ? b : asciiLower(b)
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

    @inline(__always)
    private func matchesLiteral(_ value: Bytes, at start: Int) -> Bool {
        for j in bytes.indices where fold(value[start + j]) != bytes[j] { return false }
        return !whole || (!isWord(value, at: start - 1) && !isWord(value, at: start + bytes.count))
    }

    // Returns the first valid substring offset. Glob matches are anchored at both ends.
    func firstMatch(_ value: Bytes) -> Int? {
        if wildcard { return glob(value) ? 0 : nil }
        let n = bytes.count
        guard n <= value.count else { return nil }
        if n == 0 { return 0 }
        let first = bytes[0]
        let lastStart = value.count - n
        var cursor = 0
        if n >= 3 && lastStart >= 7 {
            // Compare the two ends of eight possible matches in parallel.
            // Ignoring bit 5 also admits some punctuation and UTF-8 collisions,
            // so every surviving position still gets the exact byte/word check.
            let ones: UInt64 = 0x0101010101010101
            let mask: UInt64 = sensitive ? .max : 0xdfdfdfdfdfdfdfdf
            let head = UInt64(first) &* ones, tail = UInt64(bytes[n - 1]) &* ones
            let raw = UnsafeRawBufferPointer(value)
            while cursor <= lastStart - 7 {
                let a = raw.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                let b = raw.loadUnaligned(fromByteOffset: cursor + n - 1, as: UInt64.self)
                let diff = UInt64(littleEndian: (a ^ head) | (b ^ tail)) & mask
                var hits = (diff &- ones) & ~diff & 0x8080808080808080
                while hits != 0 {
                    let start = cursor + (hits.trailingZeroBitCount >> 3)
                    hits &= hits - 1
                    if matchesLiteral(value, at: start) { return start }
                }
                cursor += 8
            }
        }
        for i in cursor..<(lastStart + 1) where fold(value[i]) == first {
            if matchesLiteral(value, at: i) { return i }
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

struct SearchPlan: Sendable, Equatable {
    let query: SearchQuery
    let type: FileType
    let root: [UInt8]?
    let skipped: [[UInt8]]
    let buckets: [Int]
    let firstPathHasSlash: Bool
    private let globEndsAtDirectory: Bool

    init(query: SearchQuery, filters: SearchFilters, permanent: [String]) {
        self.query = query
        type = query.type == .all ? filters.type : query.type
        root = filters.root.flatMap { $0.isEmpty ? nil : Array(Paths.normalize($0).utf8) }
        skipped = Paths.normalized(filters.skipped + permanent).map { Array($0.utf8) }
        firstPathHasSlash = query.paths.first?.bytes.contains(47) == true
        globEndsAtDirectory = query.paths.first?.bytes.last(where: { $0 != 42 }) == 47

        var required: UInt64 = 0
        for term in query.names where term.bytes.count >= 3 {
            let bytes = term.bytes
            for i in 2..<bytes.count {
                let a = bytes[i - 2], b = bytes[i - 1], c = bytes[i]
                // A '*' can match any byte sequence, including zero bytes.
                if a == 42 || b == 42 || c == 42 { continue }
                required |= 1 << gramBucket(asciiLower(a), asciiLower(b), asciiLower(c))
            }
        }
        var slots = [Int]()
        while required != 0 {
            slots.append(required.trailingZeroBitCount)
            required &= required - 1
        }
        buckets = slots
    }

    private func contains(_ path: Bytes, root: [UInt8]) -> Bool {
        if root.count == 1 && root[0] == 47 { return path.first == 47 }
        return path.count >= root.count && (path.count == root.count || path[root.count] == 47) &&
            path.starts(with: root)
    }

    @inline(__always)
    private func score(_ term: Term, name: Bytes, fallback: Bool) -> Int? {
        guard let offset = term.firstMatch(name) else { return fallback ? 2 : nil }
        if offset != 0 { return 2 }
        return term.wildcard || term.bytes.count == name.count ? 0 : 1
    }

    @inline(__always)
    func nameRank(_ name: Bytes, requirePathMatch: Bool = false) -> Int? {
        if query.names.isEmpty {
            if query.paths.isEmpty { return 0 }
            // A term containing a slash cannot match a basename other than "/".
            if firstPathHasSlash && name.count != 1 { return 2 }
            return score(query.paths[0], name: name, fallback: !requirePathMatch)
        }
        guard let rank = score(query.names[0], name: name, fallback: false) else { return nil }
        for i in 1..<query.names.count where query.names[i].firstMatch(name) == nil { return nil }
        if requirePathMatch && query.paths[0].firstMatch(name) == nil { return nil }
        return rank
    }

    // A path term may already be satisfied by the shared directory. For
    // ambiguous matches spanning the last slash, verify the original bytes.
    enum PathCheck { case pass, reject, name, full }

    func checkParent(_ prefix: Bytes) -> PathCheck {
        if query.paths.count != 1 { return .full }
        let term = query.paths[0]
        if term.wildcard {
            if term.bytes.last == 42 {
                if term.firstMatch(prefix) != nil { return .pass }
                if globEndsAtDirectory && !prefix.isEmpty { return .reject }
            }
            return .full
        }
        if !firstPathHasSlash {
            return term.firstMatch(prefix) == nil ? .name : .pass
        }
        if term.whole || prefix.isEmpty { return .full }
        if term.firstMatch(prefix) != nil { return .pass }
        return term.bytes.last == 47 ? .reject : .full
    }

    func matchesPath(_ path: Bytes) -> Bool {
        for term in query.paths where term.firstMatch(path) == nil { return false }
        return true
    }

    // Overlay records already contain complete paths and are not in sorted row ranges.
    func rank(path: Bytes, directory: Bool) -> Int? {
        if type != .all && (type == .folders) != directory { return nil }
        if let root, !contains(path, root: root) { return nil }
        for excluded in skipped where contains(path, root: excluded) { return nil }
        if query.names.isEmpty && query.paths.isEmpty { return 0 }
        var start = path.count
        while start > 0 && path[start - 1] != 47 { start -= 1 }
        if path.count == 1 { start = 0 }
        guard let rank = nameRank(Bytes(rebasing: path[start...])), matchesPath(path) else { return nil }
        return rank
    }
}
