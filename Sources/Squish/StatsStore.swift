import AppKit
import Observation
import os
import SquishKit

/// Records every optimization and reads the stats of every Mac sharing the sync folder.
///
/// Each Mac writes only `Stats/<device id>.json`, so two Macs never overwrite each other's numbers
/// (unlike settings, where the newest file wins). Without a sync folder the file lives in Application Support;
/// when sync is turned on it is merged into the sync folder.
///
/// The file on disk is the source of truth for this Mac. Memory only holds events not saved yet, and every
/// save re-reads the file and appends to it, so nothing recorded before the first load is ever lost.
/// A file that can't be read is never overwritten.
@Observable
final class StatsStore {
    /// Every Mac's file, this one included (with unsaved events).
    private(set) var files: [StatsFile] = []

    @ObservationIgnored private var others: [StatsFile] = []
    @ObservationIgnored private var saved: StatsFile
    /// The folder `saved` was read from; nil until the first successful read.
    @ObservationIgnored private var savedFolder: URL?
    /// Not on disk yet, oldest first. Numbered, so a save or reset clears only what it covered.
    @ObservationIgnored private var pending: [Change] = []
    @ObservationIgnored private var lastNumber = 0
    @ObservationIgnored private var saveTimer: Task<Void, Never>?
    /// The last queued disk operation. Each one waits for the one before, so they never overlap or swap order.
    @ObservationIgnored private var lastOperation: Task<Void, Never>?
    @ObservationIgnored private let syncFolder: () -> URL?

    nonisolated private static let log = Logger.squish("Stats")
    nonisolated private static let deviceKey = "statsDeviceID"

