import AppKit
import SwiftUI

struct CodexDeviceCodeLoginSheet: View {
    @ObservedObject var coordinator: CodexDeviceCodeLoginCoordinator
    let onClose: () -> Void

    init(
        coordinator: CodexDeviceCodeLoginCoordinator,
        onClose: @escaping () -> Void = {}
    ) {
        self.coordinator = coordinator
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect ChatGPT")
                .font(.system(size: 16, weight: .semibold))
            Text("Sign in through Codex's secure device-code flow. Your existing browser cookies are not used.")
                .font(.system(size: 11))
                .foregroundStyle(GPTTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            content

            HStack {
                Spacer()
                if coordinator.isBusy {
                    Button("Cancel") {
                        coordinator.cancel()
                        onClose()
                    }
                    .trackerGhostButton()
                } else if case .connected = coordinator.state {
                    Button("Done", action: onClose)
                        .trackerPrimaryButton(accent: GPTTheme.accent)
                } else {
                    Button("Try again") { coordinator.connect() }
                        .trackerPrimaryButton(accent: GPTTheme.accent)
                    Button("Close", action: onClose)
                        .trackerGhostButton()
                }
            }
        }
        .padding(22)
        .frame(minWidth: 360, idealWidth: 400, maxWidth: 440, minHeight: 210)
        .tint(GPTTheme.accent)
        .onAppear {
            switch coordinator.state {
            case .idle, .savedCredentials: coordinator.connect()
            default: break
            }
        }
        .onDisappear { coordinator.cancel() }
    }

    @ViewBuilder
    private var content: some View {
        switch coordinator.state {
        case .idle, .savedCredentials, .starting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Preparing sign-in…")
                    .font(.system(size: 11))
                    .foregroundStyle(GPTTheme.textSecondary)
            }
        case let .awaitingVerification(userCode, verificationURL):
            VStack(alignment: .leading, spacing: 10) {
                Text("Open the verification page, then enter this code:")
                    .font(.system(size: 11))
                    .foregroundStyle(GPTTheme.textSecondary)
                Text(userCode)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .accessibilityIdentifier("codex-device-login-code")
                Button("Open verification page") {
                    NSWorkspace.shared.open(verificationURL)
                }
                .trackerPrimaryButton(accent: GPTTheme.accent)
                .accessibilityIdentifier("codex-device-login-open")
            }
        case let .connected(planType, usageBasedBilling):
            VStack(alignment: .leading, spacing: 5) {
                Text("Account verified")
                    .font(.system(size: 12, weight: .medium))
                Text("\(planType.replacingOccurrences(of: "_", with: " ").capitalized)\(usageBasedBilling ? " · usage-based billing" : "")")
                    .font(.system(size: 11))
                    .foregroundStyle(GPTTheme.textSecondary)
            }
        case let .failed(message):
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .cancelled:
            Text("Sign-in cancelled.")
                .font(.system(size: 11))
                .foregroundStyle(GPTTheme.textSecondary)
        }
    }
}

/// Self-serve sign-in for the combined app's separate terminal ping profile.
public struct CodexTerminalProfileConnectView: View {
    @StateObject private var coordinator = CodexDeviceCodeLoginCoordinator.production()
    @State private var showing = false
    let onAccountChange: () -> Void

    public init(onAccountChange: @escaping () -> Void) {
        self.onAccountChange = onAccountChange
    }

    private var hasProfile: Bool {
        switch coordinator.state {
        case .savedCredentials, .connected: return true
        default: return false
        }
    }

    public var body: some View {
        GroupBox("Codex ping account") {
            VStack(alignment: .leading, spacing: 7) {
                Text(hasProfile ? "Dedicated profile connected." : "Connect the separate profile used only for pings.")
                HStack {
                    Button(hasProfile ? "Reconnect" : "Connect Codex") {
                        // Stop a scheduled slot while the user is replacing its account.
                        onAccountChange()
                        showing = true
                    }
                    if hasProfile {
                        Button("Disconnect") {
                            onAccountChange()
                            coordinator.disconnect()
                        }
                    }
                }
            }
        }
        .onAppear { coordinator.refreshLocalStatus() }
        .sheet(isPresented: $showing) {
            CodexDeviceCodeLoginSheet(coordinator: coordinator) { showing = false }
        }
        .onChange(of: coordinator.state) { state in
            if case .connected = state { onAccountChange() }
        }
    }
}
