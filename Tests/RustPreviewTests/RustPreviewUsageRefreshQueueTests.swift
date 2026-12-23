import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewUsageRefreshQueueTests: XCTestCase {
    @MainActor
    func testVisibleCodexStartsTogetherAndNextProfileFillsFreedSlot() async {
        let codexStarted = expectation(description: "Four Codex profiles start")
        codexStarted.expectedFulfillmentCount = 4
        let claudeStarted = expectation(description: "Queued profile refills the freed slot")
        let profiles = [profile("claude", .claude), profile("codex1", .codex),
                        profile("codex2", .codex), profile("codex3", .codex), profile("codex4", .codex)]
        let gate = ReadGate(codexStarted: codexStarted, claudeStarted: claudeStarted)
        var delivered: [String] = []

        let run = Task {
            await RustPreviewAppModel.readProfilesConcurrently(profiles, preferredProvider: .codex, read: { p in
                await gate.read(p)
            }, receive: { p, _ in delivered.append(p.id) })
        }
        await fulfillment(of: [codexStarted], timeout: 2)
        XCTAssertEqual(Set(gate.started), Set(["codex1", "codex2", "codex3", "codex4"]))
        XCTAssertEqual(gate.peak, 4)

        gate.finish("codex2")
        await fulfillment(of: [claudeStarted], timeout: 2)
        XCTAssertEqual(Set(gate.started), Set(profiles.map(\.id)))
        XCTAssertEqual(gate.peak, 4)
        XCTAssertTrue(gate.active.contains("codex1"))
        XCTAssertTrue(gate.active.contains("codex3"))

        gate.finishAll()
        await run.value
        XCTAssertEqual(Set(delivered), Set(profiles.map(\.id)))
        XCTAssertEqual(delivered.count, 5)
    }

    private func profile(_ id: String, _ provider: MultiAccountProvider) -> MultiAccountProfile {
        .init(id: id, provider: provider, label: id, email: nil, providerAccountId: id,
              workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: id)
    }

    @MainActor
    private final class ReadGate {
        let codexStarted: XCTestExpectation
        let claudeStarted: XCTestExpectation
        var started: [String] = []
        var active: Set<String> = []
        var peak = 0
        var pending: [String: CheckedContinuation<Void, Never>] = [:]
        var drain = false

        init(codexStarted: XCTestExpectation, claudeStarted: XCTestExpectation) {
            self.codexStarted = codexStarted
            self.claudeStarted = claudeStarted
        }

        func read(_ profile: MultiAccountProfile) async -> [MultiAccountReading] {
            started.append(profile.id)
            active.insert(profile.id)
            peak = max(peak, active.count)
            await withCheckedContinuation { continuation in
                if drain { continuation.resume() }
                else { pending[profile.id] = continuation }
                (profile.provider == .codex ? codexStarted : claudeStarted).fulfill()
            }
            active.remove(profile.id)
            return []
        }

        func finish(_ id: String) { pending.removeValue(forKey: id)?.resume() }
        func finishAll() {
            drain = true
            for id in Array(pending.keys) { finish(id) }
        }
    }
}
