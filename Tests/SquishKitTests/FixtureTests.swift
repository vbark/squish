import AVFoundation
import Foundation
import ImageIO
import Testing
@testable import SquishKit

/// Runs every fixture in Tests/Fixtures through the real bundled tools in Vendor/bin.
/// Skipped when the tools have not been built (Scripts/build-tools.sh).
struct FixtureTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    static let fixtures = root.appending(path: "Fixtures")
    static let tools = ToolLocator(directories: [root.deletingLastPathComponent().appending(path: "Vendor/bin")])
    static var toolsBuilt: Bool { (try? tools.url(for: "oxipng")) != nil }

    let pipeline = Pipeline(tools: FixtureTests.tools, limiter: Limiter(limit: 4))
    let out = FileManager.default.temporaryDirectory.appending(path: "squish-fixtures-\(UUID().uuidString)")

    /// Fixtures that must get smaller with default (lossless) settings.
    @Test(.enabled(if: toolsBuilt), arguments: ["sample.png", "sample.jpg", "sample.tiff", "sample-lossless.webp"])
    func `lossless optimization shrinks and keeps the image`(name: String) async throws {
        let input = Self.fixtures.appending(path: name)
        let output = out.appending(path: name)
        let result = await pipeline.optimize(input, to: output, formats: FormatSettings())
        #expect(result.error == nil)
        #expect(result.improved, "\(name): \(result.originalSize) to \(result.newSize)")
        try expectSameDimensions(input, output)
    }

    /// Video, audio and PDF with default settings.
    @Test(.enabled(if: toolsBuilt), arguments: ["sample.mp4", "sample.m4a", "sample.mp3", "sample.pdf"])
    func `media and PDF get smaller and stay readable`(name: String) async throws {
        let input = Self.fixtures.appending(path: name)
        let output = out.appending(path: name)
        let result = await pipeline.optimize(input, to: output, formats: FormatSettings())
        #expect(result.error == nil)
        #expect(result.improved, "\(name): \(result.originalSize) to \(result.newSize)")
        if name.hasSuffix(".pdf") {
            #expect(CGPDFDocument(output as CFURL)?.numberOfPages == 1)
        } else {
            let asset = AVURLAsset(url: output)
            let duration = try await asset.load(.duration).seconds
            #expect(abs(duration - 3) < 0.2, "\(name) lasts \(duration) s")
        }
    }

    /// Fixtures that may already be minimal: no error, and any output is still a valid image.
    @Test(.enabled(if: toolsBuilt), arguments: ["sample.heic", "sample-lossy.webp", "sample.gif"])
    func `lossless optimization never fails`(name: String) async throws {
        let input = Self.fixtures.appending(path: name)
        let output = out.appending(path: name)
        let result = await pipeline.optimize(input, to: output, formats: FormatSettings())
        #expect(result.error == nil)
        if result.improved { try expectSameDimensions(input, output) }
    }

    @Test(.enabled(if: toolsBuilt), arguments: ["sample.png", "sample.jpg", "sample-lossy.webp", "sample.heic", "sample.gif"])
    func `lossy optimization shrinks further`(name: String) async throws {
        var formats = FormatSettings()
        let lossy = FormatOptions(lossy: true, quality: 60)
        formats.png = lossy; formats.jpeg = lossy; formats.webp = lossy; formats.heic = lossy; formats.gif = lossy
        let input = Self.fixtures.appending(path: name)
        let output = out.appending(path: name)
        let result = await pipeline.optimize(input, to: output, formats: formats)
        #expect(result.error == nil)
        #expect(result.improved, "\(name): \(result.originalSize) to \(result.newSize)")
        try expectSameDimensions(input, output)
    }

    func expectSameDimensions(_ a: URL, _ b: URL) throws {
        func size(_ url: URL) throws -> [Int] {
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            return [properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0]
        }
        #expect(try size(a) == size(b))
    }
}

