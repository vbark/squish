import Foundation
import SquishKit
import Testing
@testable import Squish

/// Runs the real store on temporary files.
struct StatsStoreTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "squish-store-\(UUID().uuidString)")
    var history: StatsHistory { StatsHistory(deviceID: "me", localFolder: root) }

    func result(_ name: String) -> OptimizationResult {
        OptimizationResult(file: URL(filePath: "/tmp/\(name)"), originalSize: 1000, newSize: 400, duration: .milliseconds(5))
    }

    func saved() -> [String] { ((try? StatsIO.read(history.url(in: root)))??.events ?? []).map(\.name) }

    func shown(_ store: StatsStore) -> [String] { store.report.files.flatMap(\.events).map(\.name) }

    func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }

    /// Holds the stats file the way a slow cloud download does, until the returned closure is called.
    func block() async -> () -> Void {
        let release = DispatchSemaphore(value: 0), url = history.url(in: root)
        await withCheckedContinuation { held in
            Thread.detachNewThread {
                NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: nil) { _ in
                    held.resume()
                    release.wait()
                }
            }
        }
        return { release.signal() }
    }

    @Test(.timeLimit(.minutes(1))) func `reset clears what came before the click and nothing after`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try StatsIO.write(StatsFile(deviceID: "me", deviceName: "Mac"), to: history.url(in: root))
        let release = await block()
        let store = StatsStore(history: history, saveDelay: .milliseconds(20)) { nil } // its first load now waits
        store.record([result("before.png")], source: .manual)
        try await Task.sleep(for: .milliseconds(200)) // the save is in line behind the load
        store.resetThisMac { Issue.record("reset failed: \($0)") }
        store.record([result("after.png")], source: .manual)
        release()

        try await wait { saved() == ["after.png"] }
        try await Task.sleep(for: .milliseconds(200))
        #expect(saved() == ["after.png"])
        #expect(shown(store) == ["after.png"])
    }

    @Test(.timeLimit(.minutes(1))) func `a failed reset is reported and keeps the numbers`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = root.appending(path: "Unplugged/Squish")
        let store = StatsStore(history: history, saveDelay: .seconds(30)) { gone }
        store.record([result("kept.png")], source: .manual)
        var message: String?
        store.resetThisMac { message = $0 }
        try await wait { message != nil }
        #expect(shown(store) == ["kept.png"])
    }

    @Test(.timeLimit(.minutes(1))) func `restoring a file right after optimizing it leaves no stat`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StatsStore(history: history, saveDelay: .milliseconds(20)) { nil }
        let restored = result("restored.png")
        store.record([restored, result("kept.png")], source: .folder)
        store.forget(restored)
        try await wait { saved() == ["kept.png"] }
        #expect(shown(store) == ["kept.png"])
    }
}
