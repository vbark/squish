import Foundation
import ImageIO
import Testing
@testable import SquishKit

struct SVGTests {
    static let fixtures = FixtureTests.fixtures

    @Test func `viewBox without width and height uses the viewBox`() throws {
        #expect(try SVG.intrinsicSize(of: Self.fixtures.appending(path: "gradient.svg")) == CGSize(width: 240, height: 120))
    }

    @Test func `units convert at 96 dpi`() throws {
        let size = try SVG.intrinsicSize(of: Self.fixtures.appending(path: "sized.svg"))
        #expect(abs(size.width - 85.333) < 0.01)
        #expect(abs(size.height - 42.667) < 0.01)
        #expect(SVG.length("1in", relativeTo: nil) == 96)
        #expect(SVG.length("50%", relativeTo: 300) == 150)
        #expect(SVG.length("50%", relativeTo: nil) == nil)
    }

    @Test(arguments: zip([0.5, 1, 2, 3, 1.5], [(120, 60), (240, 120), (480, 240), (720, 360), (360, 180)]))
    func `output dimensions per scale`(scale: Double, expected: (Int, Int)) {
        let pixels = SVG.pixelSize(CGSize(width: 240, height: 120), scale: scale)
        #expect(pixels.width == expected.0 && pixels.height == expected.1)
    }

    @Test func `naming schemes`() {
        let svg = URL(filePath: "/tmp/icon.svg")
        #expect(SVG.outputName(for: svg, scale: 1, naming: .scaleSuffix, pixels: (64, 64)) == "icon.png")
        #expect(SVG.outputName(for: svg, scale: 2, naming: .scaleSuffix, pixels: (128, 128)) == "icon@2x.png")
        #expect(SVG.outputName(for: svg, scale: 0.5, naming: .scaleSuffix, pixels: (32, 32)) == "icon@0.5x.png")
        #expect(SVG.outputName(for: svg, scale: 3, naming: .dimensions, pixels: (192, 96)) == "icon-192x96.png")
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt), arguments: [0.5, 1, 2, 3])
    func `resvg renders at the promised size and never overwrites foreign files`(scale: Double) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "squish-svg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let svg = dir.appending(path: "gradient.svg")
        try FileManager.default.copyItem(at: Self.fixtures.appending(path: "gradient.svg"), to: svg)
        let expected = SVG.pixelSize(CGSize(width: 240, height: 120), scale: scale)

        let pipeline = Pipeline(tools: FixtureTests.tools, limiter: Limiter(limit: 2))
        func convert() async throws -> URL {
            let result = await SVG.convert(svg, scale: scale, naming: .scaleSuffix, formats: FormatSettings(), pipeline: pipeline)
            #expect(result?.error == nil)
            return try #require(result?.file)
        }

        let png = try await convert()
        let source = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == expected.width)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == expected.height)
        #expect(SelfWriteGuard.isMarked(png, digest: try #require(SelfWriteGuard.hash(of: png))))
        #expect(FileManager.default.fileExists(atPath: svg.path))

        // Rendering again replaces Squish's own PNG...
        #expect(try await convert() == png)
        // ...but a PNG the user made is kept and the new one gets a numbered name.
        try FileManager.default.removeItem(at: png)
        try Data("mine".utf8).write(to: png)
        let second = try await convert()
        #expect(second.lastPathComponent.hasSuffix(" 2.png"))
        #expect(try String(contentsOf: png, encoding: .utf8) == "mine")
    }

    @Test(.enabled(if: FixtureTests.toolsBuilt))
    func `a PNG is replaced only by the SVG and size it came from`() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "squish-svg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let icon = dir.appending(path: "icon.svg"), retina = dir.appending(path: "icon@2x.svg")
        for svg in [icon, retina] { try FileManager.default.copyItem(at: Self.fixtures.appending(path: "gradient.svg"), to: svg) }
        let pipeline = Pipeline(tools: FixtureTests.tools, limiter: Limiter(limit: 2))
        func convert(_ svg: URL, _ scale: Double, _ conflict: SVG.Conflict) async -> OptimizationResult? {
            await SVG.convert(svg, scale: scale, naming: .scaleSuffix, formats: FormatSettings(), pipeline: pipeline, conflict: conflict)
        }

        // Both want the name icon@2x.png.
        let first = await convert(icon, 2, .skip)
        #expect(first?.file.lastPathComponent == "icon@2x.png")
        #expect(await convert(retina, 1, .skip) == nil)
        #expect(await convert(retina, 1, .rename)?.file.lastPathComponent == "icon@2x 2.png")

        // A picture Squish only made smaller isn't Squish's to replace.
        let photo = dir.appending(path: "icon.png")
        try FileManager.default.copyItem(at: Self.fixtures.appending(path: "sample.png"), to: photo)
        let digest = try #require(SelfWriteGuard.hash(of: photo))
        SelfWriteGuard.mark(photo, digest: digest)
        #expect(await convert(icon, 1, .skip) == nil)
        #expect(SelfWriteGuard.hash(of: photo) == digest)

        // Nor is one copied from another folder with an SVG of the same name.
        let other = dir.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let otherIcon = other.appending(path: "icon.svg"), copied = other.appending(path: "icon@2x.png")
        try FileManager.default.copyItem(at: icon, to: otherIcon)
        try FileManager.default.copyItem(at: dir.appending(path: "icon@2x.png"), to: copied)
        #expect(getxattr(copied.path, SelfWriteGuard.attribute, nil, 0, 0, 0) > 0)
        #expect(await convert(otherIcon, 2, .skip) == nil)

        // Nor is its own PNG once someone has edited it.
        let png = try #require(first?.file)
        let handle = try FileHandle(forWritingTo: png)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("edit".utf8))
        try handle.close()
        #expect(await convert(icon, 2, .skip) == nil)
    }

    @Test(arguments: ["width='1e30' height='1e30'", "viewBox='0 0 1e400 5'", "width='60000' height='60000'", "width='nan' height='10'"])
    func `an SVG with an absurd size is an error, not a crash`(size: String) async throws {
        let svg = FileManager.default.temporaryDirectory.appending(path: "squish-huge-\(UUID().uuidString).svg")
        try Data("<svg xmlns='http://www.w3.org/2000/svg' \(size)/>".utf8).write(to: svg)
        defer { try? FileManager.default.removeItem(at: svg) }
        let result = await SVG.convert(svg, scale: 3, naming: .scaleSuffix, formats: FormatSettings(),
                                       pipeline: Pipeline(tools: ToolLocator(directories: []), limiter: Limiter(limit: 1)))
        guard case .io = result?.error else { Issue.record("got \(String(describing: result))"); return }
    }
}
