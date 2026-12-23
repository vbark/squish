import CoreGraphics
import Foundation

/// SVG to PNG with the bundled resvg. Sizes follow resvg's rules: width/height in CSS units at 96 dpi,
/// falling back to the viewBox, then to 100x100.
public enum SVG {
    public static let presetScales: [Double] = [0.5, 1, 2, 3]

    /// Size in CSS pixels at 1x.
    public static func intrinsicSize(of url: URL) throws -> CGSize {
        let reader = RootReader()
        let parser = try XMLParser(data: Data(contentsOf: url))
        parser.delegate = reader
        parser.parse()
        guard let attributes = reader.attributes else {
            throw SquishError.io("\(url.lastPathComponent) is not a valid SVG file.")
        }
        let size = size(from: attributes)
        guard size.width.isFinite, size.height.isFinite, max(size.width, size.height) <= 100_000 else {
            throw SquishError.io("\(url.lastPathComponent) has a size that is too large to render.")
        }
        return size
    }

    private static func size(from attributes: [String: String]) -> CGSize {
        let viewBox = attributes["viewBox"].flatMap(parseViewBox)
        let width = length(attributes["width"], relativeTo: viewBox.map { Double($0.width) })
        let height = length(attributes["height"], relativeTo: viewBox.map { Double($0.height) })
        switch (width, height, viewBox) {
        case let (w?, h?, _):
            return CGSize(width: w, height: h)
        case let (w?, nil, box?) where box.width > 0:
            return CGSize(width: w, height: w * box.height / box.width)
        case let (nil, h?, box?) where box.height > 0:
            return CGSize(width: h * box.width / box.height, height: h)
        case let (nil, nil, box?):
            return box.size
        default:
            return CGSize(width: width ?? 100, height: height ?? 100)
        }
    }

    public static func pixelSize(_ size: CGSize, scale: Double) -> (width: Int, height: Int) {
        // Clamped: converting a huge Double to Int would crash.
        func side(_ length: CGFloat) -> Int { Int(min(max(1, (length * scale).rounded()), 10_000_000)) }
        return (side(size.width), side(size.height))
    }

    /// 16384 x 16384, which takes 1 GB of memory to render.
    static let maxPixels = 268_435_456

