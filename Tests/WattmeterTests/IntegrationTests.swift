import XCTest
@testable import Wattmeter

final class IntegrationTests: XCTestCase {
    private var root: URL!
    private var settings: URL { root.appendingPathComponent("settings.json") }
    private var snapshot: URL { root.appendingPathComponent("rate_limits.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Wattmeter test '\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func command() throws -> String {
        let line = try XCTUnwrap(ClaudeSettings(settings)?.values["statusLine"] as? [String: Any])
        return try XCTUnwrap(line["command"] as? String)
    }

    private func shell(_ command: String, _ input: String) throws -> String {
        let task = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", command]
        task.environment = ["HOME": root.path, "CLAUDE_CONFIG_DIR": root.path, "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"]
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = stderr
        try task.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
        XCTAssertEqual(stderr.fileHandleForReading.readDataToEndOfFile(), Data())
        return String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func testDefaultIsSilentAndWritesOnlyUsage() throws {
        XCTAssertEqual(StatusLineIntegration.install(at: settings), .installed)
        XCTAssertEqual(StatusLineIntegration.install(at: settings), .alreadyInstalled)
        let input = #"{"session_id":"private","rate_limits":{"five_hour":{"used_percentage":85,"resets_at":1999999999}},"context_window":{"used_percentage":70,"extra":"private"}}"#
        XCTAssertEqual(try shell(command(), input), "")
        let written = try Data(contentsOf: snapshot)
        XCTAssertFalse(String(decoding: written, as: UTF8.self).contains("private"))
        let data = try JSONDecoder().decode(RateLimitsSnapshot.self, from: written)
        XCTAssertEqual(data.rate_limits?.five_hour?.used_percentage, 85)
        XCTAssertEqual(data.context_window?.used_percentage, 70)
        XCTAssertEqual(try shell(command(), "{broken"), "")
        XCTAssertEqual(try Data(contentsOf: snapshot), written)
        XCTAssertEqual(StatusLineIntegration.remove(at: settings), .removed)
        XCTAssertNil(ClaudeSettings(settings)?.values["statusLine"])
    }

    func testCustomCommandKeepsInputAndRoundTripsUnrelatedSettings() throws {
        let original: NSDictionary = [
            "statusLine": ["type": "command", "command": "cat; printf done # comment", "padding": 3],
            "hooks": ["Stop": [["command": "input=$(cat); echo ok"]]]
        ]
        try JSONSerialization.data(withJSONObject: original).write(to: settings)
        XCTAssertEqual(StatusLineIntegration.install(at: settings), .installed)
        let input = "{\"cwd\":\"/some folder\"}\n\n"
        XCTAssertEqual(try shell(command(), input), input + "done")
        XCTAssertEqual(StatusLineIntegration.remove(at: settings), .removed)
        XCTAssertEqual(ClaudeSettings(settings)?.values as NSDictionary?, original)
    }

    func testLegacyDefaultUpgradesSilentlyAndRemovesCleanly() throws {
        for upgrade in [false, true] {
            let old = ["statusLine": ["type": "command", "command": StatusLineIntegration.legacyDefault]]
            try JSONSerialization.data(withJSONObject: old).write(to: settings)
            if upgrade {
                XCTAssertEqual(StatusLineIntegration.install(at: settings), .installed)
                XCTAssertEqual(try shell(command(), #"{"context_window":{"used_percentage":80}}"#), "")
            }
            XCTAssertEqual(StatusLineIntegration.remove(at: settings), .removed)
            XCTAssertNil(ClaudeSettings(settings)?.values["statusLine"])
        }
    }

    func testMalformedSettingsAreNeverReplaced() throws {
        let bad = Data("{broken".utf8)
        try bad.write(to: settings)
        XCTAssertEqual(StatusLineIntegration.install(at: settings), .patchFailed)
        XCTAssertEqual(LimitsConfig.mergeToolHooks(settingsURL: settings, wrapperPath: "/tmp/test"), .patchFailed)
        XCTAssertEqual(try Data(contentsOf: settings), bad)
    }

    @MainActor func testWindowExpiryZeroMissingAndUninstall() throws {
        let config = LimitsConfig(directory: root)
        XCTAssertEqual(config.installStatusLineIntegration(), .installed)
        let input = #"{"rate_limits":{"five_hour":{"used_percentage":100,"resets_at":1},"seven_day":{"used_percentage":0}}}"#
        try Data(input.utf8).write(to: snapshot)
        config.load()
        XCTAssertTrue(config.isConnected)
        XCTAssertFalse(config.live(.fiveHour).hasData)
        XCTAssertTrue(config.live(.weekly).hasData)
        XCTAssertEqual(config.live(.weekly).percentage, 0)
        try FileManager.default.removeItem(at: snapshot)
        config.load()
        XCTAssertFalse(config.isConnected)
        XCTAssertNil(config.lastUpdated)
        try Data(input.utf8).write(to: snapshot)
        config.load()
        XCTAssertTrue(config.isConnected)
        XCTAssertEqual(config.removeStatusLineIntegration(), .removed)
        XCTAssertFalse(config.isConnected)
        XCTAssertNil(config.snapshot)
    }

    @MainActor func testToolHooksQuotePathsAndNeverLogContent() throws {
        let config = LimitsConfig(directory: root)
        XCTAssertEqual(config.installToolHooks(), .installed)
        let hooks = try XCTUnwrap(ClaudeSettings(settings)?.values["hooks"] as? [String: [[String: Any]]])
        for key in ["PreToolUse", "PostToolUse"] {
            let entries = try XCTUnwrap(hooks[key]?.first?["hooks"] as? [[String: String]])
            let command = try XCTUnwrap(entries.first?["command"])
            let event = #"{"tool_name":"Edit","tool_use_id":"1","tool_input":{"file_path":"a.swift","content":"secret"},"tool_response":"secret"}"#
            XCTAssertEqual(try shell(command, event), "")
        }
        let url = root.appendingPathComponent("wattmeter_tools.jsonl")
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("secret"))
        let records = ToolUsageParser.loadAll(url: url)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(ToolUsageStore.aggregate(records: records).perFile["a.swift"]?.count, 1)
        XCTAssertEqual(config.removeToolHooks(), .removed)
    }

    func testThresholdsIgnoreBaselineJitterAndWindowChanges() {
        var alerts = LimitThresholds()
        func sample(_ pct: Double, _ reset: Double = 1000) -> LiveLimit {
            LiveLimit(kind: .fiveHour, percentage: pct, resetsAt: Date(timeIntervalSince1970: reset), hasData: true)
        }
        XCTAssertNil(alerts.crossing(sample(83)))
        XCTAssertNil(alerts.crossing(sample(40)))
        XCTAssertNil(alerts.crossing(sample(83)))
        XCTAssertNil(alerts.crossing(sample(99.9)))
        XCTAssertEqual(alerts.crossing(sample(100)), 100)
        XCTAssertNil(alerts.crossing(sample(100)))
        XCTAssertNil(alerts.crossing(sample(12, 2000)))
        XCTAssertEqual(alerts.crossing(sample(88, 2000)), 80)
        XCTAssertNil(alerts.crossing(sample(95, 3000)))
    }
}
