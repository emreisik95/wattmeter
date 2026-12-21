import Foundation

/// Explicit opt-in only. No startup, tool or status-line hooks. The prompt
/// itself is never read. A missing, invalid or stale decision allows the prompt.
struct BudgetHook {
    let directory: URL
    private var settingsURL: URL { directory.appendingPathComponent("settings.json") }
    var decisionURL: URL { directory.appendingPathComponent("wattmeter_budget.json") }

    static let command = #"""
    ( : wattmeter-budget-v1
      state="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/wattmeter_budget.json"
      if [ -r "$state" ] && jq -e '.breached == true and (.expires | type == "number") and .expires > now' "$state" >/dev/null 2>&1; then
        printf '%s\n' '{"decision":"block","reason":"Wattmeter spending cap reached. Review Budgets in Wattmeter to change or remove the cap.","hookSpecificOutput":{"hookEventName":"UserPromptSubmit","suppressOriginalPrompt":true}}'
      fi
    )
    """#

    func configure(enabled: Bool) throws {
        guard var settings = ClaudeSettings(settingsURL),
              settings.values["hooks"] == nil || settings.values["hooks"] is [String: Any] else { throw BudgetError.hook }
        var hooks = settings.values["hooks"] as? [String: Any] ?? [:]
        let event = "UserPromptSubmit"
        guard hooks[event] == nil || hooks[event] is [[String: Any]] else { throw BudgetError.hook }
        var groups = hooks[event] as? [[String: Any]] ?? []
        func owned(_ item: [String: Any]) -> Bool {
            item["type"] as? String == "command" && item["command"] as? String == Self.command
        }
        let installed = groups.contains { group in
            (group["hooks"] as? [[String: Any]])?.contains(where: owned) == true
        }
        guard enabled != installed else { return }
        if enabled {
            groups.append(["hooks": [["type": "command", "command": Self.command, "timeout": 2]]])
        } else {
            groups = groups.compactMap { group in
                guard let items = group["hooks"] as? [[String: Any]], items.contains(where: owned) else { return group }
                let keep = items.filter { !owned($0) }
                guard !keep.isEmpty else { return nil }
                var copy = group
                copy["hooks"] = keep
                return copy
            }
        }
        hooks[event] = groups.isEmpty ? nil : groups
        settings.values["hooks"] = hooks.isEmpty ? nil : hooks
        guard settings.save() else { throw BudgetError.hook }
    }

    func update(until expiry: Date?) throws {
        guard let expiry else {
            if FileManager.default.fileExists(atPath: decisionURL.path) {
                try FileManager.default.removeItem(at: decisionURL)
            }
            return
        }
        let object: [String: Any] = ["breached": true, "expires": expiry.timeIntervalSince1970]
        try JSONSerialization.data(withJSONObject: object).write(to: decisionURL, options: .atomic)
    }
}
