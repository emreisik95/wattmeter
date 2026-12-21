import XCTest
@testable import Wattmeter

final class UsageRefreshTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func message(_ count: Int, timestamp: String = "2026-12-01T09:00:00Z") -> String {
        """
        {"type": "assistant", "timestamp":"\(timestamp)","requestId":"req","message":{"id":"id","model":"claude-sonnet-4-6","usage":{"output_tokens":\(count),"cache_creation_input_tokens":500,"cache_creation":{"ephemeral_1h_input_tokens":300}}}}
        """
    }

    private func file(_ directory: URL, text: String) throws -> URL {
        let logs = directory.appendingPathComponent("projects/test")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let url = logs.appendingPathComponent("session.jsonl")
        try Data(text.utf8).write(to: url)
        return url
    }

    func testClaudeUsesLastRevisionAndSkipsInvalidTimestamps() throws {
        let input = [message(9), message(17), message(200, timestamp: "invalid")].joined(separator: "\n")
        _ = try file(root, text: input)
        let entries = Parser.loadAllEntries(claudeDir: root)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.outputTokens, 17)
        XCTAssertEqual(entry.cacheWrite5m, 200)
        XCTAssertEqual(entry.cacheWrite1h, 300)
        XCTAssertEqual(entry.sessionId, "session")
    }

    @MainActor func testRefreshReplacesChangesAndDoesNotMixProfiles() async throws {
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        let first = try file(a, text: message(2))
        _ = try file(b, text: message(10))
        let store = UsageStore(cacheDirectory: root.appendingPathComponent("cache"),
                               widgetURL: root.appendingPathComponent("widget.json"))
        await store.refresh(directory: a)
        XCTAssertEqual(store.entries.map(\.outputTokens), [2])
        try Data(message(999).utf8).write(to: first)
        await store.refresh(directory: a)
        XCTAssertEqual(store.entries.map(\.outputTokens), [999])
        await store.refresh(directory: b)
        XCTAssertEqual(store.entries.map(\.outputTokens), [10])
        try FileManager.default.removeItem(at: first)
        await store.refresh(directory: a)
        XCTAssertTrue(store.entries.isEmpty)
    }

    @MainActor func testCompletedScanDrivesBudgetAndProfileSwitch() async throws {
        let store = UsageStore(cacheDirectory: root.appendingPathComponent("cache"),
                               widgetURL: root.appendingPathComponent("widget.json"))
        var alerts = [BudgetEvent]()
        let evaluator = BudgetEvaluator(base: root, notify: { alerts.append($0) })
        store.budgetEvaluator = evaluator
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let url = try file(root, text: message(1, timestamp: timestamp))
        await store.refresh(directory: root)
        XCTAssertTrue(evaluator.ready)
        let budget = Budget(label: "Scan", amountUSD: 1, window: .session)
        try evaluator.save(budget)
        XCTAssertTrue(alerts.isEmpty)
        try Data(message(100000, timestamp: timestamp).utf8).write(to: url)
        await store.refresh(directory: root)
        await store.refresh(directory: root)
        XCTAssertEqual(alerts.map(\.kind), [.exceeded])
        XCTAssertEqual(evaluator.spending[budget.id] ?? 0, 1.50255, accuracy: 0.000001)
        await store.refresh(directory: root.appendingPathComponent("other"))
        XCTAssertTrue(evaluator.budgets.isEmpty)
        XCTAssertTrue(evaluator.lastEvents.isEmpty)
        await store.refresh(directory: root)
        XCTAssertEqual(evaluator.lastEvents, alerts)
        XCTAssertEqual(alerts.count, 1)
    }

    func testCacheSurvivesRestartAndInvalidatesOnSizeChange() throws {
        let url = try file(root, text: message(5))
        let cacheDir = root.appendingPathComponent("cache")
        let stamp = Date(timeIntervalSince1970: 50)
        let cache = TranscriptCache(directory: cacheDir)
        let first = cache.entries(at: url, modified: stamp, bytes: 12) { Parser.loadAllEntries(claudeDir: root) }
        let second = TranscriptCache(directory: cacheDir)
        XCTAssertEqual(second.entries(at: url, modified: stamp, bytes: 12) { XCTFail("cache missed"); return nil }, first)
        XCTAssertTrue(second.entries(at: url, modified: stamp, bytes: 13) { [] }.isEmpty)
    }

    func testBlockReaderPreservesLongLinesAndFinalLine() throws {
        let lines = ["a", String(repeating: "b", count: 2_100_000), "last"]
        let url = try file(root, text: lines.joined(separator: "\n"))
        var result: [String] = []
        try JSONLines.read(url) { result.append(String(decoding: $0, as: UTF8.self)) }
        XCTAssertEqual(result, lines)
    }

    func testCodexRepeatedTotalsAreNotBilledTwice() {
        let event = #"{"timestamp":"2026-01-01T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":30,"cached_input_tokens":20,"output_tokens":5},"total_token_usage":{"total_tokens":35}}}}"#
        let result = CodexProvider.parseRollout(data: Data((event + "\n" + event).utf8), fileURL: root)
        XCTAssertEqual(result.map(\.totalTokens), [35])
    }

    func testCustomPlanDoesNotInventUsageOrProjectBeyondReset() {
        let reset = Date().addingTimeInterval(100)
        let custom = Forecasting.forecast(currentPct: 20, resetsAt: reset, burnPerSec: 0, ceiling: 0)
        XCTAssertEqual(custom.projectedFraction, 0.2)
        let normal = Forecasting.forecast(currentPct: 50, resetsAt: reset, burnPerSec: 0.25, ceiling: 100)
        XCTAssertNil(normal.hitFullAt)
    }
}
