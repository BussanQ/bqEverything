import Foundation
import XCTest
@testable import EverythingMacCore

final class IndexTests: IndexCase {
    func testBatchedDeletesPreserveLaterUpdatesAndSiblings() async throws {
        try await populate(["/A/from-base", "/AB/from-base", "/B/from-base"])
        let roots = (0..<200).map { "/directories/\($0)" }
        await index.apply((roots + ["/A", "/AB", "/B"]).map { .update(FileRecord(path: $0 + "/child")) })
        let deletes = (roots + ["/A", "/B"]).map { IndexChange.replace(path: $0, records: []) }
        await index.apply(deletes + [.update(FileRecord(path: "/A/recreated"))])
        await check("", ["/AB/from-base", "/AB/child", "/A/recreated"])
        let noChange = await index.apply([.replace(path: "/missing", records: [])])
        XCTAssertFalse(noChange)
        try await index.flush()
        try await index.load()
        await check("", ["/AB/from-base", "/AB/child", "/A/recreated"])
    }

    func testOverlayBoundariesAndFlush() async throws {
        try await populate(["/A/report", "/A/old", "/A.other", "/AB/report"], folders: ["/A"])
        await index.apply([
            .update(FileRecord(path: "/A/report", size: 2)),
            .update(FileRecord(path: "/A/report", size: 5)),
            .update(FileRecord(path: "/A/new")),
            .update(FileRecord(path: "/AB/new"))
        ])
        let result = await index.search(SearchQuery("report"), filters: SearchFilters(root: "/A/"))
        XCTAssertEqual(result.map(\.size), [5])
        let count = await index.count
        XCTAssertEqual(count, 7)
        await check("", ["/A", "/A/new", "/A/old", "/A/report"], filters: SearchFilters(root: "/A"))
        await check("", [], filters: SearchFilters(root: "/A", skipped: ["/"]))
        await check("", ["/A.other", "/AB/new", "/AB/report"], filters: SearchFilters(root: "/", skipped: ["/A"]))
        try await index.flush()
        index = FileIndex(snapshotURL: snapshot)
        let ok = try await index.load()
        XCTAssertTrue(ok)
        let restored = await index.search(SearchQuery("report"), filters: SearchFilters(root: "/A"))
        XCTAssertEqual(restored.first?.size, 5)
        await index.apply([.replace(path: "/A", records: [])])
        await check("", ["/A.other", "/AB/new", "/AB/report"])
        try await index.flush()
        index = FileIndex(snapshotURL: snapshot)
        try await index.load()
        await check("", ["/A.other", "/AB/new", "/AB/report"])
        await index.apply([.replace(path: "/", records: [])])
        await check("", [])
    }

    func testCheckpointAndExitFlush() async throws {
        try await populate(["/old"])
        let persisted = try Data(contentsOf: snapshot)
        let now = Date()
        await index.apply((0..<4_999).map { .update(FileRecord(path: "/item\($0)")) })
        try await index.checkpoint(now: now.addingTimeInterval(61))
        XCTAssertEqual(try Data(contentsOf: snapshot), persisted)
        await index.apply([.update(FileRecord(path: "/item4999"))])
        try await index.checkpoint(now: now)
        XCTAssertEqual(try Data(contentsOf: snapshot), persisted)
        try await index.checkpoint(now: now.addingTimeInterval(61))
        XCTAssertNotEqual(try Data(contentsOf: snapshot), persisted)
        await index.apply([.update(FileRecord(path: "/unsaved"))])
        try await index.flush()
        index = FileIndex(snapshotURL: snapshot)
        try await index.load()
        let count = await index.count
        XCTAssertEqual(count, 5002)
        await check("unsaved", ["/unsaved"])
    }

