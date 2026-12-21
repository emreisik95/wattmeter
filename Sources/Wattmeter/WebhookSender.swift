import Foundation

/// Slack and generic endpoints use text. Native Discord uses content.
struct WebhookPayload: Codable, Equatable {
    let text: String
    let username: String?
    let attachments: [Attachment]?

    struct Attachment: Codable, Equatable {
        let title: String
        let text: String
        let color: String?
    }

    init(text: String, username: String? = "Wattmeter", attachments: [Attachment]? = nil) {
        self.text = text
        self.username = username
        self.attachments = attachments
    }
}

/// Protocol surface kept narrow so we can inject a mock URLSession in tests.
protocol WebhookHTTPClient {
    func post(url: URL, body: Data) async throws -> (Data, URLResponse)
}

struct URLSessionWebhookClient: WebhookHTTPClient {
    let session: URLSession
    init(session: URLSession = URLSession(configuration: .ephemeral)) { self.session = session }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    func post(url: URL, body: Data) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 10
        req.httpShouldHandleCookies = false
        req.httpBody = body
        return try await session.data(for: req, delegate: NoRedirect())
    }
}

enum WebhookError: Error, CustomStringConvertible {
    case encoding
    case http(Int)
    case transport(String)

    var description: String {
        switch self {
        case .encoding:           return "Webhook payload encoding failed"
        case .http(let c):        return "Webhook HTTP \(c)"
        case .transport(let s):   return "Webhook transport: \(s)"
        }
    }
}

final class WebhookSender {
    private let client: WebhookHTTPClient
    init(client: WebhookHTTPClient = URLSessionWebhookClient()) {
        self.client = client
    }

    static func endpoint(_ input: String) -> URL? {
        guard !input.contains(where: { $0.isWhitespace }),
              let url = URL(string: input, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil else { return nil }
        return url
    }

    @discardableResult
    func send(_ payload: WebhookPayload, to urlString: String) async throws -> Int {
        guard let url = Self.endpoint(urlString) else { throw BudgetError.endpoint }
        let host = url.host?.lowercased() ?? ""
        let discord = ["discord.com", "discordapp.com"].contains { host == $0 || host.hasSuffix("." + $0) }
        let body: Data
        if discord && url.lastPathComponent != "slack" {
            let detail = payload.attachments?.map(\.text) ?? []
            let content = ([payload.text] + detail).joined(separator: "\n")
            body = try JSONSerialization.data(withJSONObject: [
                "content": content, "allowed_mentions": ["parse": [String]()]
            ])
        } else {
            body = try JSONEncoder().encode(payload)
        }
        do {
            let (_, response) = try await client.post(url: url, body: body)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { throw WebhookError.http(code) }
            return code
        } catch let error as WebhookError {
            throw error
        } catch {
            // Underlying URL errors can include the complete secret URL.
            throw WebhookError.transport("request failed")
        }
    }

    /// Builds a payload for a budget exceeded event.
    static func budgetExceededPayload(budget: Budget, percent: Double) -> WebhookPayload {
        let pct = String(format: "%.0f%%", percent * 100)
        return WebhookPayload(
            text: "Wattmeter: budget exceeded — \(budget.label) (\(pct))",
            username: "Wattmeter",
            attachments: [
                .init(
                    title: budget.label,
                    text: "Window: \(budget.window.title) · Cap: $\(String(format: "%.2f", budget.amountUSD))",
                    color: "#d62728"
                )
            ]
        )
    }
}
