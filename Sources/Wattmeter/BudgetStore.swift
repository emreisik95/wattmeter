import Foundation
import CryptoKit

struct BudgetDocument: Codable, Equatable {
    struct Checkpoint: Codable, Equatable {
        let start: Date
        let level: Int
    }

    // Save the original payload for manual retries. Never redirect an old
    // alert to a replacement endpoint, even if its budget has been edited.
    struct Delivery: Codable, Equatable {
        let ref: String
        let payload: WebhookPayload
        var status: Status
        enum Status: String, Codable { case pending, failed, delivered }
    }
    var deliveries: [String: Delivery] = [:]
    var budgets: [Budget] = []
    var checkpoints: [String: Checkpoint] = [:]
    var events: [BudgetEvent] = []
    var anomalyDay: Date?
    var anomalyWebhookRef: String?

    var references: Set<String> {
        Set(budgets.compactMap(\.webhookKeychainRef) + [anomalyWebhookRef].compactMap { $0 })
    }
}

enum BudgetError: String, LocalizedError {
    case unreadable = "Could not read budgets. The original file has been preserved."
    case invalid = "Enter a name and a positive, finite USD amount."
    case save = "Could not save the budget file. Check available space and permissions."
    case keychain = "Could not save the webhook in Keychain. No changes were saved."
    case endpoint = "Enter a valid HTTPS webhook URL without embedded credentials."
    case hook = "Could not update the Claude prompt hook. Check settings.json and its permissions."
    case stale = "The active profile changed. Reopen the editor."
    var errorDescription: String? { rawValue }
}

struct BudgetStore {
    let url: URL

    init(directory: URL, base: URL? = nil) {
        let root = base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Wattmeter")
        let path = directory.standardizedFileURL.path
        if path == Parser.defaultClaudeDir.standardizedFileURL.path {
            url = root.appendingPathComponent("budgets.plist")
        } else {
            let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            url = root.appendingPathComponent("budgets-\(key).plist")
        }
    }

    func load() throws -> BudgetDocument {
        guard FileManager.default.fileExists(atPath: url.path) else { return BudgetDocument() }
        let data = try Data(contentsOf: url)
        let decoder = PropertyListDecoder()
        let document: BudgetDocument
        if let current = try? decoder.decode(BudgetDocument.self, from: data) {
            document = current
        } else {
            document = BudgetDocument(budgets: try decoder.decode([Budget].self, from: data))
        }
        guard Set(document.budgets.map(\.id)).count == document.budgets.count,
              document.budgets.allSatisfy({ $0.amountUSD.isFinite && $0.amountUSD > 0 &&
                  (!$0.hardCap || ($0.model == nil && $0.project == nil)) })
        else { throw BudgetError.unreadable }
        return document
    }

    func save(_ document: BudgetDocument) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListEncoder().encode(document).write(to: url, options: .atomic)
        } catch { throw BudgetError.save }
    }
}

protocol WebhookSecrets {
    func save(_ url: String, ref: String) throws
    func load(ref: String) -> String?
    func delete(ref: String) -> Bool
}

struct SystemWebhookSecrets: WebhookSecrets {
    func save(_ url: String, ref: String) throws { try KeychainWebhookStore.save(url, ref: ref) }
    func load(ref: String) -> String? { KeychainWebhookStore.load(ref: ref) }
    func delete(ref: String) -> Bool { KeychainWebhookStore.delete(ref: ref) }
}
