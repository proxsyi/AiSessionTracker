import Foundation

/// Shared menu-bar reset wording for provider-reported usage windows.
public enum TrackerUsageResetText {
    public static func detail(for reset: Date?, now: Date, missing: String? = nil) -> String? {
        guard let reset else { return missing }
        let time = reset.formatted(date: .omitted, time: .shortened)
        if reset.timeIntervalSince(now) > 86_400 {
            return "Resets on \(reset.formatted(date: .abbreviated, time: .omitted)) at \(time)"
        }
        return "Resets at \(time)"
    }
}
