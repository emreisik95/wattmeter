import Foundation
import SwiftUI

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var entries: [UsageEntry] = []
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var directory: URL?

    var budgetEvaluator: BudgetEvaluator?
    var refreshInterval: () -> TimeInterval = { 60 }

    private let claudeCache: TranscriptCache
    private let codexCache: TranscriptCache
    private var scan: Task<[UsageEntry], Never>?
    private var generation = 0
    private let widgetURL: URL?

    init(cacheDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Wattmeter/transcripts-v3"), widgetURL: URL? = nil) {
        claudeCache = TranscriptCache(directory: cacheDirectory?.appendingPathComponent("claude"))
        codexCache = TranscriptCache(directory: cacheDirectory?.appendingPathComponent("codex"))
        self.widgetURL = widgetURL
    }

    func refresh() async {
        await refresh(directory: ProfileManager.shared.activeClaudeDir)
    }

    /// Always rebuild from the current file list. A previous scan may finish
    /// after a profile switch, but its results must never reach the new view.
    func refresh(directory dir: URL) async {
        if directory != dir {
            budgetEvaluator?.activate(dir)
            scan?.cancel()
            entries = []
            lastRefresh = nil
            directory = dir
        } else if isLoading { return }
        generation += 1
        let token = generation
        isLoading = true
        let showProgress = entries.isEmpty
        let task = Task.detached(priority: .utility) { [claudeCache, codexCache, weak self] in
            async let secondary = Self.secondaryEntries(for: dir, cache: codexCache)
            var claude: [UsageEntry] = []
            var lastPreview = Date()
            Parser.loadAllEntriesStreaming(claudeDir: dir, cache: claudeCache) { batch in
                claude.append(contentsOf: batch)
                if showProgress && Date().timeIntervalSince(lastPreview) > 1 {
                    let preview = claude.sorted { $0.timestamp < $1.timestamp }
                    Task { @MainActor [weak self] in
                        if let self, self.generation == token, self.isLoading { self.entries = preview }
                    }
                    lastPreview = Date()
                }
            }
            let other = await secondary
            return Pricing.repriced(ProviderMerge.merge([claude, other]))
        }
        scan = task
        let result = await task.value
        guard generation == token else { return }
        scan = nil
        entries = result
        lastRefresh = Date()
        isLoading = false
        await budgetEvaluator?.evaluate(result, directory: dir, interval: refreshInterval())
        guard generation == token else { return }
        let target = widgetURL ?? WidgetSnapshotWriter.defaultURL
        await withCheckedContinuation { completion in
            Self.widgetQueue.async {
                _ = try? WidgetSnapshotWriter.write(from: result, to: target)
                completion.resume()
            }
        }
    }

    private static let widgetQueue = DispatchQueue(label: "Wattmeter.widget", qos: .utility)

    // Codex is a separate data source, not a Claude profile. Do not include
    // personal Codex activity in a custom work profile.
    nonisolated private static func secondaryEntries(for dir: URL, cache: TranscriptCache) async -> [UsageEntry] {
        guard dir.standardizedFileURL.path == Parser.defaultClaudeDir.standardizedFileURL.path else { return [] }
        return CodexProvider.loadAllEntries(sessionsDir: CodexProvider.defaultSessionsDir, cache: cache)
    }
}
