import Foundation
import SwiftUI

/// The Settings window renders pending values without changing runtime defaults.
@MainActor
final class RustPreviewSettingsPreferencesDraft: ObservableObject {
    private enum Value: Equatable {
        case flag(Bool), text(String), thresholds(Set<Int>)
        var persisted: Any {
            switch self {
            case .flag(let value): value
            case .text(let value): value
            case .thresholds(let value): value.sorted()
            }
        }
    }

    @Published private var pending: [String: Value] = [:]

    var hasChanges: Bool { !pending.isEmpty }

    func bool(_ key: String, saved: @escaping () -> Bool) -> Binding<Bool> {
        Binding {
            if case .flag(let value) = self.pending[key] { return value }
            return saved()
        } set: { self.stage(.flag($0), insteadOf: .flag(saved()), for: key) }
    }

    func string(_ key: String, saved: @escaping () -> String) -> Binding<String> {
        Binding {
            if case .text(let value) = self.pending[key] { return value }
            return saved()
        } set: { self.stage(.text($0), insteadOf: .text(saved()), for: key) }
    }

    func thresholds(_ key: String, saved: @escaping () -> Set<Int>) -> Binding<Set<Int>> {
        Binding {
            if case .thresholds(let value) = self.pending[key] { return value }
            return saved()
        } set: { self.stage(.thresholds($0), insteadOf: .thresholds(saved()), for: key) }
    }

    private func stage(_ value: Value, insteadOf original: Value, for key: String) {
        pending[key] = value == original ? nil : value
    }

    func commit(to defaults: UserDefaults) {
        for (key, value) in pending { defaults.set(value.persisted, forKey: key) }
        reset()
    }

    func reset() { pending.removeAll() }
}
