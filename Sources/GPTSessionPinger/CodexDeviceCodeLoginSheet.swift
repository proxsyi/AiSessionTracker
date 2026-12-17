import AppKit
import SwiftUI

struct CodexDeviceCodeCopyFeedback {
    private(set) var copiedCode: String?

    mutating func copy(_ code: String, write: (String) -> Bool) -> Bool {
        copiedCode = write(code) ? code : nil
        return copiedCode != nil
    }

    func isCopied(_ code: String) -> Bool { copiedCode == code }
    mutating func reset() { copiedCode = nil }
}

struct CodexDeviceCodeLoginSheet: View {
    @ObservedObject var coordinator: CodexDeviceCodeLoginCoordinator
    let onClose: () -> Void
    @State private var copyFeedback = CodexDeviceCodeCopyFeedback()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeCode: String? {
        if case let .awaitingVerification(code, _) = coordinator.state { return code }
        return nil
    }

    init(
        coordinator: CodexDeviceCodeLoginCoordinator,
        onClose: @escaping () -> Void = {}
    ) {
        self.coordinator = coordinator
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Connect ChatGPT")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Sign in through Codex's secure device-code flow. Your existing browser cookies are not used.")
                        .font(.system(size: 11))
                        .foregroundStyle(GPTTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }

            Divider()
            HStack {
                Spacer()
                if coordinator.isBusy {
                    Button("Cancel") {
                        coordinator.cancel()
                        onClose()
                    }
                    .trackerGhostButton()
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("codex-device-login-cancel")
                } else if case .connected = coordinator.state {
                    Button("Done", action: onClose)
                        .trackerPrimaryButton(accent: GPTTheme.accent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Try again") { coordinator.connect() }
                        .trackerPrimaryButton(accent: GPTTheme.accent)
                    Button("Close", action: onClose)
                        .trackerGhostButton()
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
        .frame(width: 440, height: 340)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(GPTTheme.accent)
        .onAppear {
            switch coordinator.state {
            case .idle, .savedCredentials: coordinator.connect()
            default: break
            }
        }
        .onChange(of: activeCode) { _ in copyFeedback.reset() }
        .onDisappear {
            copyFeedback.reset()
            coordinator.cancel()
        }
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
                Text("If OpenAI can’t authorize the device, check Settings → Security → Enable device code authorization in ChatGPT, or cancel and use Browser sign-in instead.")
                    .font(.caption)
                    .foregroundStyle(GPTTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        _ = copyFeedback.copy(userCode) { original in
                            NSPasteboard.general.clearContents()
                            return NSPasteboard.general.setString(original, forType: .string)
                        }
                    }
                    if copyFeedback.isCopied(userCode), let app = NSApp {
                        NSAccessibility.post(element: app, notification: .announcementRequested,
                            userInfo: [.announcement: "Code copied", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(userCode)
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                        Spacer(minLength: 8)
                        if copyFeedback.isCopied(userCode) {
                            Label("Copied", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(GPTTheme.accent)
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        } else {
                            Label("Copy code", systemImage: "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(GPTTheme.textSecondary)
                                .transition(.opacity)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .trackerGhostButton()
                .accessibilityLabel("Copy device code")
                .accessibilityValue(copyFeedback.isCopied(userCode) ? "Copied" : userCode)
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
    @State private var browserInstructions = false
    @State private var browserStatus: String?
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
                DisclosureGroup("Browser sign-in (no device code)", isExpanded: $browserInstructions) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Copy the command, run it in Terminal on this Mac, and sign in in your browser. Then check the connection here. This does not use your normal Codex profile.")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Copy sign-in command") {
                                do {
                                    let command = try coordinator.prepareBrowserLoginCommand()
                                    onAccountChange()
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(command, forType: .string)
                                    browserStatus = "Copied. Paste into Terminal, then finish in your browser."
                                } catch {
                                    browserStatus = "Couldn’t prepare browser sign-in. Check that the official Codex CLI is installed."
                                }
                            }
                            Button("Check connection") {
                                coordinator.refreshLocalStatus()
                                browserStatus = hasProfile
                                    ? "Dedicated credentials found. Scheduling verifies the account separately."
                                    : "No dedicated credentials yet. Finish browser sign-in, then check again."
                            }
                        }
                        if let browserStatus { Text(browserStatus).font(.caption) }
                    }
                    .padding(.top, 5)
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
