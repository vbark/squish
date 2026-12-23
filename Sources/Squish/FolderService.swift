import Foundation
import os
import SquishKit

/// Watches the enabled folders with FSEvents. Optimizes new or changed files in place, and gives
/// new or changed SVGs in SVG folders a PNG copy.
final class FolderService {
    private let pipeline: Pipeline
    private let ledger = HashLedger.standard
    private let currentSettings: () -> Settings
    private let isActive: () -> Bool
    private let report: ([OptimizationResult]) -> Void
    private let reportSVG: ([OptimizationResult]) -> Void
    /// Runs a job that shows up in the menu and can be stopped there.
    private let runJob: (String, Int, @escaping () async -> Void) async -> Void

    private var stream: FolderEventStream?
    private var consumer: Task<Void, Never>?
    private var watchedPaths: [String] = []
    /// Paths with a job in flight, so a burst of events for one file starts one job.
    /// True when the file was touched again meanwhile and needs another look.
    private var inFlight: [String: Bool] = [:]
    /// Content that gave nothing to save, with the settings used. Without this, every touch by a sync
    /// provider would encode the same video again. Memory only, so a new version of Squish tries again.
    private var tried: [String: FormatSettings] = [:]
    /// SVG path to what it looked like when last converted, so attribute-only events
    /// (tags, quarantine, sync bookkeeping) don't render it again.
    private var converted: [String: String] = [:]

    private static let log = Logger.squish("Folders")

    init(
        pipeline: Pipeline,
        settings: @escaping () -> Settings,
        isActive: @escaping () -> Bool,
        report: @escaping ([OptimizationResult]) -> Void,
        reportSVG: @escaping ([OptimizationResult]) -> Void,
        runJob: @escaping (String, Int, @escaping () async -> Void) async -> Void
    ) {
        self.runJob = runJob
        self.pipeline = pipeline
        self.currentSettings = settings
        self.isActive = isActive
        self.report = report
        self.reportSVG = reportSVG
    }

    /// Call whenever settings or pause state change. Restarts the stream only if the folder list changed.
    func update() {
        let settings = currentSettings()
        var candidates = settings.svgFolders.filter(\.enabled).map(\.url.path)
        if settings.foldersEnabled {
            candidates += settings.folders.filter(\.enabled).map(\.url.path)
        }
        let paths = isActive()
            ? FolderRules.outermost(candidates.filter { FileManager.default.fileExists(atPath: $0) })
            : []
        guard paths != watchedPaths else { return }
        watchedPaths = paths
        consumer?.cancel()
        stream?.stop()
        stream = nil
        guard !paths.isEmpty else { return }

        let stream = FolderEventStream(paths: paths)
        self.stream = stream
        Self.log.info("Watching \(paths.count) folders")
        consumer = Task { [weak self] in
            for await event in stream.events where event.isFile {
                self?.handle(event.path)
            }
        }
    }

    private static let maxAttempts = 3

    private func handle(_ path: String, attempt: Int = 1) {
        if inFlight[path] != nil {
            inFlight[path] = true
            return
        }
        guard isActive() else { return }
        let settings = currentSettings()
        if FolderRules.isSVG(path) {
            guard let folder = FolderRules.folder(for: path, in: settings.svgFolders) else { return }
            start(path, attempt: attempt) { await self.convert(URL(filePath: path), scales: folder.scales, settings: settings) }
            return
        }
        guard settings.foldersEnabled,
              let folder = FolderRules.folder(for: path, in: settings.folders),
              FolderRules.shouldConsider(path, folder: folder)
        else { return }
        let url = URL(filePath: path)
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType ?? nil,
              pipeline.canOptimize(type)
        else { return }
        start(path, attempt: attempt) { await self.optimize(url, formats: settings.formats) }
    }

