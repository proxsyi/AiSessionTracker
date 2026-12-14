/// Shared display names and order; callers only pass model-reported IDs.
public enum TrackerCLIReasoningEffort {
    public static let order = ["low", "medium", "high", "xhigh", "max"]

    public static func label(_ id: String) -> String {
        switch id {
        case "xhigh": "Extra high"
        case "max": "Maximum"
        default: id.capitalized
        }
    }
}
