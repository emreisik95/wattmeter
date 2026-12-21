import XCTest
@testable import Wattmeter

@MainActor
final class BudgetEvaluatorTests: XCTestCase {
    private final class Secrets: WebhookSecrets {
        var values = [String: String]()
        var fail = false
        func load(ref: String) -> String? { values[ref] }
        func save(_ url: String, ref: String) throws {
            if fail { throw BudgetError.keychain }
            values[ref] = url
        }
        func delete(ref: String) -> Bool { values.removeValue(forKey: ref) != nil }
    }

    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directory: URL { base.appendingPathComponent("work") }
    private let secrets = Secrets()
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let client = WebhookSenderTests.MockClient()

    override func tearDown() async throws {
        if FileManager.default.fileExists(atPath: base.path) { try FileManager.default.removeItem(at: base) }
    }

    private func makeEvaluator() -> BudgetEvaluator {
        let evaluator = BudgetEvaluator(base: base, secrets: secrets, sender: WebhookSender(client: client))
        evaluator.activate(directory)
        return evaluator
    }

    private func entry(_ cost: Double, offset: Double = 0, project: String = "p", model: String = "m") -> UsageEntry {
        UsageEntry(id: UUID().uuidString, timestamp: now.addingTimeInterval(offset),
                   model: model, project: project, sessionId: "s", inputTokens: 1, outputTokens: 0,
                   cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0, cost: cost, provider: nil)
    }

    func testAllCrossingsArePersistedAndDeduplicated() async throws {
        let evaluator = makeEvaluator()
        let b = Budget(label: "Budget", amountUSD: 10, window: .daily)
        try evaluator.save(b)
        for cost in [4.99, 5, 5, 7.5, 9, 10, 10, 3, 12] {
            await evaluator.evaluate([entry(cost)], directory: directory, now: now)
        }
        XCTAssertEqual(evaluator.lastEvents.map(\.kind), [.crossed50, .crossed75, .crossed90, .exceeded])
        let restarted = makeEvaluator()
        await restarted.evaluate([entry(12)], directory: directory, now: now)
        XCTAssertEqual(restarted.lastEvents, evaluator.lastEvents)
        await restarted.evaluate([entry(6, offset: 86400)], directory: directory, now: now.addingTimeInterval(86400))
        XCTAssertEqual(restarted.lastEvents.last?.kind, .crossed50)
    }

    func testNoRetroactiveAlertAndOneAlertPerJump() async throws {
        let evaluator = makeEvaluator()
        var b = Budget(label: "Budget", amountUSD: 10, window: .daily)
        await evaluator.evaluate([entry(8)], directory: directory, now: now)
        try evaluator.save(b, now: now)
        XCTAssertTrue(evaluator.lastEvents.isEmpty)
        b.amountUSD = 20
        try evaluator.save(b, now: now)
        await evaluator.evaluate([entry(21)], directory: directory, now: now)
        XCTAssertEqual(evaluator.lastEvents.map(\.kind), [.exceeded])
    }

