import DashKit
import SwiftData
import SwiftUI

/// Show the actual tool list an agent gets, not just the integrations in its manifest.
struct AccessSettings: View {
    @Environment(ExtensionHost.self) private var host
    @Query(sort: \PermissionGrant.grantedAt, order: .reverse) private var grants: [PermissionGrant]
    @Environment(\.modelContext) private var context
    @State private var failure: String?

    var body: some View {
        let entries = host.settingsAgents
        SettingsPage("Agent access", "Agents read Dash’s database and can propose actions. Changes to another service wait for your approval.") {
            SettingsGroup("Who can use what", spark: true, footer: "Counts show direct integration tools, not shared tools like DashQL. Expand an agent for its complete list.") {
                if !host.integrations.isEmpty { ToolMatrix(entries: entries) }
                if entries.isEmpty { Text("No agents available.").foregroundStyle(.secondary) }
                ForEach(entries) { entry in
                    DisclosureGroup {
                        AgentTools(agent: entry.agent)
                    } label: {
                        HStack(spacing: 10) {
                            PluginTile(id: entry.id, name: entry.agent.name)
                            SettingsRow(entry.agent.name, entry.agent.role) {
                                Text(entry.agent.access == .readOnly ? "Read only" : "Act with approval")
                                    .font(.caption.weight(.medium)).foregroundStyle(.tint)
                                    .padding(.horizontal, 7).padding(.vertical, 3).background(.tint.opacity(0.10), in: .capsule)
                            }
                        }
                    }
                }
                SettingsPageLink(.agents, "Manage agents, schedules and reports.")
            }
            SettingsGroup("How Dashii answers", spark: true) {
                HStack(spacing: 10) {
                    step("You ask", "A question in chat", .secondary)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    step("Dashii", "Reads local data or asks a specialist", .purple)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    step("Your answer", "Results from Dash and its agents", .blue)
                }
            }
            SettingsGroup("Always allowed", footer: "These permissions don’t approve queued actions on other services.") {
                if grants.isEmpty {
                    Text("Nothing yet. Choose “Always Allow” in a permission prompt to stop being asked for that action.").foregroundStyle(.secondary)
                }
                ForEach(grants) { grant in
                    SettingsRow(grant.label, "Granted " + grant.grantedAt.formatted(date: .abbreviated, time: .shortened)) {
                        Button("Revoke", role: .destructive) {
                            context.delete(grant)
                            do { try context.save() } catch { failure = error.localizedDescription }
                        }.buttonStyle(.borderless)
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            SettingsGroup("Guardrails") {
                SettingsRow("Database only", "When data is stale, the integration fetches a fresh copy for Dash.") {
                    Image(systemName: "lock").foregroundStyle(.secondary)
                }
                SettingsRow("Actions are proposals", "Review actions before they run on your behalf.") {
                    Button("Actions queue (\(host.actionQueue.awaiting.count))") {
                        host.automationSection = "actions"
                        host.settingsPage = .automation
                    }
                }
            }
        }
    }

    private func step(_ name: String, _ detail: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).fontWeight(.semibold).foregroundStyle(color)
            Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.07), in: .rect(cornerRadius: 7))
    }
}

/// One column per integration. Scope is defined by the agent and the host, not editable here.
private struct ToolMatrix: View {
    let entries: [AgentHub.Entry]
    @Environment(ExtensionHost.self) private var host

    var body: some View {
        let integrations = host.integrations
        let columns = integrations.map { integration in
            host.isEnabled(integration) ? integration.tools.filter(\.isForDashii) : []
        }
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    Text("Agent").foregroundStyle(.secondary)
                    ForEach(integrations, id: \.id) { integration in
                        VStack(spacing: 3) {
                            Text(integration.name).fontWeight(.medium)
                            Text(!host.isEnabled(integration) ? "Off" : integration.isConnected ? "Connected" : "Not connected")
                                .foregroundStyle(.secondary)
                        }
                        .frame(minWidth: 88).gridColumnAlignment(.center)
                    }
                }
                ForEach(entries) { entry in
                    GridRow {
                        Text(entry.agent.name).frame(minWidth: 110, alignment: .leading)
                        ForEach(integrations.indices, id: \.self) { index in
                            let tools = columns[index].filter {
                                entry.agent.allows(tool: $0.name, from: integrations[index].id, requiresApproval: $0.requiresApproval)
                            }
                            cell(tools)
                        }
                    }
                }
                GridRow {
                    Text("Dashii").fontWeight(.medium)
                    ForEach(integrations.indices, id: \.self) { index in
                        cell(host.unmetRequirements(of: integrations[index]).isEmpty ? columns[index] : [])
                    }
                }
            }
            .font(.caption).padding(.vertical, 4)
        }
    }

    private func cell(_ tools: [DashiiTool]) -> some View {
        Text(tools.isEmpty ? "—" : "\(tools.count) tools")
            .fontWeight(.medium).foregroundStyle(tools.isEmpty ? Color.secondary : .accentColor)
            .frame(width: 86, height: 30)
            .background(Color.accentColor.opacity(tools.isEmpty ? 0.02 : 0.09), in: .rect(cornerRadius: 6))
            .help(tools.map(\.name).sorted().joined(separator: "\n"))
    }
}

private struct AgentTools: View {
    let agent: AgentDefinition
    @Environment(ExtensionHost.self) private var host

    var body: some View {
        let names = AgentHub.tools(for: agent, in: host).map(\.name).sorted()
        Text(names.joined(separator: ", ")).font(.callout.monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
    }
}
