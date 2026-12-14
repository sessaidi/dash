import Charts
import DashKit
import DashKitUI
import SwiftData
import SwiftUI

/// Settings › Usage: the plan's limits, and what Dash's Dashii requests consumed, from the calls
/// kept in the store. Costs are the engine's estimates at API prices; on a subscription they
/// count toward the plan's limits instead of a bill.
struct UsageView: View {
    @Environment(AppSettings.self) private var settings
    @Query(sort: \ClaudeCall.date, order: .reverse) private var allCalls: [ClaudeCall]
    @State private var days = 7
    @State private var split = Split.source

    /// What the cost chart's bars are split by.
    enum Split: String, CaseIterable {
        case source = "By source"
        case model = "By model"
    }

    private var usage: ClaudeUsage { .shared }

    private var calls: [ClaudeCall] {
        let start = Calendar.current.startOfDay(for: Date.now.addingTimeInterval(-Double(days - 1) * 86_400))
        return allCalls.filter { $0.date >= start }
    }

    var body: some View {
        let calls = calls
        let totals = ClaudeUsage.Totals(calls)
        SettingsPage("Usage", "How much of your plan's limits is used, and what Dashii's requests cost.") {
            SettingsGroup("Plan limits", spark: true, footer: "Checking your limits doesn’t use any of your plan.", accessory: {
                HStack {
                    if let plan = usage.auth?.subscriptionType {
                        Text("\(plan.capitalized) plan").font(.callout).foregroundStyle(.secondary)
                    }
                    if usage.isReadingLimits, usage.limits != nil { ProgressView().controlSize(.small) }
                    Button("Refresh Limits") { Task { await usage.refreshLimits(executable: settings.claudeExecutable) } }
                        .disabled(usage.isReadingLimits)
                }
            }) {
                if let meters = usage.limits?.meters, !meters.isEmpty {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(meters.enumerated()), id: \.element.title) { index, meter in
                            if index > 0 { Divider().padding(.horizontal, 14) }
                            PlanMeterRow(meter: meter).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } else if usage.isReadingLimits {
                    HStack { ProgressView().controlSize(.small); Text("Reading /usage…").foregroundStyle(.secondary) }
                } else if let error = usage.limitsError {
                    Text(error).foregroundStyle(.secondary).font(.callout)
                } else {
                    Text("No limits reported yet.").foregroundStyle(.secondary)
                }
            }
            .task {
                guard !DashDefaults.isTesting else { return }
                if usage.refreshedAt == nil { await usage.refresh(executable: settings.claudeExecutable) }
                if usage.limits == nil { await usage.refreshLimits(executable: settings.claudeExecutable) }
            }

            SettingsGroup("Spend", spark: true,
                          footer: "Dash records requests from chat, agents and plugin tasks. These estimates use API prices. On a subscription they count toward your plan’s limits instead of a bill.", accessory: {
                Picker("Period", selection: $days) {
                    Text("Today").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }) {
                HStack(spacing: 0) {
                    Metric(title: "Estimated cost", value: totals.costUSD.formatted(.currency(code: "USD")))
                    Divider().padding(.horizontal, 14)
                    Metric(title: "Requests", value: totals.calls.formatted())
                    Divider().padding(.horizontal, 14)
                    Metric(title: "Tokens", value: tokens(totals.inputTokens + totals.outputTokens))
                    Divider().padding(.horizontal, 14)
                    Metric(title: "Per request", value: totals.calls == 0 ? "—" : (totals.costUSD / Double(totals.calls)).formatted(.currency(code: "USD")))
                    Divider().padding(.horizontal, 14)
                    Metric(title: "Failed", value: totals.errors.formatted(), tone: totals.errors > 0 ? .warning : .neutral)
                }
                if calls.isEmpty {
                    Text("No Dashii requests in this period.").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(split == .source ? "Estimated cost per day, by source" : "Estimated cost per day, by model")
                                .font(.callout.weight(.semibold))
                            Spacer()
                            Picker("Split", selection: $split) {
                                ForEach(Split.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }
                        Chart(daily(calls), id: \.id) { point in
                            BarMark(x: .value("Day", point.day, unit: .day), y: .value("Cost", point.cost))
                                .foregroundStyle(by: .value(split == .source ? "Source" : "Model", point.group))
                        }
                        .chartYAxis { AxisMarks { value in
                            AxisGridLine()
                            AxisValueLabel { if let cost = value.as(Double.self) { Text(cost.formatted(.currency(code: "USD"))) } }
                        } }
                        .frame(height: 200)
                    }
                }
            }

            if let report = usage.report {
                ForEach(report.windows, id: \.label) { window in
                    SettingsGroup("Engine usage · \(window.label)", footer: "Approximate shares for sessions on this Mac.") {
                        if let requests = window.requests { SettingsRow("Requests") { Text(requests.formatted()) } }
                        if let sessions = window.sessions { SettingsRow("Sessions") { Text(sessions.formatted()) } }
                        ForEach(window.tips, id: \.text) { tip in
                            SettingsRow(tip.text) { Text("\(tip.percent)%") }
                        }
                        ForEach(window.top.keys.sorted(), id: \.self) { category in
                            SettingsRow("Top \(category)") {
                                Text(window.top[category]?.map { "\($0.text) \($0.percent)%" }.joined(separator: ", ") ?? "")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if !calls.isEmpty {
                SettingsGroup("Tokens per day") {
                    Chart(dailyTokens(calls), id: \.id) { point in
                        LineMark(x: .value("Day", point.day, unit: .day), y: .value("Tokens", point.tokens))
                            .foregroundStyle(by: .value("Kind", point.kind))
                            .interpolationMethod(.monotone)
                    }
                    .frame(height: 160)
                }
                breakdown("By source", groups: Dictionary(grouping: calls, by: \.sourceLabel))
                breakdown("By model", groups: Dictionary(grouping: calls) { DashiiModel(rawValue: $0.model)?.displayName ?? $0.model })
                SettingsGroup("Recent requests") {
                    ForEach(calls.prefix(25)) { call in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(call.sourceLabel).font(.callout)
                                Text("\(DashiiModel(rawValue: call.model)?.displayName ?? call.model)\(call.effort.map { " · \($0)" } ?? "") · \(call.turns) turns · \(Duration.milliseconds(call.durationMS).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if call.isError { Badge("failed", tone: .danger) }
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(call.costUSD.formatted(.currency(code: "USD").precision(.fractionLength(4)))).font(.callout.monospacedDigit())
                                Text("\(tokens(call.totalInputTokens)) in · \(tokens(call.outputTokens)) out").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            RelativeTime(call.date).font(.caption).foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                        }
                    }
                }
            }
        }
    }

    private func breakdown(_ title: String, groups: [String: [ClaudeCall]]) -> some View {
        let rows = groups.map { (name: $0.key, totals: ClaudeUsage.Totals($0.value)) }.sorted { $0.totals.costUSD > $1.totals.costUSD }
        let total = max(rows.reduce(0) { $0 + $1.totals.costUSD }, 0.000_001)
        return SettingsGroup(title) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text(""); Text("Requests"); Text("Tokens in / out"); Text("Cost"); Text("Share")
                }
                .font(.caption.bold()).foregroundStyle(.secondary)
                ForEach(rows, id: \.name) { row in
                    GridRow {
                        Text(row.name)
                        Text(row.totals.calls.formatted())
                        Text("\(tokens(row.totals.inputTokens)) / \(tokens(row.totals.outputTokens))")
                        Text(row.totals.costUSD.formatted(.currency(code: "USD")))
                        ProgressView(value: row.totals.costUSD / total).frame(width: 80)
                    }
                    .font(.callout.monospacedDigit())
                }
            }
        }
    }

    private func tokens(_ count: Int) -> String { count.formatted(.number.notation(.compactName)) }

    /// A labelled number in the spend card's row of totals.
    private struct Metric: View {
        let title: String
        let value: String
        var tone: Tone = .neutral

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(tone == .neutral ? Color.primary : tone.color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private struct DailyCost: Identifiable {
        var id: String { "\(day.timeIntervalSince1970)-\(group)" }
        let day: Date
        /// A source ("Chat", "Pull Requests", "Widget") or a model, per the chart's split.
        let group: String
        let cost: Double
    }

    private struct DailyTokens: Identifiable {
        var id: String { "\(day.timeIntervalSince1970)-\(kind)" }
        let day: Date
        let kind: String
        let tokens: Int
    }

    private func daily(_ calls: [ClaudeCall]) -> [DailyCost] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: calls) { call in
            DayGroup(day: calendar.startOfDay(for: call.date), group: split == .source ? Self.source(of: call) : DashiiModel(rawValue: call.model)?.displayName ?? call.model)
        }
        return grouped.map { DailyCost(day: $0.key.day, group: $0.key.group, cost: $0.value.reduce(0) { $0 + $1.costUSD }) }
            .sorted { $0.day < $1.day }
    }

    /// Who made the call, without the task ("Pull Requests" for "extension.pull-requests/review"),
    /// so the chart keeps a handful of series.
    private static func source(of call: ClaudeCall) -> String {
        ClaudeCall.label(String(call.source.split(separator: "/", maxSplits: 1).first ?? Substring(call.source)))
    }

    private func dailyTokens(_ calls: [ClaudeCall]) -> [DailyTokens] {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: calls) { calendar.startOfDay(for: $0.date) }
        return byDay.flatMap { day, calls in
            [DailyTokens(day: day, kind: "Input", tokens: calls.reduce(0) { $0 + $1.totalInputTokens }),
             DailyTokens(day: day, kind: "Output", tokens: calls.reduce(0) { $0 + $1.outputTokens })]
        }
        .sorted { $0.day < $1.day }
    }

    private struct DayGroup: Hashable {
        let day: Date
        let group: String
    }
}
