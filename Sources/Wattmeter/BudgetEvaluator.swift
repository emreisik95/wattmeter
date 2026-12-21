import Foundation

extension Budget {
    func matches(_ entry: UsageEntry) -> Bool {
        (project == nil || project == entry.project) && (model == nil || model == entry.model)
    }

    static func amount(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard value.range(of: #"^[0-9]+(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let number = Double(value), number.isFinite, number > 0 else { return nil }
        return number
    }
}

extension BudgetWindow {
    func start(at now: Date, calendar: Calendar) -> Date {
        switch self {
        case .daily: return calendar.startOfDay(for: now)
        case .weekly:
            var monday = calendar
            monday.firstWeekday = 2
            return monday.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        case .session: return now.addingTimeInterval(-5 * 3600)
        }
    }

    func reset(at now: Date, calendar: Calendar) -> Date? {
        guard self != .session else { return nil }
        return calendar.date(byAdding: .day, value: self == .daily ? 1 : 7, to: start(at: now, calendar: calendar))
    }
}

extension BudgetEvent.Kind {
    var title: String {
        switch self {
        case .crossed50: return "50% reached"
        case .crossed75: return "75% reached"
        case .crossed90: return "90% reached"
        case .exceeded: return "Budget reached"
        case .anomaly: return "Unusual spending"
        }
    }
}

enum WebhookChange {
    case keep, remove, replace(String)
}

@MainActor
final class BudgetEvaluator: ObservableObject {
    @Published private(set) var document = BudgetDocument()
    @Published private(set) var spending: [UUID: Double] = [:]
    @Published private(set) var analysis: AnomalyDetector.Decision?
    @Published private(set) var directory: URL?
    @Published private var sending: Set<UUID> = []
    func deliveryStatus(_ id: UUID) -> String? {
        if sending.contains(id) { return "Sending…" }
        switch document.deliveries[id.uuidString]?.status {
        case .pending: return "Unconfirmed"
        case .delivered: return "Delivered"
        case .failed: return "Failed"
        case nil: return nil
        }
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var ready = false
    @Published private(set) var missingPrices = false
    var budgets: [Budget] { document.budgets }
    var lastEvents: [BudgetEvent] { document.events }
    private let secrets: WebhookSecrets
    private let sender: WebhookSender
    private let notify: (BudgetEvent) -> Void
    private let base: URL?
    private var store: BudgetStore?
    private var recent: [UsageEntry] = []
    private var revision = 0
    private var refreshInterval: TimeInterval = 60
    private var hook: BudgetHook? { directory.map { BudgetHook(directory: $0) } }

    init(base: URL? = nil, secrets: WebhookSecrets = SystemWebhookSecrets(),
         sender: WebhookSender = WebhookSender(), notify: @escaping (BudgetEvent) -> Void = { _ in }) {
        self.base = base
        self.secrets = secrets
        self.sender = sender
        self.notify = notify
    }

    func activate(_ dir: URL) {
        guard directory?.standardizedFileURL.path != dir.standardizedFileURL.path else { return }
        if budgets.contains(where: \.hardCap) { try? hook?.update(until: nil) }
        revision += 1
        directory = dir
        document = BudgetDocument()
        analysis = nil
        spending = [:]
        recent = []
        sending = []
        ready = false
        missingPrices = false
        errorMessage = nil
        let source = BudgetStore(directory: dir, base: base)
        store = source
        do { document = try source.load() }
        catch {
            store = nil
            errorMessage = BudgetError.unreadable.rawValue
        }
    }

    func deactivate() {
        if budgets.contains(where: \.hardCap) { try? hook?.update(until: nil) }
    }

    /// Only complete scans enter this path. Never alert on streaming previews.
    func evaluate(_ entries: [UsageEntry], directory: URL, interval: TimeInterval = 60,
                  now: Date = Date(), calendar: Calendar = .current) async {
        guard directory.standardizedFileURL.path == self.directory?.standardizedFileURL.path, store != nil else { return }
        revision += 1
        let token = revision
        let result = await Task.detached(priority: .utility) {
            let start = min(BudgetWindow.weekly.start(at: now, calendar: calendar),
                            BudgetWindow.session.start(at: now, calendar: calendar))
            let recent = entries.filter { $0.timestamp >= start && $0.timestamp <= now }
            return (recent, AnomalyDetector.analyze(entries: entries, now: now, calendar: calendar))
        }.value
        guard token == revision else { return }
        recent = result.0
        refreshInterval = interval
        missingPrices = recent.contains { $0.totalTokens > 0 && $0.cost == 0 }
        analysis = result.1
        ready = true
        recalculate(now: now, calendar: calendar)
    }

    nonisolated static func spend(entries: [UsageEntry], window: BudgetWindow, now: Date = Date(),
                                  calendar: Calendar = .current, budget: Budget? = nil) -> Double {
        let start = window.start(at: now, calendar: calendar)
        return entries.reduce(0) { amount, entry in
            guard entry.timestamp >= start, entry.timestamp <= now,
                  entry.cost.isFinite, entry.cost > 0, budget?.matches(entry) != false else { return amount }
            return amount + entry.cost
        }
    }

    /// Seed new and edited budgets silently. For a jump across several levels
    /// retain only the highest. A rolling window re-arms when spend falls.
    static func crossing(_ budget: Budget, spent: Double, now: Date, calendar: Calendar,
                         checkpoints: inout [String: BudgetDocument.Checkpoint]) -> BudgetEvent? {
        let key = budget.id.uuidString
        let start = budget.window == .session ? Date.distantPast : budget.window.start(at: now, calendar: calendar)
        let prior = checkpoints[key]
        let pct = spent / budget.amountUSD
        let levels: [(Int, BudgetEvent.Kind)] = [(100, .exceeded), (90, .crossed90), (75, .crossed75), (50, .crossed50)]
        let highest = levels.first { pct + 1e-12 >= Double($0.0) / 100 }
        let current = highest?.0 ?? 0
        let previous = prior?.start == start ? (prior?.level ?? 0) : 0
        let level = budget.window == .session ? current : max(previous, current)
        checkpoints[key] = .init(start: start, level: level)
        guard prior != nil, current > previous, let highest else { return nil }
        return BudgetEvent(budgetId: budget.id, percent: pct, kind: highest.1, timestamp: now, note: budget.label)
    }

    private func recalculate(now: Date, calendar: Calendar) {
        guard ready, let store else { return }
        var next = document
        var events: [BudgetEvent] = []
        var totals: [UUID: Double] = [:]
        var blockUntil: Date?
        for b in budgets {
            let cost = Self.spend(entries: recent, window: b.window, now: now, calendar: calendar, budget: b)
            totals[b.id] = cost
            if let event = Self.crossing(b, spent: cost, now: now, calendar: calendar, checkpoints: &next.checkpoints) {
                events.append(event)
            }
            if b.hardCap && cost / b.amountUSD + 1e-12 >= 1 {
                let lease = now.addingTimeInterval(max(120, refreshInterval * 2 + 30))
                let expiry = b.window.reset(at: now, calendar: calendar) ?? rollingExpiry(b, cost: cost, now: now)
                blockUntil = max(blockUntil ?? now, min(lease, expiry))
            }
        }
        spending = totals
        if let analysis, let event = Self.anomalyEvent(analysis, document: &next, now: now, calendar: calendar) {
            events.append(event)
        }
        next.events = Array((next.events + events).suffix(100))
        let retained = Set(next.events.map { $0.id.uuidString })
        next.deliveries = next.deliveries.filter { retained.contains($0.key) }
        for event in events {
            guard let ref = reference(for: event) else { continue }
            let payload: WebhookPayload
            if event.kind == .anomaly {
                payload = .init(text: "Wattmeter · Unusual spending. " + (event.note ?? ""))
            } else if let budget = budgets.first(where: { $0.id == event.budgetId }) {
                payload = WebhookSender.budgetExceededPayload(budget: budget, percent: event.percent)
            } else { continue }
            next.deliveries[event.id.uuidString] = .init(ref: ref, payload: payload, status: .pending)
        }
        do {
            if next != document {
                try store.save(next)
                document = next
            }
        } catch { errorMessage = BudgetError.save.rawValue; return }

        if budgets.contains(where: \.hardCap) {
            do { try hook?.update(until: blockUntil) }
            catch { errorMessage = "Could not update the spending cap. Check the profile directory." }
        }
        for event in events {
            notify(event)
            if let ref = reference(for: event) {
                Task { await deliver(event, ref: ref) }
            }
        }
    }

    private func rollingExpiry(_ b: Budget, cost: Double, now: Date) -> Date {
        var remaining = cost
        let start = now.addingTimeInterval(-18000)
        for e in recent.sorted(by: { $0.timestamp < $1.timestamp }) where e.timestamp >= start && b.matches(e) {
            remaining -= e.cost
            if remaining < b.amountUSD { return e.timestamp.addingTimeInterval(18000) }
        }
        return now
    }

    private static func anomalyEvent(_ result: AnomalyDetector.Decision, document: inout BudgetDocument,
                                     now: Date, calendar: Calendar) -> BudgetEvent? {
        let today = calendar.startOfDay(for: now)
        guard result.isAnomaly, document.anomalyDay != today else { return nil }
        document.anomalyDay = today
        return .init(budgetId: nil, percent: result.todayCost / result.baseline.mean, kind: .anomaly,
                     timestamp: now, note: result.reason)
    }

    func save(_ budget: Budget, webhook: WebhookChange = .keep, now: Date = Date()) throws {
        var b = budget
        b.label = b.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !b.label.isEmpty, b.amountUSD.isFinite, b.amountUSD > 0,
              !b.hardCap || (b.project == nil && b.model == nil) else { throw BudgetError.invalid }
        var next = document
        let old = budgets.first { $0.id == b.id }
        b.webhookKeychainRef = old?.webhookKeychainRef
        if let i = budgets.firstIndex(where: { $0.id == b.id }) { next.budgets[i] = b }
        else { next.budgets.append(b) }
        if old?.amountUSD != b.amountUSD || old?.window != b.window || old?.project != b.project || old?.model != b.model {
            next.checkpoints[b.id.uuidString] = nil
        }
        try commit(next, target: b.id, change: webhook)
        recalculate(now: now, calendar: .current)
    }

    func remove(_ id: UUID) throws {
        var next = document
        next.budgets.removeAll { $0.id == id }
        next.checkpoints[id.uuidString] = nil
        next.events.removeAll { $0.budgetId == id }
        try commit(next, target: id, change: .remove)
        recalculate(now: Date(), calendar: .current)
    }

    func setAnomalyWebhook(_ change: WebhookChange) throws {
        try commit(document, target: nil, change: change)
    }

    // Rotate secrets by reference. Never overwrite the old URL before both
    // settings and the local document have been saved successfully.
    private func commit(_ value: BudgetDocument, target: UUID?, change: WebhookChange) throws {
        guard let store, let hook else { throw BudgetError.unreadable }
        var next = value
        let wasEnabled = budgets.contains(where: \.hardCap)
        let enabled = next.budgets.contains(where: \.hardCap)
        var created: String?
        var hookChanged = false
        do {
            if case .replace(let url) = change {
                guard WebhookSender.endpoint(url) != nil else { throw BudgetError.endpoint }
                let ref = "wattmeter-\(UUID())"
                do { try secrets.save(url, ref: ref) } catch { throw BudgetError.keychain }
                created = ref
            }
            switch change {
            case .keep: break
            case .remove, .replace:
                if let target {
                    if let index = next.budgets.firstIndex(where: { $0.id == target }) {
                        next.budgets[index].webhookKeychainRef = created
                    }
                } else {
                    next.anomalyWebhookRef = created
                }
                let refs = next.references
                next.deliveries = next.deliveries.filter { refs.contains($0.value.ref) }
            }
            if enabled != wasEnabled {
                try hook.configure(enabled: enabled)
                hookChanged = true
            }
            try store.save(next)
        } catch {
            if let created { _ = secrets.delete(ref: created) }
            if hookChanged { try? hook.configure(enabled: wasEnabled) }
            throw error
        }
        let removed = document.references.subtracting(next.references)
        document = next
        errorMessage = nil
        for ref in removed where !secrets.delete(ref: ref) {
            errorMessage = "Webhook disconnected. Could not remove its previous Keychain entry."
        }
        if wasEnabled && !enabled { try? hook.update(until: nil) }
    }

    func reference(for event: BudgetEvent) -> String? {
        if event.kind == .anomaly { return document.anomalyWebhookRef }
        guard event.kind == .exceeded else { return nil }
        return budgets.first { $0.id == event.budgetId }?.webhookKeychainRef
    }

    func deliver(_ event: BudgetEvent, ref: String) async {
        let key = event.id.uuidString
        guard reference(for: event) == ref, let record = document.deliveries[key],
              record.ref == ref, record.status != .delivered, sending.insert(event.id).inserted else { return }
        defer { sending.remove(event.id) }
        let status: BudgetDocument.Delivery.Status
        do {
            guard let url = secrets.load(ref: ref) else { throw BudgetError.keychain }
            _ = try await sender.send(record.payload, to: url)
            status = .delivered
        } catch { status = .failed }
        guard document.deliveries[key]?.ref == ref else { return }
        document.deliveries[key]?.status = status
        do { try store?.save(document) }
        catch { errorMessage = BudgetError.save.rawValue }
    }

    func testWebhook(url: String, ref: String?) async throws -> Int {
        let target = url.isEmpty ? ref.flatMap { secrets.load(ref: $0) } : url
        guard let target else { throw BudgetError.keychain }
        return try await sender.send(.init(text: "Wattmeter test message"), to: target)
    }
}
