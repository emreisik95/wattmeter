import SwiftUI

private func dollars(_ value: Double) -> String {
    value.formatted(.currency(code: "USD"))
}

struct BudgetsView: View {
    @EnvironmentObject var evaluator: BudgetEvaluator
    @EnvironmentObject var usage: UsageStore
    @ObservedObject private var notifications = NotificationManager.shared
    @State private var editing: Budget?
    @State private var deleting: Budget?
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("Spending budgets", systemImage: "dollarsign.circle.fill").font(.title3.bold())
                    Spacer()
                    Toggle("macOS alerts", isOn: $notifications.budgetAlerts)
                    Button("New budget", systemImage: "plus") {
                        editing = Budget(label: "Daily budget", amountUSD: 5, window: .daily)
                    }
                    .buttonStyle(.borderedProminent).disabled(!evaluator.ready)
                }
                Text("Estimated API costs for the active profile. Alerts track 50%, 75%, 90% and 100%. Only the highest new threshold triggers a notification.")
                    .foregroundStyle(.secondary)
                if notifications.denied { Text("Allow notifications for Wattmeter in System Settings.").foregroundStyle(.orange) }
                if let message = evaluator.errorMessage ?? failure {
                    Text(message).foregroundStyle(.red).textSelection(.enabled)
                }
                if evaluator.missingPrices {
                    Label("Requests without model prices are excluded from spending totals.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !evaluator.ready {
                    if evaluator.errorMessage == nil { ProgressView("Calculating spending…") }
                } else if evaluator.budgets.isEmpty {
                    ContentUnavailableView("No budgets yet", systemImage: "chart.bar",
                        description: Text("Create a budget to track spending across your profile or for a specific project or model."))
                        .frame(minHeight: 150)
                } else {
                    ForEach(evaluator.budgets) { budget in
                        budgetRow(budget)
                    }
                }
                AnomalyCard()
                if !evaluator.lastEvents.isEmpty {
                    Text("Recent activity").font(.headline)
                    ForEach(evaluator.lastEvents.suffix(30).reversed()) { event in
                        HStack {
                            Text(event.timestamp.formatted(date: .abbreviated, time: .shortened))
                                .foregroundStyle(.secondary).monospacedDigit()
                            Text(event.kind.title).bold()
                            Text(event.note ?? "").lineLimit(2)
                            Spacer()
                            if let status = evaluator.deliveryStatus(event.id) {
                                Text(status).foregroundStyle(.secondary)
                                if status == "Failed" || status == "Unconfirmed", let ref = evaluator.reference(for: event) {
                                    Button("Retry webhook") { Task { await evaluator.deliver(event, ref: ref) } }
                                }
                            }
                        }.font(.callout)
                        Divider()
                    }
                }
            }.padding(18)
        }
        .sheet(item: $editing) { budget in
            BudgetEditor(budget: budget, entries: usage.entries, directory: evaluator.directory)
        }
        .alert("Delete this budget?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { budget in
            Button("Delete", role: .destructive) {
                do { try evaluator.remove(budget.id); failure = nil }
                catch { failure = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { budget in
            Text("This removes “\(budget.label)” and its alerts. Your usage history stays on this Mac.")
        }
        .onChange(of: evaluator.directory) { editing = nil; deleting = nil; failure = nil }
    }

    private func budgetRow(_ budget: Budget) -> some View {
        let spent = evaluator.spending[budget.id] ?? 0
        let fraction = spent / budget.amountUSD
        let remaining = abs(budget.amountUSD - spent)
        let scope = [budget.window.title, budget.project, budget.model].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(budget.label).font(.headline).lineLimit(1)
                    Text(scope).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if budget.hardCap { Label("Claude prompt cap", systemImage: "lock") }
                if budget.webhookKeychainRef != nil { Label("Webhook", systemImage: "link") }
                Button("Edit") { editing = budget }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = budget }.labelStyle(.iconOnly)
            }
            ProgressView(value: min(1, max(0, fraction))).tint(fraction >= 1 ? Color.red : Theme.accent)
            HStack {
                Text("\(dollars(spent)) of \(dollars(budget.amountUSD))").bold()
                Text(fraction.formatted(.percent.precision(.fractionLength(1))))
                Spacer()
                Text(fraction > 1 ? "\(dollars(remaining)) over" : "\(dollars(remaining)) left")
                if let reset = budget.window.reset(at: Date(), calendar: .current) {
                    Text("· Resets \(reset.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary)
                }
            }.monospacedDigit()
        }.padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct AnomalyCard: View {
    @EnvironmentObject var evaluator: BudgetEvaluator
    @ObservedObject private var notifications = NotificationManager.shared
    @State private var showingWebhook = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Unusual spending", systemImage: "waveform.path.ecg").font(.headline)
                Spacer()
                Toggle("macOS alerts", isOn: $notifications.anomalyAlerts)
                Button(evaluator.document.anomalyWebhookRef == nil ? "Add webhook…" : "Edit webhook…") {
                    showingWebhook = true
                }.disabled(!evaluator.ready)
            }
            if let decision = evaluator.analysis {
                if decision.hasBaseline {
                    HStack(spacing: 20) {
                        Text(decision.isAnomaly ? "Above threshold" : "Within range")
                            .bold().foregroundStyle(decision.isAnomaly ? Color.orange : Color.green)
                        Text("Today \(dollars(decision.todayCost))")
                        Text("Daily average \(dollars(decision.baseline.mean))")
                        Text("Threshold \(dollars(decision.threshold))")
                    }.monospacedDigit()
                    Text("Based on the previous \(decision.baseline.sampleDays) days. The threshold is the higher of twice the average and three standard deviations above it. Alerts fire once a day.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Learning your spending pattern. At least three complete days of history and a daily average of $0.01 are needed.")
                        .foregroundStyle(.secondary)
                }
            } else { Text(evaluator.errorMessage ?? "Calculating spending…").foregroundStyle(.secondary) }
        }
        .padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $showingWebhook) { AnomalyWebhookEditor() }
        .onChange(of: evaluator.directory) { showingWebhook = false }
    }
}