    /// `icon.png` / `icon@2x.png`, or `icon-512x512.png`. Never the SVG itself.
    public static func outputName(for svg: URL, scale: Double, naming: SVGNaming, pixels: (width: Int, height: Int)) -> String {
        let base = svg.deletingPathExtension().lastPathComponent
        switch naming {
        case .scaleSuffix:
            return scale == 1 ? "\(base).png" : "\(base)@\(scale.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US_POSIX"))))x.png"
        case .dimensions:
            return "\(base)-\(pixels.width)x\(pixels.height).png"
        }
    }

    /// What to do when the PNG's name is taken by a file Squish did not make.
    public enum Conflict: Sendable {
        /// Write `icon 2.png` instead. For conversions the user asked for.
        case rename
        /// Leave it and make nothing. For automatic conversions, so a watched folder never fills with copies.
        case skip
    }

    /// Renders `svg` at `scale`, optimizes the PNG and puts it next to the SVG. All work happens in a temporary
    /// folder, so a watched folder only ever sees the finished file.
    /// Returns nil when `conflict` is `.skip` and the name belongs to a PNG that isn't Squish's own.
    @concurrent
    public static func convert(
        _ svg: URL, scale: Double, naming: SVGNaming, formats: FormatSettings, pipeline: Pipeline, conflict: Conflict = .rename
    ) async -> OptimizationResult? {
        do {
            let pixels = pixelSize(try intrinsicSize(of: svg), scale: scale)
            guard pixels.width * pixels.height <= maxPixels else {
                throw SquishError.io("\(svg.lastPathComponent) would be \(pixels.width) × \(pixels.height) px, which is too large to render.")
            }
            let name = outputName(for: svg, scale: scale, naming: naming, pixels: pixels)
            let target = svg.deletingLastPathComponent().appending(path: name)
            if conflict == .skip, FileManager.default.fileExists(atPath: target.path),
               !SelfWriteGuard.isOutput(target, of: svg, scale: scale) { return nil }

            // Same volume as the SVG, so placing the PNG is an atomic rename.
            let workDir = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: svg, create: true
            )
            defer { try? FileManager.default.removeItem(at: workDir) }
            let rendered = workDir.appending(path: name)
            let smaller = workDir.appending(path: "smaller").appending(path: name)

            // Rendering shares the optimizer's concurrency limit, so converting hundreds of SVGs at once
            // doesn't start hundreds of resvg processes. The slot is given back before optimizing takes one.
            await pipeline.limiter.acquire()
            do {
                try await ToolRunner.run(pipeline.tools.url(for: "resvg"), [
                    "-w", "\(pixels.width)", "-h", "\(pixels.height)", svg.path, rendered.path,
                ])
            } catch {
                await pipeline.limiter.release()
                throw error
            }
            await pipeline.limiter.release()

            let result = await pipeline.optimize(rendered, to: smaller, formats: formats)
            try Task.checkCancellation()
            guard let placed = try place(result.improved ? smaller : rendered, at: target, from: svg, scale: scale, conflict: conflict)
            else { return nil }
            return OptimizationResult(file: placed, originalSize: result.originalSize, newSize: result.newSize,
                                      duration: result.duration, error: result.error)
        } catch {
            return OptimizationResult(file: svg, originalSize: 0, newSize: 0, duration: .zero, error: SquishError(error))
        }
    }

    /// Moves `png` to `target`, replacing only an untouched PNG made from the same SVG and scale.
    /// Any other file there is kept: the PNG gets a numbered name, or nil is returned when `conflict` is `.skip`.
    static func place(_ png: URL, at target: URL, from svg: URL, scale: Double, conflict: Conflict) throws -> URL? {
        guard let digest = SelfWriteGuard.hash(of: png) else {
            throw SquishError.io("Couldn't read the PNG made from \(svg.lastPathComponent).")
        }
        SelfWriteGuard.mark(png, digest: digest, from: svg, scale: scale)
        let stem = target.deletingPathExtension().lastPathComponent
        var candidate = target
        var number = 2
        while true {
            let stamp = FileStamp(of: candidate)
            let isOwn = stamp != nil && SelfWriteGuard.isOutput(candidate, of: svg, scale: scale)
            try Task.checkCancellation() // stopped while hashing
            if isOwn, FileStamp(of: candidate) == stamp {
                _ = try FileManager.default.replaceItemAt(candidate, withItemAt: png)
                return candidate
            }
            if try moveIfAbsent(png, to: candidate) { return candidate }
            if conflict == .skip { return nil }
            candidate = target.deletingLastPathComponent().appending(path: "\(stem) \(number).png")
            number += 1
        }
    }

    /// False when something already exists at `target`, even if it appeared a moment ago.
    private static func moveIfAbsent(_ file: URL, to target: URL) throws -> Bool {
        if renamex_np(file.path, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        if code == EEXIST { return false }
        guard code == ENOTSUP || code == EINVAL else {
            throw SquishError.io("Couldn't save \(target.lastPathComponent): \(String(cString: strerror(code))).")
        }
        // Some network and FAT volumes have no exclusive rename. `moveItem` also refuses to overwrite.
        if FileManager.default.fileExists(atPath: target.path) { return false }
        try FileManager.default.moveItem(at: file, to: target)
        return true
    }

    /// Every SVG directly in `folder`, or in the whole tree when `recursive`. Skips hidden files and placeholders.
    public static func files(in folder: URL, recursive: Bool) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let options: FileManager.DirectoryEnumerationOptions = recursive
            ? [.skipsHiddenFiles, .skipsPackageDescendants]
            : [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: options) else {
            return []
        }
        return enumerator.compactMap { $0 as? URL }
            .filter { FolderRules.isSVG($0.path) && FileState.isRegularFile($0) && !FileState.isDataless($0) }
            .sorted { $0.path < $1.path }
    }

    static func length(_ value: String?, relativeTo reference: Double?) -> Double? {
        guard var text = value?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if text.hasSuffix("%") {
            guard let reference, let percent = Double(text.dropLast()) else { return nil }
            return reference * percent / 100
        }
        let units: [(String, Double)] = [
            ("px", 1), ("pt", 4.0 / 3), ("pc", 16), ("mm", 96 / 25.4), ("cm", 96 / 2.54), ("in", 96), ("em", 16), ("ex", 8),
        ]
        var factor = 1.0
        for (unit, multiplier) in units where text.hasSuffix(unit) {
            text.removeLast(unit.count)
            factor = multiplier
            break
        }
        return Double(text.trimmingCharacters(in: .whitespaces)).map { $0 * factor }
    }

    static func parseViewBox(_ value: String) -> CGRect? {
        let numbers = value.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        guard numbers.count == 4, numbers[2] > 0, numbers[3] > 0 else { return nil }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    }

    private final class RootReader: NSObject, XMLParserDelegate {
        var attributes: [String: String]?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if name == "svg" || name.hasSuffix(":svg") { self.attributes = attributes }
            parser.abortParsing() // only the root element matters
        }
    }
}
