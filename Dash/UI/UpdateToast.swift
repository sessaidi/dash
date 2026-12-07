import SwiftUI

/// Top right of the window when a newer Dash is out, found by the updater's own checks: install
/// it now, or close it until the next release (the menu bar item keeps its dot meanwhile).
struct UpdateToast: View {
    @State private var updater = Updater.shared
    @Environment(ExtensionHost.self) private var host
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        ZStack {
            if let release = updater.toastRelease {
                card(release)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: updater.toastRelease)
    }

    private func card(_ release: Updater.Release) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 6) {
                Text("Dash \(release.version) is available").font(.callout.weight(.semibold))
                detail
                if !updater.isInstalling { actions(release) }
            }
            Spacer(minLength: 0)
            if !updater.isInstalling {
                Button("Later", systemImage: "xmark") { updater.dismissToast() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Hide until the next release")
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
        .padding(16)
    }

    @ViewBuilder private var detail: some View {
        if case .installing(let step) = updater.state {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(step).font(.caption).foregroundStyle(.secondary)
            }
        } else if let error = updater.installError {
            Text(error).font(.caption).foregroundStyle(.orange).lineLimit(3)
        } else {
            Text("You have \(updater.currentVersion).").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func actions(_ release: Updater.Release) -> some View {
        HStack(spacing: 8) {
            if updater.canInstall {
                Button(updater.installError == nil ? "Install and Relaunch" : "Try Again") {
                    Task { await updater.install(release) }
                }
                .buttonStyle(.borderedProminent)
            }
            Button(release.notes.isEmpty ? "Details…" : "What's New…") {
                host.settingsTab = "updates"
                NSApp.activate()
                openSettings()
            }
        }
        .controlSize(.small)
    }
}
