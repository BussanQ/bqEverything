import Foundation
import CoreServices

public struct FileEvent: Equatable, Sendable {
    public let path: String
    public let recursive: Bool

    public init(_ path: String, recursive: Bool = false) {
        self.path = Paths.normalize(path)
        self.recursive = recursive
    }

    public static func merged(_ events: [FileEvent]) -> [FileEvent] {
        var flags = [String: Bool]()
        for event in events where !event.path.isEmpty {
            flags[event.path] = event.recursive || flags[event.path] == true
        }
        var result = [FileEvent]()
        for path in flags.keys.sorted() {
            var parent = path[...]
            var covered = false
            while parent.count > 1, let slash = parent.lastIndex(of: "/") {
                parent = slash == parent.startIndex ? "/" : parent[..<slash]
                if flags[String(parent)] == true { covered = true; break }
            }
            if !covered { result.append(FileEvent(path, recursive: flags[path]!)) }
        }
        return result
    }
}

public enum FileNotifications: Sendable {
    case changes([FileEvent])
    case rebuild
}

final class EventHandler {
    let deliver: @Sendable (FileNotifications) -> Void
    init(_ deliver: @escaping @Sendable (FileNotifications) -> Void) {
        self.deliver = deliver
    }

    static func parse(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>) -> FileNotifications {
        var events = [FileEvent]()
        for (index, path) in paths.enumerated() {
            let flag = Int(flags[index])
            if flag & (kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped) != 0 {
                return .rebuild
            }
            let mustScan = flag & kFSEventStreamEventFlagMustScanSubDirs != 0
            let bookkeeping = kFSEventStreamEventFlagHistoryDone | kFSEventStreamEventFlagEventIdsWrapped |
                kFSEventStreamEventFlagOwnEvent
            if flag != 0 && flag & ~bookkeeping == 0 { continue }
            let types = kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsDir |
                kFSEventStreamEventFlagItemIsSymlink
            let directory = flag & kFSEventStreamEventFlagItemIsDir != 0
            let arrived = flag & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed) != 0
            events.append(FileEvent(path, recursive: mustScan || flag & types == 0 || (directory && arrived)))
        }
        return .changes(FileEvent.merged(events))
    }
}

public final class FileEventWatcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "local.everythingmac.events", qos: .utility)

    public init() {}
    deinit { stop() }

    public func start(roots: [String], handler: @escaping @Sendable (FileNotifications) -> Void) throws {
        stop()
        let box = EventHandler(handler)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { pointer in
                _ = Unmanaged<EventHandler>.fromOpaque(pointer!).retain()
                return pointer
            },
            release: { pointer in Unmanaged<EventHandler>.fromOpaque(pointer!).release() },
            copyDescription: nil
        )
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        let stream = withExtendedLifetime(box) {
            FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, _ in
                guard let info else { return }
                let handler = Unmanaged<EventHandler>.fromOpaque(info).takeUnretainedValue()
                let array = unsafeBitCast(rawPaths, to: NSArray.self)
                guard let paths = array as? [String], paths.count == count else { return }
                let batch = EventHandler.parse(paths: paths, flags: flags)
                if case .changes(let events) = batch, events.isEmpty { return }
                handler.deliver(batch)
            }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            3, FSEventStreamCreateFlags(flags))
        }
        guard let stream else { throw WatchError.unavailable }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw WatchError.unavailable
        }
        self.stream = stream
    }

    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private enum WatchError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Unable to start file monitoring." }
    }
}
