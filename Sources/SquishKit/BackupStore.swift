import Foundation

/// What a file looked like at one moment. Compared again right before a swap, so a save made by
/// another app in the meantime is never overwritten.
public struct FileStamp: Equatable, Sendable {
    private let size: Int64
    private let inode: UInt64
    private let seconds: Int
    private let nanoseconds: Int

    /// nil when there is no regular file at `url`.
    public init?(of url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        size = info.st_size
        inode = info.st_ino
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

/// Originals kept in ~/Library/Caches/<bundle-id>/backups/<uuid>/<name> so the user can restore them.
public struct BackupStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public static var standard: BackupStore {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return BackupStore(root: caches.appending(path: AppIdentity.bundleID).appending(path: "backups"))
    }

    /// Copies `file` into the store, then atomically swaps `replacement` into its place, but only if `file`
    /// still matches `stamp`. `replaceItemAt` keeps the original's creation date, permissions and Finder tags.
    public func replace(_ file: URL, with replacement: URL, ifStill stamp: FileStamp) throws -> URL {
        let backup = root.appending(path: UUID().uuidString).appending(path: file.lastPathComponent)
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try FileManager.default.copyItem(at: file, to: backup)
            try Task.checkCancellation() // stopped during a slow copy
            // Checked last, so only a save landing between this line and the rename could be missed.
            // File coordination would close that gap, but can hang on another app that doesn't answer.
            guard FileStamp(of: file) == stamp else { throw SquishError.changed }
        } catch {
            try? FileManager.default.removeItem(at: backup.deletingLastPathComponent())
            throw error
        }
        _ = try FileManager.default.replaceItemAt(file, withItemAt: replacement)
        return backup
    }

    /// Puts the original back, but only while `file` is still exactly what Squish wrote (`digest`), so newer
    /// work is never lost. The restored file is marked so folder watching leaves it alone.
    public func restore(_ backup: URL, to file: URL, ifStill digest: String) throws {
        let name = file.lastPathComponent
        guard FileManager.default.fileExists(atPath: backup.path) else {
            throw SquishError.io("The original of \(name) is no longer kept.")
        }
        guard FileStamp(of: file) != nil else {
            throw SquishError.io("\(name) was moved or deleted. The original is still in the backup folder.")
        }
        let workDir = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true
        )
        defer { try? FileManager.default.removeItem(at: workDir) }
        let copy = workDir.appending(path: name)
        try FileManager.default.copyItem(at: backup, to: copy)
        if let original = SelfWriteGuard.hash(of: copy) { SelfWriteGuard.mark(copy, digest: original) }

        // The stamp is taken before and after hashing: the file could be replaced while its old content is read.
        let stamp = FileStamp(of: file)
        guard let stamp, SelfWriteGuard.hash(of: file) == digest, FileStamp(of: file) == stamp else {
            throw SquishError.io("\(name) changed after Squish made it smaller, so your newer version was kept. The original is still in the backup folder.")
        }
        _ = try FileManager.default.replaceItemAt(file, withItemAt: copy)
    }

    /// Deletes backups older than `days`. An entry whose age can't be read is kept.
    public func prune(olderThan days: Int, now: Date = .now) {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey]
        )) ?? []
        for entry in entries {
            guard let created = try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate, created < cutoff else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }
}
