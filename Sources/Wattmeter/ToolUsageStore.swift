import Foundation

@MainActor
extension ToolUsageStore {
    func refreshFromLog() async {
        let dir = ProfileManager.shared.activeClaudeDir
        let url = dir.appendingPathComponent("wattmeter_tools.jsonl")
        let maps = await Task.detached(priority: .utility) {
            Self.aggregate(records: ToolUsageParser.loadAll(url: url))
        }.value
        guard dir == ProfileManager.shared.activeClaudeDir else { return }
        setStats(perTool: maps.perTool, perFile: maps.perFile)
        lastRefresh = Date()
    }

    nonisolated static func aggregate(records: [ToolUsageRecord]) -> (perTool: [String: ToolStat], perFile: [String: ToolStat]) {
        var toolCounts: [String: Int] = [:]
        var fileCounts: [String: Int] = [:]
        var seen = Set<String>()
        var unmatched: [String: Int] = [:]
        for r in records where r.phase == "pre" || r.phase == "post" {
            if let id = r.invocation, !id.isEmpty {
                guard seen.insert(id).inserted else { continue }
            } else {
                // Legacy hooks did not retain the invocation ID.
                let key = r.tool + "|" + (r.filePath ?? "")
                if r.phase == "pre" {
                    unmatched[key, default: 0] += 1
                } else if unmatched[key, default: 0] > 0 {
                    unmatched[key, default: 0] -= 1
                    continue
                }
            }
            toolCounts[r.tool, default: 0] += 1
            if let fp = r.filePath, !fp.isEmpty { fileCounts[fp, default: 0] += 1 }
        }
        let perTool = toolCounts.mapValues { ToolStat(count: $0, tokens: 0) }
        let perFile = fileCounts.mapValues { ToolStat(count: $0, tokens: 0) }
        return (perTool, perFile)
    }
}
