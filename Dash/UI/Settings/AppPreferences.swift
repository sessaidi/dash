import DashKit
import SwiftUI

/// General is the long overview in the design. The sidebar's focused pages use the same
/// controls, so changing a default in either place updates the same preference.
struct AppPreferences: View {
    let page: SettingsDestination
    @Environment(ExtensionHost.self) private var host
    @Environment(AppSettings.self) private var settings

    private var subtitle: String {
        switch page {
        case .dashii: "Set up Dashii, choose a model and decide how chat works."
        case .persona: "Who Dashii is when it talks to you, and the mascot that lives on your desktop."
        case .appearance: "How Dash looks, from the window to the widgets on each page."
        default: "Dashii, how it looks, how it starts, and how it stays up to date."
        }
    }

    var body: some View {
        SettingsPage(page.title, subtitle) {
            if page == .general || page == .dashii {
                EngineSettings()
                modelDefaults
            }
            if page == .general || page == .persona { identity }
            if page == .general || page == .dashii { chat }
            if page == .general || page == .persona { mascot }
            if page == .general || page == .appearance { AppearanceSettings() }
            if page == .general { UpdateControls(title: "Startup and updates") }
            if page == .dashii {
                SettingsGroup("Dashii health", spark: true) { HealthPanel() }
                SettingsGroup("More") {
                    SettingsPageLink(.access, "Review permissions and actions that need approval.")
                    SettingsPageLink(.usage, "Plan limits, spend and recent requests.")
                }
            }
        }
    }

