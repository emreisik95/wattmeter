import Foundation

enum Parser {
    static var defaultClaudeDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    }

    private static let usageMarker = Data("\"usage\"".utf8)
    private static let assistantMarker = Data("\"assistant\"".utf8)

    static func loadAllEntriesStreaming(claudeDir: URL = Parser.defaultClaudeDir,
                                        cache: TranscriptCache = TranscriptCache(),
                                        onBatch: ([UsageEntry]) -> Void) {
        let projects = claudeDir.appendingPathComponent("projects")
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: projects, includingPropertiesForKeys: Array(keys),
                                                         options: [.skipsHiddenFiles]) else { return }
        var urls: [(URL, Date, Int)] = []
        for case let url as URL in files where url.pathExtension == "jsonl" {
            guard let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true,
                  let modified = info.contentModificationDate, let bytes = info.fileSize else { continue }
            urls.append((url, modified, bytes))
        }
        urls.sort { $0.1 > $1.1 }
        cache.retain(Set(urls.map { $0.0 }))
        SessionTitles.index(urls.map { $0.0 }, in: claudeDir)
        var seen = Set<String>()
        for (url, modified, bytes) in urls {
            if Task.isCancelled { return }
            let entries = cache.entries(at: url, modified: modified, bytes: bytes) {
                try? parse(url)
            }
            let batch = entries.filter { seen.insert($0.id).inserted }
            if !batch.isEmpty { onBatch(batch) }
        }
    }

    private static func parse(_ url: URL) throws -> [UsageEntry] {
        let projectFolder = url.deletingLastPathComponent().lastPathComponent
        let decoder = JSONDecoder()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallback = ISO8601DateFormatter()
        var entries: [UsageEntry] = []
        var indices: [String: Int] = [:]
        try JSONLines.read(url) { chunk in
            guard chunk.range(of: usageMarker) != nil, chunk.range(of: assistantMarker) != nil,
                  let line = try? decoder.decode(TranscriptLine.self, from: chunk),
                  line.type == "assistant", let msg = line.message, let usage = msg.usage,
                  let model = msg.model, let id = msg.id, !id.isEmpty,
                  let stamp = line.timestamp, let date = iso.date(from: stamp) ?? fallback.date(from: stamp)
            else { return }
            let key = "\(id)|\(line.requestId ?? "")"
            let entry = UsageEntry(
                id: key, timestamp: date, model: model,
                project: projectName(cwd: line.cwd, fallback: projectFolder),
                sessionId: line.sessionId ?? url.deletingPathExtension().lastPathComponent,
                inputTokens: usage.input_tokens ?? 0, outputTokens: usage.output_tokens ?? 0,
                cacheWrite5m: usage.cacheWrite5m, cacheWrite1h: usage.cacheWrite1h,
                cacheRead: usage.cache_read_input_tokens ?? 0,
                cost: Pricing.cost(usage: usage, model: model), provider: ProviderID.claude
            )
            // Streaming updates repeat the same message id with revised counts.
            if let i = indices[key] {
                if entries[i].timestamp <= date { entries[i] = entry }
            } else {
                indices[key] = entries.count
                entries.append(entry)
            }
        }
        return entries
    }

    static func loadAllEntries(claudeDir: URL = defaultClaudeDir) -> [UsageEntry] {
        var out: [UsageEntry] = []
        loadAllEntriesStreaming(claudeDir: claudeDir) { out.append(contentsOf: $0) }
        return out.sorted { $0.timestamp < $1.timestamp }
    }

    private static func projectName(cwd: String?, fallback: String) -> String {
        if let cwd, !cwd.isEmpty { return URL(fileURLWithPath: cwd).lastPathComponent }
        return fallback.split(separator: "-").last.map(String.init) ?? fallback
    }
}
