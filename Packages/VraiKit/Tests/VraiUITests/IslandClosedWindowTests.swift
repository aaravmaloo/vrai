import Foundation
import Testing
import VraiGit
@testable import VraiCore
@testable import VraiUI

@MainActor
@Suite(.serialized)
struct IslandClosedWindowTests {
    let island: IslandCenter
    let window: WindowModel
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "vrai-island-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let app = AppModel(launch: LaunchOptions(sandbox: dir))
        let reference = app.request(RepositoryReference(url: dir))
        window = WindowModel(reference: reference, store: try app.store(for: reference), preferences: app.preferences, now: nil)
        island = IslandCenter(headless: true)
        island.mode = .activity
        window.router = IslandRouter(window: window, island: island)
    }

    func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<300 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "\(what)")
    }

    @Test(arguments: [true, false])
    func pushThatOutlivesItsWindowLeavesTheNotch(succeeds: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let sync = window.sync
        IslandWiring.connect(window)
        let gate = AsyncStream.makeStream(of: Void.self)
        let handle = window.store.start { _ in
            for await _ in gate.stream { break }
            if !succeeds { throw GitError(.cancelled) }
        }
        var finished = false
        sync.run(.push, handle, busy: "Pushing main", retry: nil) { finished = true }
        try await wait("the push shows") { island.current?.phase == .running }

        IslandWiring.disconnect(window)
        SyncHub.shared.remove(window)
        #expect(SyncHub.shared.holds(window))
        #expect(!SyncHub.shared.allModels.contains { $0 === sync })

        gate.continuation.finish()
        try await wait("the window is let go") { !SyncHub.shared.holds(window) }
        #expect(finished == succeeds)
        island.tick(Date().addingTimeInterval(1))
        #expect(!island.activities.contains { $0.isLive })
    }

    @Test func idleWindowIsLetGoAtOnce() {
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = window.sync
        SyncHub.shared.remove(window)
        #expect(!SyncHub.shared.holds(window))
    }

    @Test func runningChecksLeaveWhenNothingReportsOnThem() {
        defer { try? FileManager.default.removeItem(at: dir) }
        let running = island.show(IslandActivity(id: window.checksActivity(for: "abc"), phase: .running, title: "Checks running on main"))
        let other = island.show(IslandActivity(phase: .running, title: "Pushing main"))
        ChecksAnnouncer.clear(window, island: island)
        island.tick(Date().addingTimeInterval(1))
        #expect(!island.contains(running))
        #expect(island.contains(other))
        #expect(window.checksActivities.isEmpty)
    }
}