/// Files that lost something, or were rewritten when they shouldn't be, in 1.2. Uses the real bundled tools.
struct FormatSafetyTests {
    static let fixtures = FixtureTests.fixtures, tools = FixtureTests.tools
    let pipeline = Pipeline(tools: FixtureTests.tools, limiter: Limiter(limit: 4))
    let dir = FileManager.default.temporaryDirectory.appending(path: "squish-safety-\(UUID().uuidString)")
    var output: URL { dir.appending(path: "out") }

    static var lossy: FormatSettings {
        var formats = FormatSettings()
        formats.png = FormatOptions(lossy: true, quality: 80)
        formats.heic = formats.png
        return formats
    }

    init() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func properties(_ url: URL) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    func image() throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(Self.fixtures.appending(path: "sample.png") as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt), arguments: [true, false])
    func `a Retina PNG keeps its resolution`(lossy: Bool) async throws {
        let input = dir.appending(path: "retina.png"), out = output.appending(path: "retina.png")
        let destination = try #require(CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try image(), [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let result = await pipeline.optimize(input, to: out, formats: lossy ? Self.lossy : FormatSettings())
        #expect(result.improved)
        #expect(try abs((properties(out)[kCGImagePropertyDPIWidth] as? Double ?? 0) - 144) < 0.1)
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt)) func `an animated PNG keeps its frames`() async throws {
        let input = dir.appending(path: "anim.png"), out = output.appending(path: "anim.png")
        let destination = try #require(CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 2, nil))
        for _ in 0..<2 { CGImageDestinationAddImage(destination, try image(), [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.2]] as CFDictionary) }
        #expect(CGImageDestinationFinalize(destination))
        #expect(PNGOptimizer.isAnimated(input))
        #expect(!PNGOptimizer.isAnimated(Self.fixtures.appending(path: "sample.png")))

        try await PNGOptimizer().optimize(input, to: dir.appending(path: "result.png"), options: Self.lossy.png, tools: Self.tools)
        let source = try #require(CGImageSourceCreateWithURL(dir.appending(path: "result.png") as CFURL, nil))
        #expect(CGImageSourceGetCount(source) == 2)
        #expect(await pipeline.optimize(input, to: out, formats: Self.lossy).error == nil)
    }

    @Test func `an HDR photo never loses its gain map`() async throws {
        let input = dir.appending(path: "hdr.heic"), out = output.appending(path: "hdr.heic")
        let destination = try #require(CGImageDestinationCreateWithURL(input as CFURL, "public.heic" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try image(), nil)
        CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, [
            kCGImageAuxiliaryDataInfoData: Data(repeating: 90, count: 1024),
            kCGImageAuxiliaryDataInfoDataDescription: ["Width": 32, "Height": 32, "BytesPerRow": 32, "PixelFormat": 1_278_226_488],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        #expect(try ImageIOOptimizer.hasGainMap(#require(CGImageSourceCreateWithURL(input as CFURL, nil))))

        let result = await pipeline.optimize(input, to: out, formats: Self.lossy)
        if result.improved {
            #expect(try ImageIOOptimizer.hasGainMap(#require(CGImageSourceCreateWithURL(out as CFURL, nil))))
        } else if let error = result.error {
            guard case .skipped = error else { Issue.record("\(error)"); return }
        }
    }

    // MARK: Video

    func ffmpeg(_ arguments: [String]) async throws {
        try await ToolRunner.run(Self.tools.url(for: "ffmpeg"), ["-loglevel", "error", "-nostdin", "-y"] + arguments)
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt)) func `every audio track is kept, and a silent video works`() async throws {
        let sample = Self.fixtures.appending(path: "sample.mp4").path
        let two = dir.appending(path: "two.mp4"), silent = dir.appending(path: "silent.mp4")
        try await ffmpeg(["-i", sample, "-map", "0:v:0", "-map", "0:a:0", "-map", "0:a:0", "-c", "copy", two.path])
        try await ffmpeg(["-i", sample, "-map", "0:v:0", "-c", "copy", silent.path])
        for (input, tracks) in [(two, 2), (silent, 0)] {
            let out = output.appending(path: input.lastPathComponent)
            let result = await pipeline.optimize(input, to: out, formats: FormatSettings())
            #expect(result.error == nil && result.improved)
            #expect(try await AVURLAsset(url: out).loadTracks(withMediaType: .audio).count == tracks)
        }
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt)) func `a half-downloaded video is an error, not a shorter video`() async throws {
        let whole = dir.appending(path: "whole.mp4"), part = dir.appending(path: "part.mp4")
        try await ffmpeg(["-i", Self.fixtures.appending(path: "sample.mp4").path, "-c", "copy", "-movflags", "+faststart", whole.path])
        let data = try Data(contentsOf: whole)
        try data.prefix(data.count * 2 / 3).write(to: part)
        let result = await pipeline.optimize(part, to: output.appending(path: "part.mp4"), formats: FormatSettings())
        guard case .toolFailed = result.error else { Issue.record("got \(result)"); return }
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt)) func `a video that would grow is given up early and left alone`() async throws {
        var small = FormatSettings(), large = FormatSettings()
        small.video.quality = 10
        large.video.quality = 100
        let input = dir.appending(path: "small.mp4"), out = output.appending(path: "small.mp4")
        _ = await pipeline.optimize(Self.fixtures.appending(path: "sample.mp4"), to: input, formats: small)
        let result = await pipeline.optimize(input, to: out, formats: large)
        #expect(result.error == nil && !result.improved)
        #expect(!FileManager.default.fileExists(atPath: out.path))

        // The tool itself must have stopped near the original's size, not written the whole larger video.
        let raw = dir.appending(path: "raw.mp4")
        try await VideoOptimizer().optimize(input, to: raw, options: large.video, tools: Self.tools)
        #expect((Pipeline.fileSize(input)..<Pipeline.fileSize(input) * 3).contains(Pipeline.fileSize(raw)))
    }

    // MARK: PDF

    func pdf(_ name: String, catalog: String) throws -> URL {
        var text = "%PDF-1.7\n", offsets: [Int] = []
        let objects = ["<</Type/Catalog/Pages 2 0 R\(catalog)>>", "<</Type/Pages/Kids[3 0 R]/Count 1>>",
                       "<</Type/Page/Parent 2 0 R/MediaBox[0 0 100 100]>>"]
        for (index, object) in objects.enumerated() {
            offsets.append(text.utf8.count)
            text += "\(index + 1) 0 obj\(object)endobj\n"
        }
        let table = text.utf8.count
        text += "xref\n0 4\n0000000000 65535 f \n" + offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        text += "trailer<</Size 4/Root 1 0 R>>\nstartxref\n\(table)\n%%EOF\n"
        let url = dir.appending(path: name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func `signed PDFs and forms are left alone, ordinary ones are not`() throws {
        #expect(try PDFOptimizer.reasonToSkip(pdf("plain.pdf", catalog: "")) == nil)
        #expect(PDFOptimizer.reasonToSkip(Self.fixtures.appending(path: "sample.pdf")) == nil)
        for catalog in ["/AcroForm<</SigFlags 3/Fields[]>>", "/AcroForm<</Fields[]>>", "/Perms<<>>", "/Sig<</ByteRange[0 1 2 3]>>"] {
            #expect(try PDFOptimizer.reasonToSkip(pdf("form.pdf", catalog: catalog)) != nil, "\(catalog)")
        }
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt)) func `a PDF with a password is skipped quietly`() async throws {
        let locked = dir.appending(path: "locked.pdf")
        try await ToolRunner.run(Self.tools.url(for: "qpdf"), [
            "--encrypt", "test", "test", "256", "--", Self.fixtures.appending(path: "sample.pdf").path, locked.path,
        ])
        let result = await pipeline.optimize(locked, to: output.appending(path: "locked.pdf"), formats: FormatSettings())
        #expect(result.error?.isQuiet == true)
        guard case .skipped = result.error else { Issue.record("got \(result)"); return }
    }
}