    private var modelDefaults: some View {
        @Bindable var settings = settings
        return SettingsGroup("Default model and effort", spark: true,
                             footer: "Used for chat and tasks without their own choice. Widgets, plugins and agents can override these in their AI settings.") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Model")
                HStack(alignment: .top, spacing: 8) {
                    ForEach(DashiiModel.allCases) { model in
                        let selected = model.rawValue == settings.model
                        Button { settings.model = model.rawValue } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 5) {
                                    Image(systemName: selected ? "circle.inset.filled" : "circle")
                                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                                    Text(model.displayName).fontWeight(.medium)
                                }
                                Text(model.note).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                            .padding(10).frame(maxWidth: .infinity, minHeight: 80, maxHeight: .infinity, alignment: .topLeading)
                            .background(selected ? Color.accentColor.opacity(0.06) : .clear, in: .rect(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color.accentColor : .primary.opacity(0.14)))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            SettingsRow("Effort", "More effort gives Dashii more time to think.") {
                Picker("Effort", selection: $settings.effort) {
                    ForEach(DashiiEffort.allCases) { Text($0.displayName).tag($0.rawValue) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
        }
    }

    private var identity: some View {
        @Bindable var persona = host.persona
        return SettingsGroup("Persona", footer: "Takes effect in the next conversation (New Chat).") {
            HStack(spacing: 14) {
                if page == .persona {
                    DashiiPortrait()
                } else {
                    Image(systemName: "sparkle").font(.title2).foregroundStyle(.purple)
                        .frame(width: 38, height: 38).background(.purple.opacity(0.1), in: .circle)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(persona.name).font(.headline)
                    Text(persona.tone.title).font(.callout).foregroundStyle(.secondary)
                }
            }
            SettingsRow("Name") {
                TextField("Name", text: $persona.name).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 240)
            }
            SettingsRow("Voice") {
                Picker("Voice", selection: $persona.tone) {
                    ForEach(Persona.Tone.allCases) { Text($0.title).tag($0) }
                }.labelsHidden().frame(width: 240)
            }
        }
    }

    private var chat: some View {
        @Bindable var settings = settings
        return SettingsGroup("Chat behaviour", spark: true) {
            SettingsSwitch("Ask before Dashii makes local changes", "Remote actions in the queue always need your approval.", isOn: $settings.confirmWrites)
            SettingsSwitch("Work through DashQL statements", "Use one tool instead of sending every tool with each message.", isOn: $settings.compactTools)
            SettingsSwitch("Compact tool results", "Use fewer tokens for tables instead of sending JSON.", isOn: $settings.compactResults)
            if page == .general { notifications }
        }
    }

    @ViewBuilder private var notifications: some View {
        @Bindable var persona = host.persona
        SettingsSwitch("Notify me when something needs me", "macOS notifications when Dash isn’t in front.", isOn: $persona.notifications)
        SettingsRow("Tips from \(persona.name)") {
            Picker("Tips", selection: $persona.chattiness) {
                ForEach(Persona.Chattiness.allCases) { Text($0.title).tag($0) }
            }.labelsHidden().frame(width: 240)
        }
    }

    @ViewBuilder private var mascot: some View {
        @Bindable var persona = host.persona
        SettingsGroup(page == .general ? "Mascot and hot key" : "Mascot") {
            SettingsSwitch("Show \(persona.name)", isOn: $persona.mascotVisible)
            SettingsRow("Where it lives") {
                Picker("Where it lives", selection: $persona.place) {
                    ForEach(Persona.Place.allCases) { Text($0.title).tag($0) }
                }.labelsHidden().frame(width: 240)
            }
            SettingsSwitch("Climb onto the frontmost window", "Follows along when you move it.", isOn: $persona.climbsWindows)
                .disabled(persona.place != .desktop)
            SettingsSwitch("Wander around the desktop when idle", "Off while climbing windows.", isOn: $persona.roams)
                .disabled(persona.place != .desktop || persona.climbsWindows)
            SettingsRow("Lost the mascot off screen?") {
                Button("Reset Position") {
                    DashDefaults.shared.set(0.0, forKey: "mascot.offsetX")
                    DashDefaults.shared.set(0.0, forKey: "mascot.offsetY")
                    DesktopMascot.shared.resetPosition()
                }
            }
            SettingsSwitch("Global hot key", "\(GlobalHotKey.description) opens the ask bubble from any app.", isOn: $persona.hotKey)
        }
        if page == .persona { SettingsGroup("Notifications and tips") { notifications } }
    }
}

/// Account status comes from the engine, not from a successful path lookup alone.
private struct EngineSettings: View {
    @Environment(AppSettings.self) private var settings
    @State private var health = DashiiHealth.shared
    private var usage: ClaudeUsage { .shared }

    var body: some View {
        @Bindable var settings = settings
        let status = HealthPanel.status(health)
        SettingsGroup("Dashii setup", spark: true,
                      footer: "Dashii runs with your login. Dash turns off the engine’s own tools, settings and hooks and gives Dashii only Dash’s tools.") {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "sparkle").font(.title2).foregroundStyle(.purple)
                    .frame(width: 38, height: 38).background(.purple.opacity(0.08), in: .rect(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle().fill(HealthPanel.color(status.level)).frame(width: 7, height: 7)
                        Text(settings.isClaudeConfigured ? status.title : "Set up Dashii’s engine").fontWeight(.semibold)
                    }
                    if settings.isClaudeConfigured {
                        Text(status.detail).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 3) {
                        line("Engine", usage.version ?? (settings.isClaudeConfigured ? "Found" : "Not found"))
                        if let auth = usage.auth {
                            line("Account", auth.loggedIn ? auth.email ?? "Logged in" : "Not logged in")
                            if let plan = auth.subscriptionType { line("Plan", plan.capitalized) }
                            if let org = auth.orgName { line("Organization", org) }
                            if let method = auth.authMethod { line("Signed in with", method) }
                        }
                        if let date = usage.refreshedAt { line("Last checked", date.formatted(.relative(presentation: .named))) }
                    }.font(.callout)
                    if let error = usage.error, error != status.detail { Text(error).font(.callout).foregroundStyle(.orange) }
                }
                Spacer(minLength: 0)
                HStack {
                    Button(usage.isRefreshing ? "Checking…" : "Refresh") {
                        Task { await usage.refresh(executable: settings.claudeExecutable) }
                    }.disabled(usage.isRefreshing)
                    Button(health.isTesting ? "Testing…" : "Test Dashii") {
                        Task { await health.test(settings: settings) }
                    }
                    .buttonStyle(.borderedProminent).disabled(health.isTesting || !settings.isClaudeConfigured)
                    .help("Runs a short test that uses a little Dashii usage.")
                }.controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Engine location")
                    Text("Leave empty to search the usual folders.").font(.callout).foregroundStyle(.secondary)
                }
                TextField("Engine location", text: $settings.claudePath,
                          prompt: Text(settings.claudeExecutable.map { "Automatic: \($0.path)" } ?? "Automatic"))
                    .labelsHidden().textFieldStyle(.roundedBorder).font(.callout.monospaced())
            }
        }
        .task {
            if !DashDefaults.isTesting, usage.refreshedAt == nil { await usage.refresh(executable: settings.claudeExecutable) }
        }
    }

    private func line(_ name: String, _ value: String) -> some View {
        GridRow { Text(name).foregroundStyle(.secondary); Text(value).textSelection(.enabled) }
    }
}

