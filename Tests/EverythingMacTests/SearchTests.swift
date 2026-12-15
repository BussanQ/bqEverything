import Foundation
import XCTest
@testable import EverythingMacCore

class IndexCase: XCTestCase {
    var scratch: URL!
    var index: FileIndex!
    var snapshot: URL { scratch.appendingPathComponent("test.emidx") }

    override func setUpWithError() throws {
        // Use a real temporary directory outside the built-in /private/var exclusion.
        scratch = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("EverythingMacTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        index = FileIndex(snapshotURL: snapshot)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: scratch)
    }

    func paths(_ text: String, _ filters: SearchFilters = SearchFilters(), limit: Int = 1000) async -> [String] {
        await index.search(SearchQuery(text), filters: filters, limit: limit).map(\.path)
    }

    func check(_ text: String, _ expected: [String], filters: SearchFilters = SearchFilters(),
               file: StaticString = #filePath, line: UInt = #line) async {
        let found = await paths(text, filters)
        XCTAssertEqual(found.sorted(), expected.sorted(), text, file: file, line: line)
    }

    func populate(_ names: [String], folders: [String] = []) async throws {
        let records = names.map { FileRecord(path: $0) } + folders.map { FileRecord(path: $0, isDirectory: true) }
        try await index.finishBulkIndex(records)
    }
}

final class SearchTests: IndexCase {
    func testFieldsAndTypes() async throws {
        try await populate(["/Budget/Plan.pdf", "/ClientA/Invoice.txt", "/ClientB/Invoice.txt",
                            "/账本/预算.pdf", "/Flags/-w"], folders: ["/ClientA/Invoice"])
        await check("budget", [])
        await check("path:budget", ["/Budget/Plan.pdf"])
        await check("file:invoice path:ClientA", ["/ClientA/Invoice.txt"])
        await check("folder:invoice FILES: path:clientB", ["/ClientB/Invoice.txt"])
        await check("files:invoice FOLDERS:", ["/ClientA/Invoice"])
        await check("file:-w", ["/Flags/-w"])
        await check("预算", ["/账本/预算.pdf"])
        await check("folder:", [], filters: SearchFilters(type: .files))
        await check("-i -w", ["/ClientA/Invoice"], filters: SearchFilters(type: .folders))
        await check("plan", ["/Budget/Plan.pdf"])
    }

    func testAnchoredGlobAndCase() async throws {
        try await populate(["/receipt-.pdf", "/RECEIPT-final.PDF", "/old-receipt-a.pdf",
                            "/receipt-a.pdf.bak", "/Docs/Report_2025.pdf", "/Docs/report_2025.pdf",
                            "/DocsBackup/Report_2025.pdf"])
        await check("receipt-*.pdf", ["/receipt-.pdf", "/RECEIPT-final.PDF"])
        await check("-w receipt-**.p*f", ["/receipt-.pdf", "/RECEIPT-final.PDF"])
        await check("-i -w file:Report*.pdf path:*/Docs/*", ["/Docs/Report_2025.pdf"])
        await check("file:Report*.pdf path:*/Docs/* -I -W", ["/Docs/Report_2025.pdf"])
    }

    func testWordBoundaries() async throws {
        let included = ["/Docs/Report.pdf", "/Docs/report.pdf", "/docs/Report.pdf", "/myreport-report.pdf"]
        try await populate(included + ["/Docs/MyReport.txt", "/myreport.pdf", "/report_2025.pdf",
                                       "/report2.pdf", "/中文report.pdf", "/report\u{301}.pdf", "/αreport"])
        await check("-w report", included)
        await check("Report path:Docs -i -w", ["/Docs/Report.pdf"])
        await check("path:report -w -i", ["/Docs/report.pdf", "/myreport-report.pdf"])
    }

    func testUIThresholdAndSessionFilters() async throws {
        for text in ["ab cd", "a**", "-w g*", "path:ab cd", "a*b*", "中文", "🇨🇳a"] {
            XCTAssertFalse(SearchQuery(text).meetsMinimumLength, text)
        }
        for text in ["ab report", "-w go", "folder:", "", "-I -w", "-w path:x", "a*b*c", "中文名"] {
            XCTAssertTrue(SearchQuery(text).meetsMinimumLength, text)
        }
        var filters = SearchFilters(type: .files, skipped: ["/a", "/b"])
        XCTAssertEqual(filters.count, 3)
        XCTAssertTrue(SearchQuery("folder:docs").conflicts(with: filters.type))
        try await populate(["/a/ab", "/b/ab", "/ab/ab"], folders: ["/Docs"])
        await check("ab", ["/ab/ab"], filters: filters)
        filters = SearchFilters()
        await check("folder:docs", ["/Docs"], filters: filters)
    }
}
