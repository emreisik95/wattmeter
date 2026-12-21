import Foundation
import SwiftUI

enum TrayDisplay: String, CaseIterable, Identifiable {
    case iconOnly
    case iconPct
    case pctOnly
    case dual
    case pctReset
    case burnRate
    var id: String { rawValue }

    var title: String {
        switch self {
        case .iconOnly: return "Icon only"
        case .iconPct:  return "Icon + 5h %"
        case .pctOnly:  return "5h % only"
        case .dual:     return "5h + 7d %"
        case .pctReset: return "5h % + reset time"
        case .burnRate: return "Burn rate ($/h)"
        }
    }

    var preview: String {
        switch self {
        case .iconOnly: return "🧠"
        case .iconPct:  return "🧠 %18"
        case .pctOnly:  return "%18"
        case .dual:     return "5h %18 · 7d %30"
        case .pctReset: return "%18 · 16:30"
        case .burnRate: return "🧠 $2.40/h"
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    @Published var monitorStatus: Bool {
        didSet {
            UserDefaults.standard.set(monitorStatus, forKey: "app.monitorStatus")
            if monitorStatus { ServiceStatusMonitor.defaultEngine.start() }
            else { ServiceStatusMonitor.defaultEngine.stop() }
        }
    }
    @Published var monitorPricing: Bool {
        didSet {
            UserDefaults.standard.set(monitorPricing, forKey: "app.monitorPricing")
            if monitorPricing { PricingMonitor.defaultEngine.start() }
            else { PricingMonitor.defaultEngine.stop() }
        }
    }
    @Published var trayDisplay: TrayDisplay {
        didSet { UserDefaults.standard.set(trayDisplay.rawValue, forKey: "app.trayDisplay") }
    }
    @Published var colorizeTray: Bool {
        didSet { UserDefaults.standard.set(colorizeTray, forKey: "app.colorizeTray") }
    }
    @Published var refreshIntervalSec: Int {
        didSet { UserDefaults.standard.set(refreshIntervalSec, forKey: "app.refreshIntervalSec") }
    }
    @Published var plan: Plan {
        didSet { UserDefaults.standard.set(plan.rawValue, forKey: "app.plan") }
    }
    @Published var didOnboard: Bool {
        didSet { UserDefaults.standard.set(didOnboard, forKey: "app.didOnboard") }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            LaunchAtLogin.isEnabled = launchAtLogin
            launchAtLogin = LaunchAtLogin.isEnabled
        }
    }

    init() {
        let d = UserDefaults.standard
        monitorStatus = d.bool(forKey: "app.monitorStatus")
        monitorPricing = d.bool(forKey: "app.monitorPricing")
        let rawTray = d.string(forKey: "app.trayDisplay") ?? TrayDisplay.iconPct.rawValue
        self.trayDisplay = TrayDisplay(rawValue: rawTray) ?? .iconPct
        if d.object(forKey: "app.colorizeTray") == nil {
            self.colorizeTray = true
        } else {
            self.colorizeTray = d.bool(forKey: "app.colorizeTray")
        }
        let interval = d.integer(forKey: "app.refreshIntervalSec")
        self.refreshIntervalSec = interval > 0 ? interval : 60
        let rawPlan = d.string(forKey: "app.plan") ?? Plan.max5x.rawValue
        self.plan = Plan(rawValue: rawPlan) ?? .max5x
        self.didOnboard = d.bool(forKey: "app.didOnboard")
        self.launchAtLogin = LaunchAtLogin.isEnabled
    }
}
