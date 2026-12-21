import Foundation
import UserNotifications

struct LimitThresholds {
    private var windows: [LimitKind: LiveLimit] = [:]

    /// Only an observed crossing fires. An initial reading, a new window or
    /// missing data establishes a new baseline. A jump emits just the highest alert.
    mutating func crossing(_ reading: LiveLimit) -> Int? {
        guard reading.hasData else {
            windows[reading.kind] = nil
            return nil
        }
        let previous = windows.updateValue(reading, forKey: reading.kind)
        guard let previous, previous.resetsAt == reading.resetsAt else { return nil }
        if reading.percentage < previous.percentage {
            // Don't re-arm on corrections or jitter in the same window.
            if reading.resetsAt != nil || previous.percentage - reading.percentage < 5 {
                windows[reading.kind] = previous
            }
            return nil
        }
        return [100, 80, 50].first { previous.percentage < Double($0) && reading.percentage >= Double($0) }
    }
}

@MainActor
final class NotificationManager: ObservableObject {
    static let shared = NotificationManager()
    private var thresholds = LimitThresholds()

    @Published var enabled: Bool {
        didSet {
            reset()
            permission(enabled, key: "notify.enabled")
        }
    }
    @Published var soundOnExceed: Bool {
        didSet { UserDefaults.standard.set(soundOnExceed, forKey: "notify.soundOnExceed") }
    }

    @Published var budgetAlerts: Bool {
        didSet { permission(budgetAlerts, key: "notify.budget") }
    }
    @Published var anomalyAlerts: Bool {
        didSet { permission(anomalyAlerts, key: "notify.anomaly") }
    }
    @Published private(set) var denied = false

    private func permission(_ value: Bool, key: String) {
        UserDefaults.standard.set(value, forKey: key)
        guard value else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in self.denied = !granted }
        }
    }

    func notify(_ event: BudgetEvent) {
        let anomaly = event.kind == .anomaly
        guard anomaly ? anomalyAlerts : budgetAlerts else { return }
        let content = UNMutableNotificationContent()
        content.title = anomaly ? event.kind.title : "\(event.note ?? "Budget") · \(event.kind.title)"
        content.body = anomaly ? (event.note ?? "") : String(format: "%.1f%% of estimated spending limit used.", event.percent * 100)
        if soundOnExceed && event.kind == .exceeded { content.sound = .default }
        let identifier = event.budgetId?.uuidString ?? "anomaly"
        UNUserNotificationCenter.current().add(.init(identifier: "wattmeter.\(identifier)", content: content, trigger: nil),
                                                withCompletionHandler: nil)
    }

    init() {
        budgetAlerts = UserDefaults.standard.bool(forKey: "notify.budget")
        anomalyAlerts = UserDefaults.standard.bool(forKey: "notify.anomaly")
        enabled = UserDefaults.standard.bool(forKey: "notify.enabled")
        soundOnExceed = UserDefaults.standard.bool(forKey: "notify.soundOnExceed")
    }

    func reset() { thresholds = LimitThresholds() }

    func evaluate(_ reading: LiveLimit) {
        guard enabled, let threshold = thresholds.crossing(reading) else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(reading.kind.title) limit \(threshold)%"
        content.body = threshold == 100 ? "Limit reached. Wait for reset." : "\(Int(reading.percentage))% used."
        if soundOnExceed && threshold == 100 { content.sound = .default }
        let request = UNNotificationRequest(identifier: "wattmeter.\(reading.kind.rawValue)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
