import Foundation
import Darwin

public struct TrashOutcome: Sendable {
    public var moved = [String]()
    public var errors = [String]()
}

public enum FileOperations {
    public static func trash(_ paths: [String]) async -> TrashOutcome {
        var result = TrashOutcome()
        for path in Paths.outermost(paths) {
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                result.moved.append(path)
            } catch {
                result.errors.append("\(path)\n\(error.localizedDescription)")
            }
        }
        return result
    }

    public static func startup() async -> (roots: [String], ignored: [String], needsAccess: Bool) {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mail").path
        let dir = opendir(path)
        if let dir { closedir(dir) }
        let volumes = FileScanner.mountedVolumes()
        return (volumes.roots, volumes.ignored, dir == nil)
    }

    public static func readExclusions() async throws -> DirectoryExclusions {
        try DirectoryExclusions.load()
    }

    public static func saveExclusions(_ rules: DirectoryExclusions) async throws {
        try rules.save()
    }
}