    nonisolated static let deviceID: String = {
        if let id = UserDefaults.standard.string(forKey: deviceKey) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: deviceKey)
        return id
    }()

    static var deviceName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    nonisolated static let localFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: AppIdentity.bundleID).appending(path: "Stats")

    @ObservationIgnored private let history: StatsHistory
    @ObservationIgnored private let saveDelay: Duration

    init(history: StatsHistory = StatsHistory(deviceID: StatsStore.deviceID, localFolder: StatsStore.localFolder),
         saveDelay: Duration = .seconds(2), syncFolder: @escaping () -> URL?) {
        self.history = history
        self.saveDelay = saveDelay
        self.syncFolder = syncFolder
        saved = StatsFile(deviceID: history.deviceID, deviceName: Self.deviceName)
        publish()
        reload()
    }

    var folder: URL { syncFolder()?.appending(path: "Stats") ?? history.localFolder }

    var report: StatsReport { StatsReport(files: files) }

    // MARK: Recording

    /// Records finished jobs. Failed ones are skipped; files that were already optimal count as such.
    func record(_ results: [OptimizationResult], source: StatSource, kind: StatKind? = nil) {
        let events = results.compactMap { Self.event(for: $0, source: source, kind: kind) }
        guard !events.isEmpty else { return }
        add(events, removed: false)
    }

    /// The user restored the original, so the savings no longer exist.
    func forget(_ result: OptimizationResult) {
        guard let event = Self.event(for: result, source: .manual, kind: nil) else { return }
        add([event], removed: true)
    }

    private struct Change {
        let number: Int
        let event: StatEvent
        /// The user restored the original, so drop the event instead of adding it.
        let removed: Bool
    }

    private func add(_ events: [StatEvent], removed: Bool) {
        for event in events {
            lastNumber += 1
            pending.append(Change(number: lastNumber, event: event, removed: removed))
        }
        publish()
        scheduleSave()
    }

    private static func event(for result: OptimizationResult, source: StatSource, kind: StatKind?) -> StatEvent? {
        guard result.error == nil, result.originalSize > 0 else { return nil }
        let ext = result.file.pathExtension.lowercased()
        let parts = result.duration.components
        let ms = Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
        return StatEvent(date: result.date, kind: kind ?? StatKind(fileExtension: ext), format: kind == .svg ? "svg" : ext,
                         source: source, originalSize: result.originalSize, newSize: min(result.newSize, result.originalSize),
                         milliseconds: ms, name: result.file.lastPathComponent)
    }

    /// Clears this Mac's stats up to now. Other Macs keep theirs. `failed` gets a message if nothing was cleared.
    func resetThisMac(failed: @escaping (String) -> Void) {
        let folder = folder, last = lastNumber
        enqueue { [self] in
            do {
                try await Self.reset(history, in: folder, deviceName: Self.deviceName)
            } catch {
                Self.log.error("Could not reset stats: \(error.localizedDescription, privacy: .public)")
                return failed(error.localizedDescription)
            }
            pending.removeAll { $0.number <= last }
            if savedFolder ?? folder == folder { saved = StatsFile(deviceID: history.deviceID, deviceName: Self.deviceName) }
            publish()
        }
    }

    private func publish() {
        var mine = saved
        mine.deviceName = Self.deviceName
        mine.append(pending.filter { !$0.removed }.map(\.event))
        mine.remove(pending.filter(\.removed).map(\.event))
        files = others + [mine]
    }

    // MARK: Disk

    private func enqueue(_ operation: @escaping () async -> Void) {
        let previous = lastOperation
        lastOperation = Task {
            await previous?.value
            await operation()
        }
    }

    private func scheduleSave(delay: Duration? = nil) {
        saveTimer?.cancel()
        saveTimer = Task {
            try? await Task.sleep(for: delay ?? saveDelay)
            guard !Task.isCancelled else { return }
            // Fixed now: a save that waits in line must not take events recorded after a reset queued behind it.
            let last = lastNumber
            enqueue { [self] in await save(upTo: last) }
        }
    }

    /// Unsaved events stay in memory until they are on disk, and are tried again if saving fails.
    private func save(upTo last: Int) async {
        let batch = pending.filter { $0.number <= last }, folder = folder
        guard !batch.isEmpty else { return }
        do {
            let written = try await Self.append(history, batch.filter { !$0.removed }.map(\.event), removing: batch.filter(\.removed).map(\.event),
                                                to: folder, known: savedFolder == folder ? saved : nil, deviceName: Self.deviceName)
            pending.removeAll { $0.number <= last }
            saved = written
            savedFolder = folder
            publish()
        } catch {
            Self.log.error("Could not save stats: \(error.localizedDescription, privacy: .public)")
            scheduleSave(delay: .seconds(60))
        }
    }

    /// Reads every Mac's file. Cheap; called at launch, when the Stats page opens and while it stays open.
    /// If this Mac's file can't be read, the numbers on screen stay as they were.
    func reload() {
        enqueue { [self] in
            let folder = folder, sameFolder = savedFolder == folder
            others = await Self.others(history, in: folder, known: sameFolder ? others : [])
            do {
                saved = try await Self.load(history, from: folder, known: sameFolder ? saved : nil, deviceName: Self.deviceName)
                savedFolder = folder
            } catch {
                Self.log.error("Could not read stats: \(error.localizedDescription, privacy: .public)")
            }
            publish()
        }
    }

    // File coordination can block while iCloud or OneDrive downloads, so keep it off the main actor.
    @concurrent private static func append(
        _ history: StatsHistory, _ events: [StatEvent], removing removals: [StatEvent], to folder: URL, known: StatsFile?, deviceName: String
    ) async throws -> StatsFile {
        try history.append(events, removing: removals, to: folder, known: known, deviceName: deviceName)
    }

    @concurrent private static func load(_ history: StatsHistory, from folder: URL, known: StatsFile?, deviceName: String) async throws -> StatsFile {
        try history.load(from: folder, known: known, deviceName: deviceName)
    }

    @concurrent private static func others(_ history: StatsHistory, in folder: URL, known: [StatsFile]) async -> [StatsFile] {
        history.others(in: folder, known: known)
    }

    @concurrent private static func reset(_ history: StatsHistory, in folder: URL, deviceName: String) async throws {
        try history.reset(in: folder, deviceName: deviceName)
    }
}
