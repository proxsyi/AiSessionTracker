import SwiftUI

struct SIWCModelCatalogPresentation: Equatable {
    let models: [SIWCModel]
    let title = "Model catalog"
    let notice = "Catalog discovery does not guarantee account access or successful use. The scheduled request is authoritative."

    init(models: [SIWCModel]) {
        self.models = models
    }
}

struct SIWCConnectionSettings: View {
    @StateObject private var flow: SIWCOAuthFlow
    private let fixtureOnly: Bool
    @State private var message: String?
    @State private var busy = false

    init(fixtureOnly: Bool = false) {
        self.fixtureOnly = fixtureOnly
        _flow = StateObject(wrappedValue: fixtureOnly ? SIWCFixtureProvider.makeFlow() : SIWCOAuthFlow.shared)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("ChatGPT plan connection").font(.system(size: 12, weight: .semibold))
                    Text(status).font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 8) {
                switch flow.state {
                case .disconnected, .error:
                    action(fixtureOnly ? "Run connection demo" : "Continue with ChatGPT", primary: true) { await run { _ = try await flow.connect() } }
                case .connected:
                    action("Verify") { _ = try await flow.verify() }
                    action("Reconnect") { _ = try await flow.reconnect() }
                    action("Disconnect", destructive: true) { try await flow.disconnect() }
                case .connecting, .reconnecting, .verifying, .disconnecting:
                    EmptyView()
                }
            }
            if case .connected = flow.state, !flow.planUsageEnabled {
                action("Enable plan use", primary: true) { await run { _ = try await flow.enablePlanUse() } }
            }
            if let message { Text(message).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if flow.planUsageEnabled && !flow.models.isEmpty {
                Picker(modelCatalog.title, selection: modelSelection) {
                    Text("Choose a model").tag("")
                    ForEach(modelCatalog.models) { model in
                        Text("\(model.displayName) · \(model.slug)").tag(model.slug)
                    }
                }
                .pickerStyle(.menu)
                .font(.system(size: 10))
                Text(fixtureOnly
                     ? "Offline fixture models are kept in memory."
                     : modelCatalog.notice)
                    .font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(fixtureOnly
                 ? "Offline demo only: fake provider responses; no browser, account, network, or Keychain access."
                 : "Plan-connection tokens are stored in Keychain. Disconnect clears tokens but retains the provider registration ID for reconnect; the website-session usage display is unchanged.")
                .font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modelCatalog: SIWCModelCatalogPresentation {
        SIWCModelCatalogPresentation(models: flow.models)
    }

    private var modelSelection: Binding<String> {
        Binding(
            get: { flow.selectedModelSlug ?? "" },
            set: { slug in
                guard !slug.isEmpty else { return }
                do { try flow.selectModel(slug: slug) }
                catch { message = error.localizedDescription }
            }
        )
    }

    private var status: String {
        switch flow.state {
        case .disconnected: return "Not connected"
        case .connecting: return "Opening secure sign-in…"
        case .connected:
            return flow.planUsageEnabled ? "Connected and verified · plan use enabled" : "Signed in and verified · plan use not enabled"
        case .verifying: return "Verifying connection…"
        case .reconnecting: return "Reconnecting…"
        case .disconnecting: return "Disconnecting…"
        case .error(let detail): return detail
        }
    }

    @ViewBuilder private func action(_ title: String, primary: Bool = false, destructive: Bool = false, operation: @escaping () async throws -> Void) -> some View {
        Group {
            if primary { Button(title) { Task { await run(operation) } }.gptPrimaryButton() }
            else if destructive { Button(title) { Task { await run(operation) } }.gptGhostButton() }
            else { Button(title) { Task { await run(operation) } }.gptGhostButton() }
        }.disabled(busy)
    }

    @MainActor private func run(_ operation: @escaping () async throws -> Void) async {
        busy = true; message = nil
        do { try await operation() }
        catch { message = error.localizedDescription }
        busy = false
    }
}
