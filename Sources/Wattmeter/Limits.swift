import Foundation
import SwiftUI

// MARK: - Snapshot from statusline JSON

struct RateLimitsSnapshot: Decodable, Equatable {
    struct Bucket: Decodable, Equatable {
        let used_percentage: Double?
        let resets_at: Double?
    }
    struct Limits: Decodable, Equatable {
        let five_hour: Bucket?
        let seven_day: Bucket?
    }
    struct Ctx: Decodable, Equatable {
        let used_percentage: Double?
    }
    let rate_limits: Limits?
    let context_window: Ctx?

    func valid(at now: Date) -> Self {
        func usable(_ bucket: Bucket?) -> Bucket? {
            guard let pct = bucket?.used_percentage, (0...100).contains(pct) else { return nil }
            if let reset = bucket?.resets_at, reset <= now.timeIntervalSince1970 || reset > Date.distantFuture.timeIntervalSince1970 {
                return nil
            }
            return bucket
        }
        let ctx = context_window?.used_percentage.flatMap { (0...100).contains($0) ? Ctx(used_percentage: $0) : nil }
        return Self(rate_limits: Limits(five_hour: usable(rate_limits?.five_hour),
                                       seven_day: usable(rate_limits?.seven_day)), context_window: ctx)
    }
}

enum LimitKind: String, CaseIterable, Identifiable {
    case fiveHour
    case weekly
    var id: String { rawValue }

    var title: String {
        switch self {
        case .fiveHour: return "5-hour"
        case .weekly:   return "Weekly (7d)"
        }
    }

    var icon: String {
        switch self {
        case .fiveHour: return "clock.fill"
        case .weekly:   return "calendar"
        }
    }
}

struct LiveLimit {
    let kind: LimitKind
    let percentage: Double   // 0-100
    let resetsAt: Date?

    var fraction: Double { min(1.0, max(0, percentage / 100.0)) }
    var exceeded: Bool { percentage >= 100 }
    var nearing: Bool { percentage >= 80 && !exceeded }
    let hasData: Bool

    func display(_ style: PercentStyle) -> String {
        hasData ? style.format(percentage) : "—"
    }
}

// MARK: - Store

enum PercentStyle: String, CaseIterable, Identifiable {
    case suffix   // "18%"
    case prefix   // "%18"
    var id: String { rawValue }
    var sample: String {
        switch self {
        case .suffix: return "18%"
        case .prefix: return "%18"
        }
    }
    var title: String {
        switch self {
        case .suffix: return "18% (suffix)"
        case .prefix: return "%18 (prefix)"
        }
    }
    func format(_ v: Double) -> String {
        let n = Int(v.rounded())
        switch self {
        case .suffix: return "\(n)%"
        case .prefix: return "%\(n)"
        }
    }
}

@MainActor
final class LimitsConfig: ObservableObject {
    @Published private(set) var snapshot: RateLimitsSnapshot?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var fileMissing: Bool = true
    @Published private(set) var installed = false
    private var settingsMtime: Date?
    private var lastMtime: Date?
    @Published private var directory: URL
    @Published var percentStyle: PercentStyle {
        didSet { UserDefaults.standard.set(percentStyle.rawValue, forKey: "limits.percentStyle") }
    }
    private var timer: Timer?

    var ratelimitsURL: URL { directory.appendingPathComponent("rate_limits.json") }
    var settingsURL: URL { directory.appendingPathComponent("settings.json") }

