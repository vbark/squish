import CryptoKit
import Foundation

/// Recognizes files Squish wrote, so it never re-optimizes its own output or loops on its own write events.
/// Two layers: an extended attribute holding the content's hash, and a ledger of output hashes for cloud providers
/// that drop extended attributes on sync.
public enum SelfWriteGuard {
    public static let attribute = "\(AppIdentity.bundleID).optimized"

    /// The value written by Squish 1.2 and earlier, which says nothing about the content.
    private static let legacyValue = "1"

    /// Marks `url` as Squish output with this content. An edit makes the mark stop matching.
    public static func mark(_ url: URL, digest: String) {
        write(digest, to: url)
    }

    /// Marks a PNG as made from `svg` at `scale`. Only that same conversion may replace it later.
    static func mark(_ url: URL, digest: String, from svg: URL, scale: Double) {
        write(svgValue(digest: digest, svg: svg, scale: scale), to: url)
    }

    /// True when the file is unchanged since Squish wrote it. Pass its current `digest`.
    /// A mark from 1.2 or earlier also counts: enough to not compress the file again, never enough to replace it.
    public static func isMarked(_ url: URL, digest: String) -> Bool {
        guard let value = value(of: url) else { return false }
        return value == legacyValue || value == digest || value.hasPrefix("svg:\(digest):")
    }

    /// True when `url` is an untouched PNG that Squish made from this `svg` at this `scale`.
    static func isOutput(_ url: URL, of svg: URL, scale: Double) -> Bool {
        guard let value = value(of: url), value.hasPrefix("svg:"), let digest = hash(of: url) else { return false }
        return value == svgValue(digest: digest, svg: svg, scale: scale)
    }

    /// The SVG's whole path counts, so a PNG copied next to another `icon.svg` isn't taken for its output.
    /// Home-relative like watched folders, so it means the same on every Mac.
    private static func svgValue(digest: String, svg: URL, scale: Double) -> String {
        let path = (svg.resolvingSymlinksInPath().path as NSString).abbreviatingWithTildeInPath
        return "svg:\(digest):\(scale):\(hex(SHA256.hash(data: Data(path.utf8))))"
    }

    private static func write(_ value: String, to url: URL) {
        let bytes = Array(value.utf8)
        _ = url.withUnsafeFileSystemRepresentation { path in
            setxattr(path, attribute, bytes, bytes.count, 0, 0)
        }
    }

    private static func value(of url: URL) -> String? {
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = url.withUnsafeFileSystemRepresentation { path in
            getxattr(path, attribute, &bytes, bytes.count, 0, 0)
        }
        return count >= 0 ? String(decoding: bytes[..<count], as: UTF8.self) : nil
    }

    public static func hash(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return hex(SHA256.hash(data: data))
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Hashes of files Squish produced, persisted between launches. Capped so it never grows unbounded.
public actor HashLedger {
    private let url: URL
    private var hashes: [String]
    private var lookup: Set<String>
    private let limit: Int

    public init(url: URL, limit: Int = 5000) {
        self.url = url
        self.limit = limit
        let stored = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: url))) ?? []
        hashes = stored
        lookup = Set(stored)
    }

    public static var standard: HashLedger {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HashLedger(url: support.appending(path: AppIdentity.bundleID).appending(path: "optimized-hashes.json"))
    }

    public func contains(_ hash: String) -> Bool { lookup.contains(hash) }

    public func insert(_ hash: String) {
        guard lookup.insert(hash).inserted else { return }
        hashes.append(hash)
        if hashes.count > limit {
            let dropped = hashes.prefix(hashes.count - limit)
            lookup.subtract(dropped)
            hashes.removeFirst(dropped.count)
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(hashes).write(to: url, options: .atomic)
    }
}
