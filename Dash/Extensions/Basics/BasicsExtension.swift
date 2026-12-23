import ClaudeCodeKit
import DashKit
import DashKitUI
import SwiftData
import SwiftUI

/// Built-in widgets that need no account: a scratch note and Claude usage.
final class BasicsExtension: DashExtension {
    let id = "basics"
    let name = "Basics"
    let systemImage = "square.grid.2x2"
    let metadata = ExtensionMetadata(version: "1.0.0", summary: "Notes and Dashii usage.", category: .productivity, homepage: "https://github.com/sessaidi/dash")
    var widgets: [WidgetType] {
        [WidgetType(NoteWidget.self), WidgetType(DataWidget.self), WidgetType(ClaudeUsageWidget.self), WidgetType(WorkspaceAnalyticsWidget.self), WidgetType(ActivityHeatmapWidget.self)]
    }

    private weak var host: (any ExtensionContext)?
    func start(host: any ExtensionContext) { self.host = host }

    /// "Dash (local)" actions: what Flows and plugins can queue that changes only this Mac.
    var executors: [ActionExecutor] {
        [
            ActionExecutor(id: "dash.note.create", title: "Create a note", summary: "Write a Markdown note into the notes vault.",
                           properties: ["title": JSONSchema.string("Note title."), "markdown": JSONSchema.string("The note's text."),
                                        "folder": JSONSchema.string("Optional folder in the vault.")],
                           required: ["title"], effect: .local,
                           target: { input in ["folder", "title"].compactMap { input[$0]?.string }.joined(separator: " / ") },
                           describe: { "Create the note “\($0["title"]?.string ?? "")”" }) { [weak self] input in
                // Local actions run without asking, so this one only adds: a taken title gets a
                // number instead of replacing the user's note.
                guard let host = self?.host as? ExtensionHost else { throw ToolError("Dash isn't ready.") }
                let url = try host.createNewNote(title: input["title"]?.string ?? "Untitled", markdown: input["markdown"]?.string ?? "",
                                                 folder: input["folder"]?.string)
                return ["note": .string(url.deletingPathExtension().lastPathComponent)]
            },
            ActionExecutor(id: "dash.notification.send", title: "macOS notification", summary: "Show a macOS notification.",
                           properties: ["title": JSONSchema.string("Title."), "body": JSONSchema.string("Text.")],
                           required: ["title"], effect: .local, idempotent: true,
                           target: { $0["title"]?.string ?? "" }, describe: { "Notify “\($0["title"]?.string ?? "")”" }) { input in
                Notifier.shared.notifyNow(title: input["title"]?.string ?? "Dash", body: input["body"]?.string ?? "")
                return [:]
            },
        ]
    }

    /// Claude requests Dash recorded, per day.
    var activitySeries: [ActivitySeries] {
        func calls(_ interval: DateInterval) -> [ClaudeCall] {
            let (start, end) = (interval.start, interval.end)
            return (try? host?.context.fetch(FetchDescriptor<ClaudeCall>(predicate: #Predicate { $0.date >= start && $0.date < end }))) ?? []
        }
        return [
            ActivitySeries(id: "claude.tokens", title: "Dashii tokens", unit: "tokens", systemImage: "sparkles") { interval in
                ActivitySeries.sumPerDay(calls(interval).map { ($0.date, Double($0.inputTokens + $0.outputTokens + $0.cacheWriteTokens)) }, in: interval)
            },
            ActivitySeries(id: "claude.requests", title: "Dashii requests", unit: "requests", systemImage: "bubble.left.and.bubble.right") { interval in
                ActivitySeries.countPerDay(calls(interval).map(\.date), in: interval)
            },
            ActivitySeries(id: "claude.cost", title: "Dashii cost (USD)", unit: "USD", systemImage: "dollarsign.circle") { interval in
                ActivitySeries.sumPerDay(calls(interval).map { ($0.date, $0.costUSD) }, in: interval)
            },
        ]
    }
}