private struct AppearanceSettings: View {
    @State private var appearance = Appearance.shared

    var body: some View {
        @Bindable var appearance = appearance
        SettingsGroup("Appearance", footer: "To give one widget its own colour, right-click it and choose Color.") {
            SettingsRow("Mode") {
                HStack(spacing: 12) {
                    ForEach([Appearance.Mode.light, .dark, .system]) { mode in
                        let selected = appearance.mode == mode
                        Button { appearance.mode = mode } label: {
                            VStack(spacing: 4) {
                                HStack(spacing: 0) {
                                    if mode != .dark { Color.white }
                                    if mode != .light { Color(white: 0.13) }
                                }
                                .frame(width: 56, height: 34).clipShape(.rect(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.accentColor : .secondary.opacity(0.3), lineWidth: selected ? 2 : 1))
                                Text(mode == .system ? "Auto" : mode.title).font(.caption)
                            }
                        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            SettingsRow("Accent colour", "Buttons, selections, links and charts.") { swatches("System", $appearance.accentHex) }
            SettingsRow("Widgets", "On cards, widgets stand apart from the page.") {
                Picker("Widgets", selection: $appearance.widgetStyle) {
                    ForEach(Appearance.WidgetStyle.allCases) { Text($0.title).tag($0) }
                }.labelsHidden().frame(width: 220)
            }
            SettingsRow("Card colour") { swatches("Default", $appearance.cardHex) }.disabled(appearance.widgetStyle == .page)
            SettingsRow("Page colour") { swatches("Window", $appearance.pageHex) }
            SettingsRow("Colour strength") {
                Slider(value: $appearance.tintStrength, in: 0.05...1).frame(width: 200).accessibilityLabel("Colour strength")
                Text(appearance.tintStrength, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(width: 40)
            }
            HStack { Spacer(); Button("Reset Appearance", role: .destructive) { appearance.reset() }.controlSize(.small) }
        }
    }

    private func swatches(_ none: String, _ hex: Binding<String?>) -> some View {
        HStack(spacing: 7) {
            Button(none) { hex.wrappedValue = nil }.buttonStyle(.plain)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.primary.opacity(hex.wrappedValue == nil ? 0.08 : 0), in: .capsule)
            ForEach(Appearance.palette, id: \.hex) { color in
                Button { hex.wrappedValue = color.hex } label: {
                    Circle().fill(Color(hex: color.hex) ?? .gray).frame(width: 16, height: 16)
                        .overlay { if hex.wrappedValue == color.hex { Circle().strokeBorder(.primary, lineWidth: 2) } }
                }
                .buttonStyle(.plain).help(color.name).accessibilityLabel(color.name)
            }
            ColorPicker("Other", selection: Binding(get: { hex.wrappedValue.flatMap(Color.init(hex:)) ?? .gray },
                                                     set: { hex.wrappedValue = $0.hexString }), supportsOpacity: false).labelsHidden()
        }
        .fixedSize()
    }
}

/// The Persona card only needs a portrait, not another continuously animating mascot.
private struct DashiiPortrait: View {
    private static let scale = 0.32
    private static let drawing = DashiiPlayer().frame(time: 0, direction: DashiiDirection(clip: .idle, fidgets: false), scale: scale)

    var body: some View {
        let size = DashiiView.size(scale: Self.scale)
        Canvas { context, _ in Self.drawing.replay(in: &context) }
            .frame(width: size.width, height: size.height)
            .accessibilityHidden(true)
    }
}