    func testCancelledWorkKeepsLastSnapshot() async throws {
        try await populate(["/before"])
        let earlier = try Data(contentsOf: snapshot)
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await self.paths("")
        }
        let matches = await worker.value
        XCTAssertTrue(matches.isEmpty)
        let build = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await self.index.finishBulkIndex([FileRecord(path: "/after")])
        }
        do { try await build.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: snapshot), earlier)
        await check("", ["/before"])
        let none = await paths("", limit: 0)
        XCTAssertTrue(none.isEmpty)
    }

    func testSnapshotFormatAndMalformedInput() throws {
        let data = try Snapshot.encode(PackedTable.sorted([
            FileRecord(path: "/a", size: 0, modified: Date(timeIntervalSince1970: 1.2346)),
            FileRecord(path: "/ab", isDirectory: true)
        ]))
        let payload: [UInt8] = [2, 0, 2, 47, 97, 2, 1, 98, 2, 1, 0, 212, 9, 0]
        XCTAssertEqual(data, raw(payload))
        let table = try Snapshot.decode(data)
        XCTAssertEqual(table.result(0).size, 0)
        XCTAssertEqual(table.modified[0], 1.235, accuracy: 0.00001)
        XCTAssertTrue(table.result(1).isDirectory)
        XCTAssertNil(table.result(1).modified)
        XCTAssertEqual(try Snapshot.decode(raw([0])).count, 0)
        for invalid in [Data(), Data(data.dropLast()), raw([1, 2, 1, 47, 0, 0, 0]),
                        raw([1, 0, 8, 47, 0, 0, 0]), raw([1, 0, 1, 255, 0, 0, 0]),
                        raw(Array(repeating: 255, count: 11)), raw(payload + [1]),
                        raw([1, 0, 1, 47, 0] + Array(repeating: 255, count: 9) + [2, 0])] {
            XCTAssertThrowsError(try Snapshot.decode(invalid))
        }
        for offset in [0, 5, 6, 7, 14] {
            var invalid = data
            invalid[offset] = 255
            XCTAssertThrowsError(try Snapshot.decode(invalid))
        }
        let rows = (0..<2000).map { FileRecord(path: "/文件目录/目录-\($0).txt") }
        let compressed = try Snapshot.encode(PackedTable.sorted(rows))
        XCTAssertEqual(compressed[6], 1)
        XCTAssertEqual(try Snapshot.decode(compressed).count, rows.count)
        XCTAssertThrowsError(try Snapshot.decode(compressed.dropLast()))
        var badSize = compressed
        badSize[7] ^= 1
        XCTAssertThrowsError(try Snapshot.decode(badSize))
    }

    private func raw(_ bytes: [UInt8]) -> Data {
        var header = Data("EMIDX".utf8) + [1, 0]
        var length = UInt64(bytes.count).littleEndian
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
        return header + Data(bytes)
    }
}

final class RankingTests: IndexCase {
    func testParallelMatchesReferenceTopK() async throws {
        struct Scored {
            let rank: Int
            let record: FileRecord
            let extra: Bool
        }
        var reference = [Scored]()
        for i in 0..<125_123 {
            let rank = (i / 31) % 3
            let name = ["report", "report-\(i)", "hello-report-\(i)"][rank]
            let record = FileRecord(path: "/\(i)/\(name)", isDirectory: i % 29 == 0, size: Int64(i))
            reference.append(Scored(rank: rank, record: record, extra: false))
        }
        try await index.finishBulkIndex(reference.reversed().map(\.record))
        let extra = [FileRecord(path: "/a/report", isDirectory: true),
                     FileRecord(path: "/0/report", isDirectory: true),
                     FileRecord(path: "/z/report", isDirectory: true)]
        await index.apply(extra.map(IndexChange.update))
        reference.removeFirst()
        reference += extra.map { Scored(rank: 0, record: $0, extra: true) }
        reference.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.record.isDirectory != b.record.isDirectory { return a.record.isDirectory }
            let lhs = a.record.path.utf8, rhs = b.record.path.utf8
            if lhs.count != rhs.count { return lhs.count < rhs.count }
            if a.extra != b.extra { return !a.extra }
            return lhs.lexicographicallyPrecedes(rhs)
        }
        for k in [1, 7, 100, 1000, 5000] {
            let found = await index.search(SearchQuery("REPORT"), limit: k)
            XCTAssertEqual(found, reference.prefix(k).map(\.record), "k = \(k)")
        }
        let top = await index.search(SearchQuery("report"), limit: 100)
        let sorted = top.sorted { ($0.size ?? -1) < ($1.size ?? -1) }
        XCTAssertEqual(Set(sorted.map(\.path)), Set(top.map(\.path)))
        XCTAssertTrue(top.allSatisfy { $0.name == "report" })
    }

    func testRankingClassesAndPathFallback() async throws {
        try await populate(["/x/report", "/report.pdf", "/myreport", "/report/abc"],
                           folders: ["/longer/report", "/reporter", "/noreport"])
        let ordered = await paths("report")
        XCTAssertEqual(ordered, ["/longer/report", "/x/report", "/reporter", "/report.pdf",
                                 "/noreport", "/myreport"])
        let pathOnly = await paths("path:report")
        XCTAssertEqual(pathOnly, ordered + ["/report/abc"])
    }
}
