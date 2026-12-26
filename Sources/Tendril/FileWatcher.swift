import CoreServices
import Foundation

/// フォルダの変更を監視し、まとめて 1 回通知する（FSEvents）
@MainActor
final class FileWatcher {
    private final class Box {
        let onChange: @MainActor () -> Void
        init(_ onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }
    }
    nonisolated(unsafe) private var stream: FSEventStreamRef?

    init(paths: [String], onChange: @escaping @MainActor () -> Void) {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(Box(onChange)).toOpaque(), retain: nil,
            release: { info in if let info { Unmanaged<Box>.fromOpaque(info).release() } }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { box.onChange() }  // 下でメインキューを指定している
        }
        stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
