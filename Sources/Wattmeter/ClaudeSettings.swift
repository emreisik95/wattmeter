import Foundation

/// Only edit a valid settings object. Keep an exact backup, including for uninstall.
struct ClaudeSettings {
    let url: URL
    private let original: Data?
    var values: [String: Any]

    init?(_ url: URL) {
        self.url = url
        let fm = FileManager.default
        guard (try? fm.destinationOfSymbolicLink(atPath: url.path)) == nil else { return nil }
        if fm.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            original = data
            values = obj
        } else {
            original = nil
            values = [:]
        }
    }

    func save() -> Bool {
        let fm = FileManager.default
        do {
            let data = try JSONSerialization.data(withJSONObject: values,
                                                   options: [.prettyPrinted, .withoutEscapingSlashes])
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let original {
                guard try Data(contentsOf: url) == original else { return false }
                try fm.copyItem(at: url, to: url.appendingPathExtension("bak.\(UUID().uuidString)"))
            }
            let tmp = url.appendingPathExtension("tmp.\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { return false }
            if original == nil {
                try fm.moveItem(at: tmp, to: url)
            } else {
                _ = try fm.replaceItemAt(url, withItemAt: tmp, options: .usingNewMetadataOnly)
            }
            return true
        } catch {
            return false
        }
    }
}

enum StatusLineIntegration {
    // The first subshell forwards stdin byte-for-byte, including trailing newlines.
    // Only the existing command may produce terminal output. Never save the full payload.
    static let capture = #"""
    ( : wattmeter-v2
      input=$(cat; printf x)
      input=${input%x}
      (
        umask 077
        dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
        tmp=$(mktemp "$dir/.rate_limits.XXXXXX") || exit 0
        trap 'rm -f "$tmp"' EXIT
        printf %s "$input" | jq -ce '
          def bucket: if .used_percentage | type == "number" then {used_percentage,resets_at} else null end;
          {rate_limits:{five_hour:(.rate_limits.five_hour | bucket),seven_day:(.rate_limits.seven_day | bucket)},
           context_window:{used_percentage:.context_window.used_percentage}}
        ' > "$tmp" && mv -f "$tmp" "$dir/rate_limits.json"
      ) >/dev/null 2>&1
      printf %s "$input"
    )
    """#
    static let silent = capture + " > /dev/null"
    static let prefix = capture + " | (\n"
    static let suffix = "\n)"

    static let legacyTee = #"mkdir -p "$HOME/.claude" >/dev/null 2>&1; printf %s "$input" > "$HOME/.claude/rate_limits.json"; "#
    static let legacyDefault: String =
        #"input=$(cat); "# + legacyTee +
        #"five=$(echo "$input" | jq -r '.rate_limits.five_hour.used_percentage // empty'); week=$(echo "$input" | jq -r '.rate_limits.seven_day.used_percentage // empty'); ctx=$(echo "$input" | jq -r '.context_window.used_percentage // empty'); out=""; [ -n "$five" ] && out="5h:$(printf '%.0f' "$five")%"; [ -n "$week" ] && out="${out:+$out }7d:$(printf '%.0f' "$week")%"; [ -n "$ctx" ] && out="${out:+$out }ctx:$(printf '%.0f' "$ctx")%"; echo "$out""#

    static func isInstalled(_ command: String) -> Bool {
        command == silent || (command.hasPrefix(prefix) && command.hasSuffix(suffix))
            || command.hasPrefix("input=$(cat); " + legacyTee)
    }

    static func installed(at url: URL) -> Bool {
        guard let line = ClaudeSettings(url)?.values["statusLine"] as? [String: Any],
              let command = line["command"] as? String else { return false }
        return isInstalled(command)
    }

    // v1 injected the tee after input=$(cat), or prepended both to a custom command.
    // Keep the input variable for commands that actually use it.
    private static func originalCommand(_ command: String) -> String? {
        if command == silent || command == legacyDefault { return nil }
        if command.hasPrefix(prefix), command.hasSuffix(suffix) {
            return String(command.dropFirst(prefix.count).dropLast(suffix.count))
        }
        let legacyPrefix = "input=$(cat); " + legacyTee
        if command.hasPrefix(legacyPrefix) {
            let rest = String(command.dropFirst(legacyPrefix.count))
            return rest.contains("$input") || rest.contains("${input}") ? "input=$(cat); " + rest : rest
        }
        return command
    }

    static func install(at url: URL) -> LimitsConfig.InstallResult {
        guard var settings = ClaudeSettings(url) else { return .patchFailed }
        var line: [String: Any] = ["type": "command"]
        if let existing = settings.values["statusLine"] {
            guard let dict = existing as? [String: Any],
                  dict["type"] == nil || dict["type"] as? String == "command",
                  let cmd = dict["command"] as? String, !cmd.isEmpty else { return .patchFailed }
            if cmd == silent || (cmd.hasPrefix(prefix) && cmd.hasSuffix(suffix)) { return .alreadyInstalled }
            // Never double-wrap an edited or unrecognized integration.
            if !isInstalled(cmd) && (cmd.contains("wattmeter-v2") || cmd.contains("rate_limits.json")) {
                return .patchFailed
            }
            line = dict
        }
        let previous = (line["command"] as? String).flatMap(originalCommand)
        line["command"] = previous.map { prefix + $0 + suffix } ?? silent
        settings.values["statusLine"] = line
        return settings.save() ? .installed : .patchFailed
    }

    static func remove(at url: URL) -> LimitsConfig.RemoveResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .settingsMissing }
        guard var settings = ClaudeSettings(url) else { return .patchFailed }
        guard var line = settings.values["statusLine"] as? [String: Any],
              let cmd = line["command"] as? String, isInstalled(cmd) else { return .notInstalled }
        if let original = originalCommand(cmd) {
            line["command"] = original
            settings.values["statusLine"] = line
        } else {
            settings.values.removeValue(forKey: "statusLine")
        }
        return settings.save() ? .removed : .patchFailed
    }
}
