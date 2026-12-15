import CoreServices
import Foundation
import XCTest
@testable import EverythingMacCore

final class FileSystemTests: IndexCase {
    private func sample(_ relative: String) throws -> URL {
        let url = scratch.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: url)
        return url
    }

    func testScanPackagesAndAncestors() async throws {
        let keep = try sample("hello/.hidden")
        let omitted = try sample("hello/Utilities.APP/internal.txt")
        let ignored = try sample("go/pkg/cache/hidden.txt")
        _ = try sample("folder/.git/objects/blob")
        _ = try sample("folder/node_modules/test")
        let allowed = try sample("folder/node_modules-old/test")
        let symlink = scratch.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: keep)
        for i in 0..<40 { _ = try sample("parallel\(i)/nested/item") }
        let scanner = FileScanner(batchSize: 2)
        let records = try await scanner.scan(roots: [scratch.path, keep.deletingLastPathComponent().path])
        let found = Set(records.map(\.path))
        XCTAssertEqual(found.count, records.count)
        XCTAssertEqual(records.first { $0.path == keep.path }?.size, 3)
        XCTAssertNotNil(records.first { $0.path == keep.path }?.modified)
        XCTAssertTrue(found.contains(omitted.deletingLastPathComponent().path))
        XCTAssertTrue(found.contains(allowed.path))
        XCTAssertFalse(found.contains(omitted.path))
        XCTAssertFalse(found.contains(ignored.path))
        XCTAssertFalse(found.contains(symlink.path))
        XCTAssertFalse(found.contains { $0.contains(".git") })
        XCTAssertEqual(found.filter { $0.hasSuffix("/nested/item") }.count, 40)
        await index.apply(try await scanner.changes(for: [FileEvent(omitted.path), FileEvent(ignored.path)]))
        await check("", [])
        let rules = DirectoryExclusions()
        for path in ["/System/a", "/usr/bin", "/private/var/db", "/p/go/pkg/cache", "/a/.Trash/b",
                     "/a/Pods/b", "/a/test.xcodeproj/a"] { XCTAssertTrue(rules.excludes(path), path) }
        for path in ["/Systematic", "/User", "/private/variant", "/p/golang/pkg/a", "/pod.app"] {
            XCTAssertFalse(rules.excludes(path), path)
        }
    }

    func testPersistExclusionsThenRestoreSubtree() async throws {
        let inside = try sample("Work/App/note")
        let outside = try sample("Work/Apple/note")
        let child = try sample("Work/App/docs/item.txt")
        let root = inside.deletingLastPathComponent().path
        let nested = child.deletingLastPathComponent().path
        let settings = scratch.appendingPathComponent("rules.json")
        let rules = DirectoryExclusions([nested, root + "/", "", root, root + "/./"])
        try rules.save(to: settings)
        XCTAssertEqual(try DirectoryExclusions.load(from: settings).directories, [root, nested])
        let work = scratch.appendingPathComponent("Work").path
        try await index.finishBulkIndex(try await FileScanner().scan(roots: [work]))
        await index.apply([.update(FileRecord(path: root + "/overlay"))])
        await index.setExclusions(rules)
        try await index.flush()
        await check("note", [outside.path])
        await check("overlay", [])
        index = FileIndex(snapshotURL: snapshot)
        try await index.load()
        await check("app", [outside.deletingLastPathComponent().path])
        let reduced = DirectoryExclusions([nested])
        await index.setExclusions(reduced)
        let scanner = FileScanner(exclusions: reduced)
        await index.apply(try await scanner.changes(for: [FileEvent(root, recursive: true)]))
        await check("note", [inside.path, outside.path])
        await check("item.txt", [])
        try FileManager.default.removeItem(at: inside)
        await index.apply(try await scanner.changes(for: [FileEvent(inside.path)]))
        await check("note", [outside.path])
    }

    func testEventFlagsAndMerge() {
        let events = [FileEvent("/A/x"), FileEvent("/AB/y"), FileEvent("/A", recursive: true),
                      FileEvent("/A"), FileEvent("/x/y"), FileEvent("/x"), FileEvent("/AB/y")]
        XCTAssertEqual(FileEvent.merged(events), [FileEvent("/A", recursive: true), FileEvent("/AB/y"),
                                                 FileEvent("/x"), FileEvent("/x/y")])
        XCTAssertEqual(FileEvent.merged(events + [FileEvent("/", recursive: true)]), [FileEvent("/", recursive: true)])
        let flags = [
            kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed,
            kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemInodeMetaMod,
            kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified,
            kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagHistoryDone, 0
        ].map(UInt32.init)
        guard case let .changes(parsed) = EventHandler.parse(paths: ["/a", "/b", "/c", "/d", "/e", "/f"],
                                                             flags: flags) else { return XCTFail() }
        XCTAssertEqual(parsed, [FileEvent("/a", recursive: true), FileEvent("/b"), FileEvent("/c"),
                                FileEvent("/d", recursive: true), FileEvent("/f", recursive: true)])
        for flag in [kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped] {
            guard case .rebuild = EventHandler.parse(paths: ["/"], flags: [UInt32(flag)]) else { return XCTFail() }
        }
    }

    func testRecursiveParentCoversCreationAndReplacement() async throws {
        let child = try sample("incoming/nested/probe.txt")
        let root = scratch.appendingPathComponent("incoming").path
        let scanner = FileScanner()
        let batch = [FileEvent(child.path), FileEvent(root, recursive: true), FileEvent(root)]
        let merged = try await scanner.changes(for: batch)
        XCTAssertEqual(merged.count, 1)
        await index.apply(merged)
        await check("probe", [child.path])
        try FileManager.default.removeItem(atPath: root)
        _ = try sample("incoming")
        await index.apply(try await scanner.changes(for: batch))
        await check("", [root])
        await check("file:incoming", [root])
    }

    func testLiveEventInTemporaryFolder() throws {
        let watcher = FileEventWatcher()
        let created = expectation(description: "FileEvents reports new sample")
        created.assertForOverFulfill = false
        let root = scratch.path
        try watcher.start(roots: [root]) { batch in
            if case .changes(let events) = batch,
               events.contains(where: { $0.path.hasSuffix("/probe.txt") }) { created.fulfill() }
        }
        defer { watcher.stop() }
        // Keep the directory creation event separate from the file creation event.
        Thread.sleep(forTimeInterval: 0.5)
        _ = try sample("probe.txt")
        wait(for: [created], timeout: 10)
    }

    func testCancelledScan() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FileScanner().scan(roots: [self.scratch.path])
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
    }

    func testTrashOnlyTemporaryParentOnce() async throws {
        let file = try sample("EverythingMac-trash-test-\(UUID().uuidString)/sample")
        let folder = file.deletingLastPathComponent().path
        let missing = scratch.appendingPathComponent("missing").path
        let outcome = await FileOperations.trash([file.path, folder, missing])
        XCTAssertEqual(outcome.moved, [folder], outcome.errors.joined(separator: "\n"))
        XCTAssertEqual(outcome.errors.count, 1)
        XCTAssertTrue(outcome.errors.first?.contains(missing) == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
