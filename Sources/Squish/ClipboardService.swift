import AppKit
import Observation
import os
import SquishKit
import UniformTypeIdentifiers

/// Watches NSPasteboard.general by polling `changeCount` (there is no change notification), optimizes
/// new media, and writes the smaller version back with a marker type so it never processes its own output.
@Observable
final class ClipboardService {
    /// The user chose "Always Deny" for pasteboard access in System Settings (macOS 15.4+).
    private(set) var accessDenied = false

    @ObservationIgnored private let pasteboard = NSPasteboard.general
    @ObservationIgnored private let pipeline: Pipeline
    @ObservationIgnored private let currentSettings: () -> Settings
    @ObservationIgnored private let isActive: () -> Bool
    @ObservationIgnored private let report: ([OptimizationResult], ToastContent) -> Void
    /// Shows a message to the user.
    @ObservationIgnored private let notify: (String) -> Void
    /// Runs a job that shows up in the menu and can be stopped there.
    @ObservationIgnored private let runJob: (String, Int, @escaping () async -> Void) async -> Void
    @ObservationIgnored private var lastChange = NSPasteboard.general.changeCount
    @ObservationIgnored private var loop: Task<Void, Never>?

    private static let log = Logger.squish("Clipboard")

    nonisolated static var workRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: AppIdentity.bundleID).appending(path: "clipboard")
    }

    /// The clipboard holds files, or can't tell. Judged by type names, which never triggers the privacy alert.
    /// Not by Squish's marker, because clipboard managers can put the files back without it.
    static var mayHoldFiles: Bool { NSPasteboard.general.types?.contains(.fileURL) ?? true }

    init(
        pipeline: Pipeline,
        settings: @escaping () -> Settings,
        isActive: @escaping () -> Bool,
        report: @escaping ([OptimizationResult], ToastContent) -> Void,
        notify: @escaping (String) -> Void,
        runJob: @escaping (String, Int, @escaping () async -> Void) async -> Void
    ) {
        self.notify = notify
        self.runJob = runJob
        self.pipeline = pipeline
        self.currentSettings = settings
        self.isActive = isActive
        self.report = report
    }

    func start() {
        lastChange = pasteboard.changeCount
        loop = Task { [weak self] in
            while !Task.isCancelled, let self {
                self.tick()
                try? await Task.sleep(for: self.interval)
            }
        }
    }

    /// Reading `changeCount` is cheap and silent. Copies come from the user, so poll fast while they are
    /// at the keyboard or mouse and back off when they step away.
    private var interval: Duration {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: Self.anyInput)
        if idle < 30 { return .milliseconds(150) }
        if idle < 300 { return .milliseconds(500) }
        return .seconds(2)
    }

    private static let anyInput = CGEventType(rawValue: ~0)!

    private func tick() {
        let count = pasteboard.changeCount
        guard count != lastChange else { return }
        lastChange = count

        let settings = currentSettings()
        guard isActive(), settings.clipboardEnabled else { return }
        if #available(macOS 15.4, *) {
            accessDenied = pasteboard.accessBehavior == .alwaysDeny
            guard !accessDenied else { return }
        }
        let types = pasteboard.types?.map(\.rawValue) ?? []
        switch ClipboardRules.action(for: types, kinds: settings.clipboardKinds) {
        case .ignore: break
        case .image(let type): optimizeImage(type, changeCount: count, settings: settings)
        case .files: optimizeFiles(changeCount: count, settings: settings)
        }
    }

    // MARK: Image data

    private func optimizeImage(_ type: UTType, changeCount: Int, settings: Settings) {
        // This read is what triggers the macOS privacy alert. nil means denied or already gone.
        guard let data = pasteboard.data(forType: NSPasteboard.PasteboardType(type.identifier)) else { return }
        let pipeline = pipeline
        Task {
            await runJob("Clipboard image", 1) { [self] in
                let (result, output) = await Self.optimize(data, type: type, pipeline: pipeline, formats: settings.formats)
                // Stopped, or the user copied something else meanwhile.
                guard !Task.isCancelled, pasteboard.changeCount == changeCount else { return }
                guard let output else { return report([result], ToastContent(results: [result], restore: nil)) }
                publish({ [Self.item(output.data, type: output.type)] }, original: { [Self.item(data, type: type)] }) {
                    report([result], ToastContent(results: [result], restore: $0))
                }
            }
        }
    }

    /// TIFF (what many apps copy) becomes PNG; everything else keeps its format.
    @concurrent
    private static func optimize(
        _ data: Data, type: UTType, pipeline: Pipeline, formats: FormatSettings
    ) async -> (OptimizationResult, (data: Data, type: UTType)?) {
        var inputType = type
        var inputData = data
        if type.conforms(to: .tiff), let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
            inputType = .png
            inputData = png
        }
        let dir = workRoot.appending(path: UUID().uuidString)
        // The result and the original are both held in memory, so no copy of the image stays on disk.
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "Clipboard image.\(inputType.preferredFilenameExtension ?? "img")"
        let input = dir.appending(path: name)
        let output = dir.appending(path: "out").appending(path: name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try inputData.write(to: input)
        } catch {
            return (OptimizationResult(file: input, originalSize: data.count, newSize: data.count, duration: .zero,
                                       error: .io(error.localizedDescription)), nil)
        }
        let result = await pipeline.optimize(input, to: output, formats: formats)
        if result.error == .cancelled { return (result, nil) }
        // A converted TIFF is worth writing back even if the PNG optimizer had nothing to add.
        let best = (try? Data(contentsOf: output)) ?? (inputType != type ? inputData : nil)
        guard let best, best.count < data.count else {
            return (OptimizationResult(file: input, originalSize: data.count, newSize: data.count,
                                       duration: result.duration, error: result.error), nil)
        }
        return (OptimizationResult(file: input, originalSize: data.count, newSize: best.count, duration: result.duration),
                (best, inputType))
    }

    private static func item(_ data: Data, type: UTType) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        item.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardRules.markerType))
        return item
    }

    /// Puts `items` on the clipboard, then calls `done` with the action that restores `original`.
    /// If that fails, `original` goes back and the user is told.
    private func publish(
        _ items: @escaping () -> [NSPasteboardItem], original: @escaping () -> [NSPasteboardItem], done: (@escaping () -> Void) -> Void
    ) {
        switch write(items, fallback: original) {
        case .written(let count):
            done { [self] in restore(original, over: count, fallback: items) }
        case .fellBack:
            notify("Couldn't put the smaller version on the clipboard. The original is still there.")
        case .takenOver:
            break // the user copied something else, which stays
        case .lost:
            notify("Couldn't write to the clipboard. Copy the original again.")
        }
    }

    /// Restores `original`, but only while the clipboard still holds what Squish wrote.
    private func restore(_ original: () -> [NSPasteboardItem], over written: Int, fallback: () -> [NSPasteboardItem]) {
        guard pasteboard.changeCount == written else {
            return notify("The clipboard has changed since, so it was left alone.")
        }
        switch write(original, fallback: fallback) {
        case .written, .takenOver: break
        case .fellBack: notify("Couldn't restore the original. The smaller version is still there.")
        case .lost: notify("Couldn't write to the clipboard. Copy the original again.")
        }
    }

    private func write(_ items: () -> [NSPasteboardItem], fallback: () -> [NSPasteboardItem]) -> PasteboardWriter.Outcome {
        let outcome = PasteboardWriter(pasteboard).write(items, fallback: fallback) { lastChange = $0 }
        if case .written = outcome {} else { Self.log.error("Could not write to the clipboard") }
        return outcome
    }

    // MARK: Copied files

    /// Copied files are never modified. Optimized copies go to the cache and their URLs replace the originals.
    private func optimizeFiles(changeCount: Int, settings: Settings) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let candidates = urls.filter { url in
            guard let type = UTType(filenameExtension: url.pathExtension), let kind = FileKind(type: type) else { return false }
            return settings.clipboardKinds.contains(kind) && pipeline.canOptimize(type)
        }
        guard !candidates.isEmpty else { return }
        let pipeline = pipeline
        let title = candidates.count == 1 ? candidates[0].lastPathComponent : "\(candidates.count) copied files"
        Task {
            await runJob(title, candidates.count) { [self] in
                var outputs: [URL: URL] = [:]
                let results = await withTaskGroup(of: (URL, OptimizationResult, URL).self) { group in
                    for url in candidates {
                        let output = Self.workRoot.appending(path: UUID().uuidString).appending(path: url.lastPathComponent)
                        group.addTask { (url, await pipeline.optimize(url, to: output, formats: settings.formats), output) }
                    }
                    var results: [(URL, OptimizationResult, URL)] = []
                    for await result in group { results.append(result) }
                    return results
                }
                for (url, result, output) in results where result.improved { outputs[url] = output }
                guard !Task.isCancelled, pasteboard.changeCount == changeCount else { return }
                let optimized = results.map(\.1)
                guard !outputs.isEmpty else { return report(optimized, ToastContent(results: optimized, restore: nil)) }
                publish({ [outputs] in urls.map { Self.item(outputs[$0] ?? $0) } }, original: { urls.map(Self.item) }) {
                    report(optimized, ToastContent(results: optimized, restore: $0))
                }
            }
        }
    }

    private static func item(_ url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardRules.markerType))
        return item
    }
}
