import DashKit
import Foundation

/// The actions queue for Dashii and agents: they see what can be changed and what's queued, and
/// propose changes. A proposed remote write waits for the user's Approve click; nothing here
/// ever runs one on their behalf.
enum ActionTools {
    @MainActor
    static func tools(host: ExtensionHost, requester: ActionRequester = .dashii) -> [DashiiTool] {
        let catalog = host.executors
        guard !catalog.isEmpty else { return [] }
        let lines = catalog.map { executor in
            "- \(executor.id) (\(executor.effect == .remoteWrite ? "remote write, needs approval" : "local")): \(executor.summary) Input: \(executor.inputSchema["properties"]?.jsonString() ?? "{}")"
        }.joined(separator: "\n")
        return [
            DashiiTool(
                name: "action_propose",
                description: """
                    Propose a change for the user to approve: it is queued, never run by you. Remote writes (comments, \
                    status changes, assignments…) wait in the actions queue until the user clicks Approve; local ones (a \
                    note, a notification) run at once. Say why in `reason`; the user sees it on the approval card.

                    \(lines)
                    """,
                properties: ["action": JSONSchema.string("Which action.", enum: catalog.map(\.id)),
                             "input": JSONSchema.object("The action's input."),
                             "reason": JSONSchema.string("Why, in one sentence, for the approval card.")],
                required: ["action", "reason"]
            ) { input in
                guard let action = input["action"]?.string else { throw ToolError("Name an action.") }
                let record = try await host.propose(action, input["input"] ?? [:], by: requester, cause: input["reason"]?.string)
                return record.json.merging(["note": .string(record.status == .awaitingApproval
                    ? "Waiting for the user's approval in the actions queue. Don't say it's done."
                    : "Ran: \(record.status.label).")])
            },
            DashiiTool(
                name: "actions_list",
                description: "The actions queue: what's awaiting the user's approval, running, done or failed, newest first, with who asked and why. Read-only.",
                properties: ["status": JSONSchema.string("Only this status.", enum: ActionStatus.allCases.map(\.rawValue)),
                             "action": JSONSchema.string("Only actions whose id starts with this, e.g. atlassian.issue."),
                             "limit": JSONSchema.integer("How many (default 20, at most 100).")]
            ) { input in
                let status = input["status"]?.string.flatMap(ActionStatus.init(rawValue:))
                let prefix = input["action"]?.string ?? ""
                let limit = min(max(input["limit"]?.int ?? 20, 1), 100)
                return .array(host.actionQueue.records
                    .filter { (status == nil || $0.status == status) && $0.action.hasPrefix(prefix) }
                    .prefix(limit).map(\.json))
            },
        ]
    }
}