private struct AnomalyWebhookEditor: View {
    @EnvironmentObject var evaluator: BudgetEvaluator
    @Environment(\.dismiss) var dismiss
    @State private var change: WebhookChange = .keep
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Spending anomaly webhook").font(.title3.bold())
            Text("Send today’s cost, the daily average and threshold once per unusual day.")
            WebhookFields(ref: evaluator.document.anomalyWebhookRef, change: $change)
            if let errorText { Text(errorText).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    do { try evaluator.setAnomalyWebhook(change); dismiss() }
                    catch { errorText = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 480)
    }
}

private struct BudgetEditor: View {
    @EnvironmentObject var evaluator: BudgetEvaluator
    @Environment(\.dismiss) var dismiss
    @State private var budget: Budget
    @State private var amount: String
    @State private var change: WebhookChange = .keep
    @State private var errorText: String?
    let projects: [String]
    let models: [String]
    let directory: URL?

    init(budget: Budget, entries: [UsageEntry], directory: URL?) {
        _budget = State(initialValue: budget)
        _amount = State(initialValue: String(format: "%.2f", budget.amountUSD))
        self.directory = directory
        projects = Set(entries.map(\.project) + [budget.project].compactMap { $0 }).sorted()
        models = Set(entries.map(\.model) + [budget.model].compactMap { $0 }).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(evaluator.budgets.contains { $0.id == budget.id } ? "Edit budget" : "New budget").font(.title3.bold())
            HStack {
                TextField("Name", text: $budget.label).textFieldStyle(.roundedBorder)
                TextField("USD", text: $amount).textFieldStyle(.roundedBorder).frame(width: 95)
                Text("USD")
            }
            Picker("Period", selection: $budget.window) {
                ForEach(BudgetWindow.allCases, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Project", selection: $budget.project) {
                Text("All projects").tag(String?.none)
                ForEach(projects, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Picker("Model", selection: $budget.model) {
                Text("All models").tag(String?.none)
                ForEach(models, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Toggle("Block new Claude Code prompts at 100%", isOn: $budget.hardCap)
                .disabled(budget.project != nil || budget.model != nil)
                .onChange(of: budget.project) { budget.hardCap = false }
                .onChange(of: budget.model) { budget.hardCap = false }
            Text(budget.hardCap
                 ? "Adds a UserPromptSubmit hook to this profile’s settings.json. Requires jq. Restart Claude after saving. Blocking follows the latest refresh while Wattmeter runs. In-flight requests and Codex continue."
                 : "Blocking is optional and only available for an entire profile. Weekly budgets reset on Monday.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            Text("Optional webhook at 100%").font(.headline)
            Text("Sends the budget name, period, cap and usage percentage.").font(.callout).foregroundStyle(.secondary)
            WebhookFields(ref: budget.webhookKeychainRef, change: $change)
            if let errorText { Text(errorText).foregroundStyle(.red) }
            if Budget.amount(amount) == nil { Text("Enter a positive USD amount with up to two decimal places.").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    guard let value = Budget.amount(amount) else { return }
                    budget.amountUSD = value
                    do {
                        guard directory == evaluator.directory else { throw BudgetError.stale }
                        try evaluator.save(budget, webhook: change)
                        dismiss()
                    } catch { errorText = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(Budget.amount(amount) == nil || budget.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 510)
    }
}

private struct WebhookFields: View {
    @EnvironmentObject var evaluator: BudgetEvaluator
    let ref: String?
    @Binding var change: WebhookChange
    @State private var input = ""
    @State private var remove = false
    @State private var testing = false
    @State private var result: String?
    private var url: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if ref != nil { Toggle("Remove saved webhook", isOn: $remove) }
            if !remove {
                HStack {
                    SecureField(ref == nil ? "https://…" : "Leave empty to keep the saved URL", text: $input)
                        .textFieldStyle(.roundedBorder)
                    Button(testing ? "Sending…" : "Send test") {
                        testing = true
                        result = nil
                        Task {
                            do {
                                let status = try await evaluator.testWebhook(url: url, ref: ref)
                                result = "Test delivered (HTTP \(status))."
                            } catch let error as WebhookError { result = error.description }
                            catch { result = "Check the HTTPS URL or Keychain access." }
                            testing = false
                        }
                    }.disabled(testing || (url.isEmpty && ref == nil))
                }
                Text("Slack, Discord or a JSON endpoint over HTTPS. Stored in Keychain.").font(.caption).foregroundStyle(.secondary)
                if let result { Text(result).font(.callout) }
            }
        }
        .onChange(of: input) { update() }
        .onChange(of: remove) { update() }
    }

    private func update() {
        result = nil
        change = remove ? .remove : (url.isEmpty ? .keep : .replace(url))
    }
}
