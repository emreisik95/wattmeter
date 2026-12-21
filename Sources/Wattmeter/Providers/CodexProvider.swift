import Foundation

/// Parses Codex CLI session JSONL files in `~/.codex/sessions/`.
///
/// Codex writes one event per line. The relevant events are:
///   - `turn_context` → payload.model carries the model id for the *next* turn(s).
///   - `event_msg` with payload.type == "token_count" → payload.info.last_token_usage
///     contains input/cached/output/total token counts.
///
/// Strategy per file:
///   1. Walk lines in order, tracking the last seen model from `turn_context`.
///   2. On each `token_count` event whose `last_token_usage` is non-null,
///      synthesize a `UsageEntry` priced via `Pricing.cost(usage:model:)`.
///   3. Entry id derives from session uuid + line index to dedupe across reparses.
///
/// Unknown model ids → `Pricing.cost` returns 0 (the existing fallback).
struct CodexProvider: UsageProvider {
    let id: String = ProviderID.codex
    let displayName: String = "Codex"
    var isEnabled: Bool = true

    /// Optional override for the sessions directory; defaults to `~/.codex/sessions`.
    var sessionsDirOverride: URL?
    var cache = TranscriptCache()

    init(sessionsDirOverride: URL? = nil, isEnabled: Bool = true) {
        self.sessionsDirOverride = sessionsDirOverride
        self.isEnabled = isEnabled
    }

    static var defaultSessionsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions")
    }

    func fetch() async -> [UsageEntry] {
        let dir = sessionsDirOverride ?? Self.defaultSessionsDir
        return await Task.detached(priority: .utility) { () -> [UsageEntry] in
            Self.loadAllEntries(sessionsDir: dir, cache: cache)
        }.value
    }

    // MARK: - Parsing

    static func loadAllEntries(sessionsDir: URL, cache: TranscriptCache = TranscriptCache()) -> [UsageEntry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsDir.path) else { return [] }
        guard let enumerator = fm.enumerator(
            at: sessionsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var out: [UsageEntry] = []
        var live = Set<URL>()
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            // Skip Codex's `index/by-dir/*.jsonl` shortcut files — those are
            // aggregated pointers, not rollouts.
            if url.path.contains("/sessions/index/") { continue }
            if Task.isCancelled { return [] }
            guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  info.isRegularFile == true, let modified = info.contentModificationDate,
                  let bytes = info.fileSize else { continue }
            live.insert(url)
            let entries = cache.entries(at: url, modified: modified, bytes: bytes) {
                try? parseRollout(fileURL: url) { visit in try JSONLines.read(url, visit: visit) }
            }
            out.append(contentsOf: entries)
        }
        cache.retain(live)
        return out
    }

    /// Parse one rollout file. Visible for testing.
    static func parseRollout(data: Data, fileURL: URL) -> [UsageEntry] {
        parseRollout(fileURL: fileURL) { visit in
            for line in data.split(separator: 0x0A) { visit(line) }
        }
    }

    private static let markers = ["session_meta", "turn_context", "token_count"].map { Data($0.utf8) }

    private static func parseRollout(fileURL: URL, read: ((Data) -> Void) throws -> Void) rethrows -> [UsageEntry] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()
        isoFallback.formatOptions = [.withInternetDateTime]
        let decoder = JSONDecoder()

        var currentModel: String = "unknown"
        var sessionId: String = fileURL.deletingPathExtension().lastPathComponent
        let projectFallback = "codex"
        var projectName: String = projectFallback
        var entries: [UsageEntry] = []
        var lineIdx = 0

        var previousTotal: CodexTokenUsage?
        try read { chunk in
            lineIdx += 1
            guard markers.contains(where: { chunk.range(of: $0) != nil }),
                  let event = try? decoder.decode(CodexEvent.self, from: chunk) else { return }

            // session_meta sets the session id + cwd
            if event.type == "session_meta", let payload = event.payload {
                if let id = payload.id { sessionId = id }
                if let cwd = payload.cwd, !cwd.isEmpty {
                    projectName = URL(fileURLWithPath: cwd).lastPathComponent
                }
                return
            }

            // turn_context updates the active model
            if event.type == "turn_context", let payload = event.payload {
                if let m = payload.model, !m.isEmpty { currentModel = m }
                if let cwd = payload.cwd, !cwd.isEmpty {
                    projectName = URL(fileURLWithPath: cwd).lastPathComponent
                }
                return
            }

            // event_msg with payload.type == "token_count"
            if event.type == "event_msg",
               let payload = event.payload,
               payload.type == "token_count",
               let info = payload.info,
               let last = info.last_token_usage {
                guard let ts = event.timestamp, let date = iso.date(from: ts) ?? isoFallback.date(from: ts) else { return }
                // A quota/status refresh can repeat the last turn unchanged.
                if let total = info.total_token_usage, total != CodexTokenUsage.empty {
                    guard total != previousTotal else { return }
                    previousTotal = total
                } else {
                    previousTotal = nil
                }
                // Codex reports cached tokens as a subset of input.
                let input = max(0, last.input_tokens ?? 0)
                let cached = min(input, max(0, last.cached_input_tokens ?? 0))
                let inputTokens = input - cached
                let outputTokens = max(0, last.output_tokens ?? 0)
                guard input > 0 || outputTokens > 0 else { return }

                // Reconstruct a TranscriptUsage so we can reuse Pricing.cost().
                // Codex's `cached_input_tokens` are read-from-cache style; we map
                // them to cache_read_input_tokens, which Pricing treats as cheap.
                let pricingUsage = TranscriptUsage(
                    input_tokens: inputTokens,
                    output_tokens: outputTokens,
                    cache_creation_input_tokens: nil,
                    cache_read_input_tokens: cached,
                    cache_creation: nil
                )
                let cost = Pricing.cost(usage: pricingUsage, model: currentModel)

                let entry = UsageEntry(
                    id: "codex|\(sessionId)|\(lineIdx)",
                    timestamp: date,
                    model: currentModel,
                    project: projectName,
                    sessionId: sessionId,
                    inputTokens: inputTokens,
                    outputTokens: outputTokens,
                    cacheWrite5m: 0,
                    cacheWrite1h: 0,
                    cacheRead: cached,
                    cost: cost,
                    provider: ProviderID.codex
                )
                entries.append(entry)
            }
        }
        return entries
    }
}

// MARK: - Codex event schema (only the fields we need)

private struct CodexEvent: Decodable {
    let timestamp: String?
    let type: String?
    let payload: CodexPayload?
}

private struct CodexPayload: Decodable {
    // session_meta
    let id: String?
    let cwd: String?
    // turn_context
    let model: String?
    // event_msg
    let type: String?
    let info: CodexInfo?
}

private struct CodexInfo: Decodable {
    let last_token_usage: CodexTokenUsage?
    let total_token_usage: CodexTokenUsage?
}

private struct CodexTokenUsage: Decodable, Equatable {
    static let empty = Self(input_tokens: nil, cached_input_tokens: nil, output_tokens: nil, reasoning_output_tokens: nil, total_tokens: nil)
    let input_tokens: Int?
    let cached_input_tokens: Int?
    let output_tokens: Int?
    let reasoning_output_tokens: Int?
    let total_tokens: Int?
}