    /// Runs `work` for `path`. If the file was touched meanwhile, looks at it again with fresh checks, so a
    /// save during the job isn't missed. Squish's own write ends there, recognized by its marker.
    private func start(_ path: String, attempt: Int, _ work: @escaping () async -> Void) {
        inFlight[path] = false
        Task {
            await work()
            let touched = inFlight.removeValue(forKey: path) ?? false
            if touched, attempt < Self.maxAttempts { handle(path, attempt: attempt + 1) }
        }
    }

    private func optimize(_ url: URL, formats: FormatSettings) async {
        guard let digest = await Self.readyDigest(url, ledger: ledger), tried[digest] != formats else { return }
        let pipeline = pipeline, ledger = ledger
        await runJob(url.lastPathComponent, 1) { [self] in
            let result = await Self.optimize(url, pipeline: pipeline, ledger: ledger, formats: formats)
            switch result.error {
            case .changed:
                inFlight[url.path] = true
            case nil where !result.improved, .skipped, .cancelled:
                if tried.count >= 2000 { tried.removeAll() }
                tried[digest] = formats
            default:
                break
            }
            report([result])
        }
    }

    private func convert(_ svg: URL, scales: [Double], settings: Settings) async {
        guard let fingerprint = await Self.fingerprint(of: svg, scales: scales, naming: settings.svgNaming),
              fingerprint != converted[svg.path] else { return }
        let pipeline = pipeline
        await runJob(svg.lastPathComponent, scales.count) { [self] in
            // All sizes at once; the pipeline's limiter caps how many run together.
            let results = await withTaskGroup(of: OptimizationResult?.self) { group in
                for scale in scales {
                    group.addTask {
                        await SVG.convert(svg, scale: scale, naming: settings.svgNaming, formats: settings.formats,
                                          pipeline: pipeline, conflict: .skip)
                    }
                }
                var results: [OptimizationResult] = []
                for await result in group { if let result { results.append(result) } }
                return results
            }
            // Unless every size worked, the next change to the SVG tries again. After Stop, not right away.
            if results.allSatisfy({ $0.error == nil }) { converted[svg.path] = fingerprint }
            if results.contains(where: { $0.error == .cancelled }) { inFlight[svg.path] = false }
            if !results.isEmpty { reportSVG(results) }
        }
    }

    /// What the SVG looks like now, once it has stopped changing. nil means skip it (gone or a placeholder).
    @concurrent
    private static func fingerprint(of svg: URL, scales: [Double], naming: SVGNaming) async -> String? {
        guard FileState.isRegularFile(svg), !FileState.isDataless(svg) else { return nil }
        guard await FileState.waitUntilStable(svg), !FileState.isDataless(svg),
              let attributes = try? FileManager.default.attributesOfItem(atPath: svg.path)
        else { return nil }
        return [
            "\(attributes[.size] as? Int ?? 0)",
            "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)",
            scales.map { "\($0)" }.joined(separator: ","),
            naming.rawValue,
        ].joined(separator: "|")
    }

    /// The content hash of a file that is ready to optimize. nil means it is skipped on purpose (gone,
    /// placeholder, still changing, or Squish's own output).
    @concurrent
    private static func readyDigest(_ url: URL, ledger: HashLedger) async -> String? {
        // Placeholders first: waiting on them would never finish, and reading them would force a download.
        guard FileState.isRegularFile(url), !FileState.isDataless(url) else { return nil }
        guard await FileState.waitUntilStable(url), !FileState.isDataless(url) else { return nil }
        guard let digest = SelfWriteGuard.hash(of: url), !SelfWriteGuard.isMarked(url, digest: digest) else { return nil }
        if await ledger.contains(digest) {
            SelfWriteGuard.mark(url, digest: digest) // the sync provider dropped our attribute; put it back
            return nil
        }
        return digest
    }

    @concurrent
    private static func optimize(_ url: URL, pipeline: Pipeline, ledger: HashLedger, formats: FormatSettings) async -> OptimizationResult {
        let result = await pipeline.optimizeFile(url, formats: formats)
        if let digest = result.digest { await ledger.insert(digest) }
        return result
    }
}
