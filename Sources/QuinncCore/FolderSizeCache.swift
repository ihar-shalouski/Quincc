import Foundation

/// Keeps completed folder sizes by path for one app session.
public final class FolderSizeCache: @unchecked Sendable {
    public static let entriesPerUnit = 1024
    public static let minimumCapacity = 16 * entriesPerUnit
    public static let defaultCapacity = 256 * entriesPerUnit
    public static let maximumCapacity = 1024 * entriesPerUnit
    public static let overflowBatchSize = 805

    private struct Entry {
        let size: Int64
        let depth: Int
        var older: String?
        var newer: String?
    }

    private struct Bucket {
        var oldest: String
        var newest: String
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    // Each depth has a FIFO queue linked by path. Only emptying a bucket can change the eviction depth.
    private var buckets: [Int: Bucket] = [:]
    private var deepest = 0
    private var generation: UInt64 = 0
    private var limit: Int

    public init(capacity: Int = FolderSizeCache.defaultCapacity) {
        limit = Self.clampedCapacity(capacity)
    }

    public static func clampedCapacity(_ capacity: Int) -> Int {
        min(maximumCapacity, max(minimumCapacity, capacity))
    }

    public var capacity: Int { lock.withLock { limit } }
    public var count: Int { lock.withLock { entries.count } }
    public var revision: UInt64 { lock.withLock { generation } }

    /// Returns true when reducing the limit evicted entries.
    @discardableResult
    public func setCapacity(_ capacity: Int) -> Bool {
        lock.withLock {
            limit = Self.clampedCapacity(capacity)
            guard entries.count > limit else { return false }
            evict(entries.count - limit)
            generation &+= 1
            return true
        }
    }

    public func size(at url: URL) -> Int64? {
        let path = url.standardizedFileURL.path
        return lock.withLock { entries[path]?.size }
    }

    public func snapshot(for folders: [URL]) -> [URL: Int64] {
        let paths = folders.map { ($0, $0.standardizedFileURL.path) }
        return lock.withLock {
            var result: [URL: Int64] = [:]
            for (url, path) in paths {
                if let entry = entries[path] { result[url] = entry.size }
            }
            return result
        }
    }

    public func record(_ size: Int64, at url: URL, depth: Int) {
        let path = url.standardizedFileURL.path
        lock.withLock {
            remove(path)
            let newest = buckets[depth]?.newest
            entries[path] = Entry(size: size, depth: depth, older: newest)
            if let newest {
                entries[newest]?.newer = path
                buckets[depth]?.newest = path
            } else {
                buckets[depth] = Bucket(oldest: path, newest: path)
                deepest = max(deepest, depth)
            }
            if entries.count > limit { evict(Self.overflowBatchSize) }
            generation &+= 1
        }
    }

    private func evict(_ count: Int) {
        for _ in 0..<count {
            guard let oldest = buckets[deepest]?.oldest else { break }
            remove(oldest)
        }
    }

    private func remove(_ path: String) {
        guard let entry = entries.removeValue(forKey: path) else { return }
        if let older = entry.older { entries[older]?.newer = entry.newer }
        if let newer = entry.newer { entries[newer]?.older = entry.older }

        if entry.older == nil, entry.newer == nil {
            buckets.removeValue(forKey: entry.depth)
            if deepest == entry.depth { deepest = buckets.keys.max() ?? 0 }
        } else if let newer = entry.newer, entry.older == nil {
            buckets[entry.depth]?.oldest = newer
        } else if let older = entry.older, entry.newer == nil {
            buckets[entry.depth]?.newest = older
        }
    }
}
