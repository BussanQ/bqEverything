import Foundation
import XCTest
@testable import EverythingMacCore

final class AcceleratedSearchTests: IndexCase {
    func testEightByteSearchAndScalarTail() {
        func offset(_ term: String, in text: String, sensitive: Bool = false, whole: Bool = false) -> Int? {
            let needle = Term(term, sensitive: sensitive, whole: whole)
            return Array(text.utf8).withUnsafeBufferPointer(needle.firstMatch)
        }

        for prefix in 0...32 {
            let pad = String(repeating: ".", count: prefix)
            for suffix in 0...9 {
                let end = String(repeating: "-", count: suffix)
                let text = pad + "RePoRt" + end
                XCTAssertEqual(offset("report", in: text), prefix)
                XCTAssertNil(offset("report", in: text, sensitive: true))
                XCTAssertEqual(offset("RePoRt", in: text, sensitive: true), prefix)
                XCTAssertEqual(offset("文件", in: pad + "文件" + end), prefix)
                XCTAssertNil(offset("report", in: pad + "rexxrt" + end))
            }
        }
        // The bit-5 prefilter aliases punctuation, and invalid boundaries must
        // not hide a later valid occurrence within the same eight positions.
        XCTAssertEqual(offset("[x]", in: "{x}...[x]..."), 6)
        XCTAssertEqual(offset("abc", in: "xabc.abc..", whole: true), 5)
        XCTAssertEqual(offset("abc", in: "字abc...abc!", whole: true), 9)
        XCTAssertNil(offset("abc", in: ".........abc_abc", whole: true))
        XCTAssertEqual(offset("aaa", in: "aaaaaaaaaaaaaa"), 0)
    }

    // Deliberately scan every original path, without row masks, prefix sharing,
    // early ranking exits, cached winners or any limit on intermediate matches.
    private func reference(_ records: [FileRecord], _ query: SearchQuery, filters: SearchFilters,
                           limit: Int) -> [FileRecord] {
        let plan = SearchPlan(query: query, filters: filters, permanent: [])
        var found = [(FileRecord, Int)]()
        for file in records {
            var path = file.path
            if let rank = path.withUTF8({ plan.rank(path: $0, directory: file.isDirectory) }) {
                found.append((file, rank))
            }
        }
        found.sort { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            if lhs.0.isDirectory != rhs.0.isDirectory { return lhs.0.isDirectory }
            let a = lhs.0.path.utf8, b = rhs.0.path.utf8
            if a.count != b.count { return a.count < b.count }
            return a.lexicographicallyPrecedes(b)
        }
        return found.prefix(limit).map(\.0)
    }

    func testPackedSearchMatchesFullPaths() async throws {
        var rows = ["/", "/A", "/A.b", "/AB", "/A/资料", "/A/a", "/A/a-1"].map {
            FileRecord(path: $0, isDirectory: true)
        }
        let stems = ["REPORT", "report", "rapport", "report_2", "中文report", "🔎report",
                     "Report-card", "aaabbbb", "éclair", "中文资料", "账单", "report\u{301}"]
        let parents = ["/A/a", "/A/a-1", "/A/资料", "/A.b", "/AB", "/a/report"]
        var seed: UInt64 = 593
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % bound
        }
        for i in 0..<2503 {
            let parent = parents[next(parents.count)] + "/Group-\(next(100))"
            let name = stems[next(stems.count)] + "-\(i)" + (i % 2 == 0 ? ".pdf" : ".md")
            rows.append(FileRecord(path: parent + "/" + name, isDirectory: i % 7 == 0, size: Int64(i)))
        }
        try await index.finishBulkIndex(rows)
        let terms = ["", "folder:", "files:", "rep", "report", "aab", "中文资料", "🔎rep",
                     "REPORT -i", "-w report", "*re**p*rt*", "Rep*card-* -i", "*.pdf",
                     "file:*rd-* path:*/A/*", "path:report", "path:Group-", "path:/",
                     "path:*/a/* -i", "path:*/a/*report*", "path:*/Group-7/* -w", "path:资料/",
                     "path:group-2/r", "path:*/Group-*/REPORT-* -i", "path:Group-1/ -w",
                     "path:*/A/* path:资料", "file:rep path:group-17", "report .pdf", "*", "a*b*"]
        let filters = [SearchFilters(), SearchFilters(root: "/A", skipped: ["/A/a-1"]),
                       SearchFilters(root: "/", skipped: ["/A/a", "/AB", "/a/report/Group-5"])]
        for (i, text) in terms.enumerated() {
            let query = SearchQuery(text)
            for filter in filters {
                let limit = [1, 7, 64, 100, 5000][(i + next(5)) % 5]
                let actual = await index.search(query, filters: filter, limit: limit)
                let expected = reference(rows, query, filters: filter, limit: limit)
                XCTAssertEqual(actual, expected, text)
            }
        }
        index = FileIndex(snapshotURL: snapshot)
        try await index.load()
        let restored = await index.search(SearchQuery(""), limit: rows.count)
        XCTAssertEqual(restored, reference(rows, SearchQuery(""), filters: .init(), limit: rows.count))
    }

    func testCachedBaseAndOverlayStayConsistent() async throws {
        try await populate(["/A/doc", "/B/doc", "/C/document", "/D/doc-file"])
        let query = SearchQuery("doc")
        func top() async -> [String] { await index.search(query, limit: 2).map(\.path) }
        let original = await top()
        XCTAssertEqual(original, ["/A/doc", "/B/doc"])
        await index.apply([.update(FileRecord(path: "/doc", isDirectory: true))])
        let extra = await top()
        XCTAssertEqual(extra, ["/doc", "/A/doc"])
        await index.apply([.replace(path: "/doc", records: []), .replace(path: "/A", records: [])])
        let promoted = await top()
        XCTAssertEqual(promoted, ["/B/doc", "/C/document"])
        await index.apply([.update(FileRecord(path: "/B/doc", size: 41))])
        let updated = await index.search(query, limit: 2)
        XCTAssertEqual(updated.first?.size, 41)
        await index.setExclusions(DirectoryExclusions(["/B"]))
        let excluded = await top()
        XCTAssertEqual(excluded, ["/C/document", "/D/doc-file"])
        try await index.flush()
        try await index.finishBulkIndex([FileRecord(path: "/new/doc")])
        let replaced = await top()
        XCTAssertEqual(replaced, ["/new/doc"])
    }

    func testBlockBoundariesAndSubtreeGaps() async throws {
        let records = (0..<257).map { i in
            FileRecord(path: String(format: "/group/%03d/report", i), isDirectory: i % 3 == 0)
        }
        try await index.finishBulkIndex(records)
        let removed = [0, 1, 62, 63, 64, 127, 128, 129, 190, 191, 192, 255, 256]
        await index.apply(removed.map { .replace(path: records[$0].path, records: []) })
        let remaining = records.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
        for type in FileType.allCases {
            let filters = SearchFilters(type: type)
            let matches = await index.search(SearchQuery("report"), filters: filters)
            XCTAssertEqual(matches, reference(remaining, SearchQuery("report"), filters: filters, limit: 1000))
        }
        try await index.flush()
        try await index.load()
        await check("report", remaining.map(\.path))
    }
}