    func testSpendScopesAndWindowLimits() async throws {
        let entries = [entry(2), entry(40, offset: -86400), entry(99, offset: 3), entry(7, model: "other"), entry(8, project: "other")]
        let b = Budget(label: "Test", amountUSD: 12, window: .daily, project: "p", model: "m")
        XCTAssertEqual(BudgetEvaluator.spend(entries: entries, window: .daily, now: now, budget: b), 2)
        XCTAssertEqual(BudgetEvaluator.spend(entries: entries, window: .daily, now: now), 17)
        XCTAssertEqual(BudgetEvaluator.spend(entries: [entry(4, offset: -14400), entry(8, offset: -21600)], window: .session, now: now), 4)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let sunday = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12))!
        let reset = try XCTUnwrap(BudgetWindow.weekly.reset(at: sunday, calendar: calendar))
        XCTAssertEqual(calendar.component(.weekday, from: reset), 2)
        XCTAssertEqual(calendar.component(.hour, from: reset), 0)
        XCTAssertEqual(reset, BudgetWindow.daily.reset(at: sunday, calendar: calendar))
    }

    func testRollingFiveHoursRearms() async throws {
        let evaluator = makeEvaluator()
        try evaluator.save(Budget(label: "Rolling", amountUSD: 10, window: .session))
        for cost in [0.0, 11, 11, 0, 10] {
            await evaluator.evaluate([entry(cost)], directory: directory, now: now)
        }
        XCTAssertEqual(evaluator.lastEvents.map(\.kind), [.exceeded, .exceeded])
    }

    func testSecretsAreRotatedAndProfileDataStaysIsolated() async throws {
        let evaluator = makeEvaluator()
        let b = Budget(label: "Test", amountUSD: 2, window: .weekly)
        try evaluator.save(b, webhook: .replace("https://example.com/SECRET"))
        let url = BudgetStore(directory: directory, base: base).url
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("SECRET".utf8)))
        let old = try XCTUnwrap(evaluator.budgets.first?.webhookKeychainRef)
        secrets.fail = true
        XCTAssertThrowsError(try evaluator.save(b, webhook: .replace("https://example.com/replacement")))
        XCTAssertNotNil(secrets.values[old])
        XCTAssertEqual(makeEvaluator().budgets.first?.webhookKeychainRef, old)
        secrets.fail = false
        try evaluator.save(b, webhook: .replace("https://example.com/new"))
        XCTAssertNil(secrets.values[old])
        evaluator.activate(base.appendingPathComponent("personal"))
        XCTAssertTrue(evaluator.budgets.isEmpty)
        await evaluator.evaluate([entry(10)], directory: directory, now: now)
        XCTAssertFalse(evaluator.ready)
        evaluator.activate(directory)
        try evaluator.remove(b.id)
        XCTAssertTrue(secrets.values.isEmpty)
        XCTAssertTrue(makeEvaluator().budgets.isEmpty)
    }

    func testAnomalyWebhookOncePerDayEvenAfterRelaunch() async throws {
        let evaluator = makeEvaluator()
        try evaluator.setAnomalyWebhook(.replace("https://example.com/anomaly"))
        let history = (1...10).map { entry(5, offset: Double(-86400 * $0)) }
        await evaluator.evaluate(history + [entry(7)], directory: directory, now: now)
        XCTAssertTrue(evaluator.lastEvents.isEmpty)
        let spike = history + [entry(40)]
        await evaluator.evaluate(spike, directory: directory, now: now)
        let event = try XCTUnwrap(evaluator.lastEvents.first)
        XCTAssertEqual(event.kind, .anomaly)
        for _ in 0..<100 where evaluator.deliveryStatus(event.id) != "Delivered" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(client.capturedURL?.path, "/anomaly")
        let restarted = makeEvaluator()
        await restarted.evaluate(spike, directory: directory, now: now)
        XCTAssertEqual(restarted.lastEvents.count, 1)
        XCTAssertEqual(client.calls, 1)
        try restarted.setAnomalyWebhook(.remove)
        XCTAssertTrue(secrets.values.isEmpty)
        await restarted.evaluate(spike + [entry(100, offset: 86400)], directory: directory, now: now.addingTimeInterval(86400))
        XCTAssertEqual(restarted.lastEvents.count, 2)
        XCTAssertEqual(client.calls, 1)
    }

    func testWebhookDispatchFailureAndRetry() async throws {
        let evaluator = makeEvaluator()
        client.statusCode = 503
        try evaluator.save(Budget(label: "Budget", amountUSD: 10, window: .daily), webhook: .replace("https://example.com/test"))
        await evaluator.evaluate([entry(5)], directory: directory, now: now)
        XCTAssertNil(client.capturedURL)
        await evaluator.evaluate([entry(11)], directory: directory, now: now)
        let event = try XCTUnwrap(evaluator.lastEvents.last)
        for _ in 0..<100 where evaluator.deliveryStatus(event.id) != "Failed" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(evaluator.deliveryStatus(event.id), "Failed")
        XCTAssertEqual(client.capturedURL?.host, "example.com")
        client.statusCode = 204
        let restarted = makeEvaluator()
        XCTAssertEqual(restarted.deliveryStatus(event.id), "Failed")
        let ref = try XCTUnwrap(restarted.reference(for: event))
        await restarted.deliver(event, ref: ref)
        await restarted.deliver(event, ref: ref)
        XCTAssertEqual(makeEvaluator().deliveryStatus(event.id), "Delivered")
        XCTAssertEqual(client.calls, 2)
        await evaluator.evaluate([entry(12)], directory: directory, now: now)
        XCTAssertEqual(client.calls, 2)
    }

    func testCorruptFileIsPreservedAndFailedWriteRollsBackKeychain() async throws {
        let url = BudgetStore(directory: directory, base: base).url
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let evaluator = makeEvaluator()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let b = Budget(label: "test", amountUSD: 10, window: .daily)
        XCTAssertThrowsError(try evaluator.save(b, webhook: .replace("https://example.com/test")))
        XCTAssertTrue(secrets.values.isEmpty)
        try FileManager.default.removeItem(at: url)
        try Data("corrupt".utf8).write(to: url)
        XCTAssertThrowsError(try makeEvaluator().save(b))
        XCTAssertEqual(try Data(contentsOf: url), Data("corrupt".utf8))
    }

    func testAmountParsing() {
        XCTAssertEqual(Budget.amount(" 12,50 "), 12.5)
        XCTAssertEqual(Budget.amount("1.00"), 1)
        for bad in ["-1", "0", "1.005", "NaN", "Inf", "1,000.00"] { XCTAssertNil(Budget.amount(bad)) }
    }

    func testHardCapBlocksOnlyForLiveBreachAndPreservesOtherHooks() async throws {
        let evaluator = makeEvaluator()
        let hook = BudgetHook(directory: directory)
        let settings = directory.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing: NSDictionary = ["hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": "echo other"]]]]]]
        try JSONSerialization.data(withJSONObject: existing).write(to: settings)
        let b = Budget(label: "test", amountUSD: 5, window: .daily, hardCap: true)
        try evaluator.save(b)
        try hook.configure(enabled: true)
        let groups = ClaudeSettings(settings)?.values["hooks"] as? [String: [[String: Any]]]
        XCTAssertEqual(groups?["UserPromptSubmit"]?.count, 2)
        let today = Date()
        let current = entry(8, offset: today.timeIntervalSince(now) - 0.01)
        await evaluator.evaluate([current], directory: directory, now: today)
        XCTAssertTrue(try runHook().contains(#""decision":"block""#))
        try hook.update(until: today.addingTimeInterval(-1))
        XCTAssertEqual(try runHook(), "")
        await evaluator.evaluate([current], directory: directory, now: today)
        try evaluator.remove(b.id)
        XCTAssertEqual(try runHook(), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: hook.decisionURL.path))
        XCTAssertEqual(ClaudeSettings(settings)?.values as NSDictionary?, existing)
    }

    private func runHook() throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", BudgetHook.command]
        process.environment = ["CLAUDE_CONFIG_DIR": directory.path, "PATH": "/usr/bin:/bin:/opt/homebrew/bin"]
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}
