import Foundation

/// Founder report 2026-12-16 ("memterm is lagging"): the Claude badge
/// refresh (a 10 s timer plus every ~/.claude change) re-read up to 256 KiB
/// of EVERY transcript in each bound project and parsed it line by line on
/// the main thread (~150 ms per refresh with ~27 sessions). A transcript's
/// tail scan depends only on the file's bytes, so it is kept until the file
/// changes: its size, its modification date, or its identity (a file
/// replaced at the same path). Idle and finished sessions cost a stat.
public final class ClaudeTailCache: @unchecked Sendable {
    public static let shared = ClaudeTailCache()

    public typealias Tail = (lastPrompt: String?, cwd: String?, version: String?)

    private struct Stamp: Equatable {
        let identity: UInt64?
        let size: Int?
        let modified: Date?
    }

    private struct Entry {
        let stamp: Stamp
        let tail: Tail
    }

    private let lock = NSLock()
    /// Per project directory: transcript path → its last scan.
    private var entries: [String: [String: Entry]] = [:]
    private var readCount = 0

    public init() {}

    /// `scan` returns nil when the file could not be read: nothing is cached
    /// then, and the caller gets an empty tail. Only a stamp with all three
    /// parts (identity, size, date) is trusted.
    func tail(of file: URL, in dir: URL, scan: (URL) -> Tail?) -> Tail {
        let values = try? file.resourceValues(forKeys: [.fileIdentifierKey, .fileSizeKey,
                                                        .contentModificationDateKey])
        let stamp = Stamp(identity: values?.fileIdentifier, size: values?.fileSize,
                          modified: values?.contentModificationDate)
        lock.lock()
        if let entry = entries[dir.path]?[file.path], entry.stamp == stamp {
            lock.unlock()
            return entry.tail
        }
        readCount += 1
        lock.unlock()
        guard let tail = scan(file) else {
            lock.lock()
            entries[dir.path]?[file.path] = nil
            lock.unlock()
            return (nil, nil, nil)
        }
        if stamp.identity != nil, stamp.size != nil, stamp.modified != nil {
            lock.lock()
            entries[dir.path, default: [:]][file.path] = Entry(stamp: stamp, tail: tail)
            lock.unlock()
        }
        return tail
    }

    /// Forgets transcripts no longer in `dir`.
    func retain(in dir: URL, only files: [URL]) {
        let present = Set(files.map(\.path))
        lock.lock()
        entries[dir.path] = entries[dir.path]?.filter { present.contains($0.key) }
        lock.unlock()
    }

    // Test seams.
    public var reads: Int { lock.lock(); defer { lock.unlock() }; return readCount }
    public var count: Int { lock.lock(); defer { lock.unlock() }; return entries.values.reduce(0) { $0 + $1.count } }
}
