// Compile alongside EverythingMacCore with swiftc -O -whole-module-optimization.
// Prepare in a separate process so generating strings doesn't skew search memory.
import Darwin
import Foundation

@main
struct SearchBenchmark {
    static let folder = URL(fileURLWithPath: ".build/search-benchmark", isDirectory: true)
    static let snapshot = folder.appendingPathComponent("million.emidx")
    static let rows = 1_000_000

    static func fixture(_ i: Int) -> FileRecord {
        let group = i / 64
        let project = group % 500
        let category = ["Documents", "Photos", "Archive", "Source", "Exports"][group % 5]
        let parent = "/Workspace/Projects/Customer-\(project)/\(category)/Version-\(group)/"
        let stems = ["Invoice", "IMG", "Report", "budget", "会议记录", "notes", "module",
                     "Readme", "preview", "draft", "receipt", "config", "Cover", "item", "DSC", "log"]
        let types = ["pdf", "swift", "jpg", "txt", "xlsx", "png", "json"]
        let key = i &* 2654435761
        let stem = stems[(key >> 15) % stems.count]
        let name = i % 7001 == 0 ? "special-needle-\(i).pdf" :
            "\(stem)-\(String(key, radix: 16))-\(i).\(types[key % types.count])"
        return FileRecord(path: parent + name, isDirectory: i % 17 == 0, size: Int64(i*73),
                          modified: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
    }

    static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000 +
            Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
    }

    static func memory() {
        var info = mach_task_basic_info()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &size)
            }
        }
        precondition(status == KERN_SUCCESS)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print(String(format: "RSS %.1f MiB, peak %.1f MiB",
                     Double(info.resident_size) / 1048576, Double(usage.ru_maxrss) / 1048576))
    }

    static func main() async throws {
        let index = FileIndex(snapshotURL: snapshot)
        if CommandLine.arguments.contains("--prepare") {
            try await index.finishBulkIndex((0..<rows).map(fixture))
            print("Prepared \(rows) synthetic paths")
            return
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let loaded = try await index.load()
        let count = await index.count
        precondition(loaded && count == rows, "Run with --prepare first")
        print("Loaded \(count) rows in \((DispatchTime.now().uptimeNanoseconds - start)/1_000_000) ms")
        memory()
        let scope = "/Workspace/Projects/Customer-42"
        let queries: [(String, String, SearchFilters)] = [
            ("empty", "", .init()), ("missing", "never-found-27", .init()),
            ("short", "rep", .init()), ("common", "report", .init()),
            ("rare", "needle", .init()), ("extension", "*.pdf", .init()),
            ("word", "-w report", .init()), ("unicode", "会议记录", .init()),
            ("path", "path:Customer-42/", .init()),
            ("combined", "file:report path:Documents", .init()),
            ("scoped", "report", .init(root: scope)),
            ("skipped", "report", .init(skipped: [scope, scope + "1", scope + "2"]))
        ]
        let rounds = 7
        var output = ""
        for phase in ["base", "updates"] {
            if phase == "updates" {
                await index.apply((0..<2000).map { i in
                    let original = fixture(i * 499)
                    return .update(FileRecord(path: original.path, isDirectory: original.isDirectory, size: 1))
                })
            }
            var wall = [[Double]](repeating: [], count: queries.count)
            var times = wall
            for iteration in 0...rounds {
                for (j, (label, text, filter)) in queries.enumerated() {
                    let before = cpu()
                    let start = DispatchTime.now().uptimeNanoseconds
                    let results = await index.search(SearchQuery(text), filters: filter, limit: 100)
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    let spent = cpu() - before
                    if iteration > 0 {
                        wall[j].append(elapsed)
                        times[j].append(spent)
                    } else {
                        output += "\(phase)/\(label)\n"
                        for row in results { output += "\(row.path)\t\(row.size ?? -1)\n" }
                    }
                }
            }
            print("\(phase)  median ms (wall, process CPU)")
            for j in queries.indices {
                print(queries[j].0, String(format: "%.3f %.3f", wall[j].sorted()[rounds / 2],
                                            times[j].sorted()[rounds / 2]))
            }
            let totals = [wall, times].map { values in
                (0..<rounds).map { r in values.reduce(0.0) { $0 + $1[r] } }.sorted()[rounds / 2]
            }
            print(String(format: "suite %.3f %.3f", totals[0], totals[1]))
            memory()
        }
        try output.write(to: folder.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
    }
}