    init(directory: URL = Parser.defaultClaudeDir) {
        self.directory = directory
        let raw = UserDefaults.standard.string(forKey: "limits.percentStyle") ?? PercentStyle.prefix.rawValue
        self.percentStyle = PercentStyle(rawValue: raw) ?? .prefix
        load()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.load() }
        }
    }

    deinit { timer?.invalidate() }

    func switchDirectory(to newDirectory: URL) {
        guard directory != newDirectory else { return }
        directory = newDirectory
        settingsMtime = nil
        clearSnapshot()
        load()
    }

    private func clearSnapshot() {
        if snapshot != nil { snapshot = nil }
        if lastUpdated != nil { lastUpdated = nil }
        lastMtime = nil
    }

    func load() {
        let fm = FileManager.default
        let stamp = (try? fm.attributesOfItem(atPath: settingsURL.path))?[.modificationDate] as? Date
        if settingsMtime != stamp || (stamp == nil && installed) {
            settingsMtime = stamp
            installed = StatusLineIntegration.installed(at: settingsURL)
        }
        let mtime = (try? fm.attributesOfItem(atPath: ratelimitsURL.path))?[.modificationDate] as? Date
        if fileMissing != (mtime == nil) { fileMissing = mtime == nil }
        guard installed, let mtime else { clearSnapshot(); return }
        if mtime == lastMtime {
            // A window can expire even when Claude is closed and the file never changes.
            if let snapshot {
                let valid = snapshot.valid(at: Date())
                if valid != snapshot { self.snapshot = valid }
            }
            return
        }
        guard let data = try? Data(contentsOf: ratelimitsURL),
              let decoded = try? JSONDecoder().decode(RateLimitsSnapshot.self, from: data)
        else { clearSnapshot(); return }
        lastMtime = mtime
        lastUpdated = mtime
        let valid = decoded.valid(at: Date())
        if valid != snapshot { snapshot = valid }
    }

    var isConnected: Bool { LimitKind.allCases.contains { live($0).hasData } }

    func live(_ kind: LimitKind) -> LiveLimit {
        let bucket = kind == .fiveHour ? snapshot?.rate_limits?.five_hour : snapshot?.rate_limits?.seven_day
        return LiveLimit(kind: kind, percentage: bucket?.used_percentage ?? 0,
                         resetsAt: bucket?.resets_at.map { Date(timeIntervalSince1970: $0) },
                         hasData: bucket?.used_percentage != nil)
    }

    var contextPercentage: Double? { snapshot?.context_window?.used_percentage }

    enum InstallResult { case installed, alreadyInstalled, patchFailed }
    enum RemoveResult { case removed, notInstalled, settingsMissing, patchFailed }

    @discardableResult
    func installStatusLineIntegration() -> InstallResult {
        let result = StatusLineIntegration.install(at: settingsURL)
        settingsMtime = nil
        load()
        return result
    }

    @discardableResult
    func removeStatusLineIntegration() -> RemoveResult {
        let result = StatusLineIntegration.remove(at: settingsURL)
        settingsMtime = nil
        load()
        return result
    }

    // MARK: - F2 Tool attribution hook integration

    enum HookInstallResult: Equatable { case installed, alreadyInstalled, scriptCopyFailed, patchFailed }
    enum HookRemoveResult: Equatable { case removed, notInstalled, settingsMissing, patchFailed }

    private var hookWrapperURL: URL { directory.appendingPathComponent("wattmeter/log_tool.sh") }

    @discardableResult
    func installToolHooks(bundledScriptURL: URL? = nil) -> HookInstallResult {
        let wrapper = hookWrapperURL
        let source = bundledScriptURL ?? Self.defaultBundledScriptURL()
        // 1. Copy wrapper script.
        if !Self.copyHookWrapper(from: source, to: wrapper) {
            return .scriptCopyFailed
        }
        // 2. Merge into settings.json.
        return Self.mergeToolHooks(settingsURL: settingsURL, wrapperPath: wrapper.path)
    }

    /// Remove ALL hook entries whose `command` matches our wrapper and phase.
    /// Does not delete the wrapper script itself (cheap, harmless to leave on disk).
    @discardableResult
    func removeToolHooks() -> HookRemoveResult {
        Self.filterToolHooks(settingsURL: settingsURL, markerPrefix: hookWrapperURL.path)
    }

    // MARK: - Hook install/remove implementation (static so it's unit-testable)

    nonisolated static func defaultBundledScriptURL() -> URL? {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.url(forResource: "log_tool", withExtension: "sh")
        }
        return Bundle.module.url(forResource: "log_tool", withExtension: "sh")
    }

    nonisolated static func copyHookWrapper(from source: URL?, to dest: URL) -> Bool {
        let fm = FileManager.default
        let dir = dest.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        guard let source, let data = try? Data(contentsOf: source) else { return false }
        do {
            try data.write(to: dest, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
            return true
        } catch {
            return false
        }
    }

    nonisolated private static func hookCommand(_ path: String, phase: String) -> String {
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return (path.range(of: "^[a-zA-Z0-9_./-]+$", options: .regularExpression) == nil ? quoted : path) + " " + phase
    }

    nonisolated private static func owns(_ command: String, path: String) -> Bool {
        ["pre", "post"].contains { command == hookCommand(path, phase: $0) || command == path + " " + $0 }
    }

    /// Merge our PreToolUse + PostToolUse entries into `settings.json` at `settingsURL`.
    /// Atomic write. Preserves all unrelated keys and all third-party hook entries.
    nonisolated static func mergeToolHooks(settingsURL: URL, wrapperPath: String) -> HookInstallResult {
        guard var settings = ClaudeSettings(settingsURL),
              settings.values["hooks"] == nil || settings.values["hooks"] is [String: Any] else { return .patchFailed }
        var hooks = settings.values["hooks"] as? [String: Any] ?? [:]
        // Build our group entry (matcher: "*", hooks: [{type:"command", command:"<wrapper> <phase>"}])
        func ourEntry(phase: String) -> [String: Any] {
            return [
                "matcher": "*",
                "hooks": [[
                    "type": "command",
                    "command": hookCommand(wrapperPath, phase: phase)
                ] as [String: Any]]
            ]
        }

        var changed = false
        for (key, phase) in [("PreToolUse", "pre"), ("PostToolUse", "post")] {
            guard hooks[key] == nil || hooks[key] is [Any] else { return .patchFailed }
            var arr = hooks[key] as? [Any] ?? []
            let alreadyHasOurs = arr.contains { item in
                guard let dict = item as? [String: Any],
                      let inner = dict["hooks"] as? [Any] else { return false }
                return inner.contains { h in
                    guard let hd = h as? [String: Any],
                          let cmd = hd["command"] as? String else { return false }
                    return owns(cmd, path: wrapperPath)
                }
            }
            if !alreadyHasOurs {
                arr.append(ourEntry(phase: phase))
                hooks[key] = arr
                changed = true
            }
        }

        if !changed {
            return .alreadyInstalled
        }
        settings.values["hooks"] = hooks
        return settings.save() ? .installed : .patchFailed
    }

    /// Remove all hook entries whose inner command matches our wrapper and phase.
    /// If after filtering an outer entry has no remaining inner hooks, the outer entry itself
    /// is dropped. Removes empty arrays (and the `hooks` key if it becomes empty).
    nonisolated static func filterToolHooks(settingsURL: URL, markerPrefix: String) -> HookRemoveResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: settingsURL.path) else { return .settingsMissing }
        guard var settings = ClaudeSettings(settingsURL) else { return .patchFailed }
        guard var hooks = settings.values["hooks"] as? [String: Any] else { return .notInstalled }

        var changed = false
        for key in ["PreToolUse", "PostToolUse"] {
            guard let arr = hooks[key] as? [Any] else { continue }
            var filtered: [Any] = []
            filtered.reserveCapacity(arr.count)
            for item in arr {
                guard let dict = item as? [String: Any] else {
                    filtered.append(item)
                    continue
                }
                if let inner = dict["hooks"] as? [Any] {
                    let keptInner = inner.filter { h in
                        guard let hd = h as? [String: Any],
                              let cmd = hd["command"] as? String else { return true }
                        return !owns(cmd, path: markerPrefix)
                    }
                    if keptInner.count == inner.count {
                        filtered.append(item)
                    } else if !keptInner.isEmpty {
                        var copy = dict
                        copy["hooks"] = keptInner
                        filtered.append(copy)
                        changed = true
                    } else {
                        // entirely ours — drop
                        changed = true
                    }
                } else {
                    filtered.append(item)
                }
            }
            if filtered.isEmpty {
                hooks.removeValue(forKey: key)
                if !arr.isEmpty { changed = true }
            } else {
                hooks[key] = filtered
            }
        }

        if !changed { return .notInstalled }
        if hooks.isEmpty {
            settings.values.removeValue(forKey: "hooks")
        } else {
            settings.values["hooks"] = hooks
        }

        return settings.save() ? .removed : .patchFailed
    }
}
