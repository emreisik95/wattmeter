import Foundation

/// Reserved for future Cursor support. Excluded from scans and the dashboard.
struct CursorProvider: UsageProvider {
    let id: String = ProviderID.cursor
    let displayName: String = "Cursor"
    let isEnabled: Bool = false

    func fetch() async -> [UsageEntry] { [] }
}
