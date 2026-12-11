import CodexParityHarness
import Foundation

/// Fixture payloads compiled into the preview. The two Codex scenarios are
/// copies of `docs/codex-parity-fixtures/*.json`; a test keeps them equal.
enum PreviewScenario: String, CaseIterable, Identifiable {
    case freshRust = "Fresh Rust readings"
    case staleRust = "Stale Rust readings"

    var id: String { rawValue }

    var codexJSON: String {
        switch self {
        case .freshRust:
            return """
            {
              "scenario": "fresh Rust readings, web slightly behind",
              "nowUnix": 1797000000,
              "rust": {
                "readings": [
                  { "window": "session", "remainingPercent": 58.0, "resetsAtUnix": 1797009000, "observedAtUnix": 1796999700 },
                  { "window": "weekly", "remainingPercent": 81.0, "resetsAtUnix": 1797500000, "observedAtUnix": 1796999700 }
                ],
                "snapshot": {
                  "limitReached": false,
                  "planType": "plus",
                  "credits": { "hasCredits": true, "unlimited": false, "balance": "12.50" },
                  "observedAtUnix": 1796999700
                }
              },
              "web": {
                "session": { "usedPercent": 40, "resetsAtUnix": 1797009000, "isBlocked": false },
                "weekly": { "usedPercent": 19, "resetsAtUnix": 1797500000, "isBlocked": false },
                "snapshot": { "limitReached": false, "planType": "plus", "credits": null }
              }
            }
            """
        case .staleRust:
            return """
            {
              "scenario": "stale Rust readings fall back to web per field",
              "nowUnix": 1797000000,
              "rust": {
                "readings": [
                  { "window": "session", "remainingPercent": 0.0, "resetsAtUnix": 1797009000, "observedAtUnix": 1796990000 },
                  { "window": "weekly", "remainingPercent": 81.0, "resetsAtUnix": null, "observedAtUnix": 1796999700 }
                ],
                "snapshot": {
                  "limitReached": true,
                  "planType": "pro",
                  "credits": null,
                  "observedAtUnix": 1796990000
                }
              },
              "web": {
                "session": { "usedPercent": 62, "resetsAtUnix": 1797008000, "isBlocked": false },
                "weekly": { "usedPercent": 25, "resetsAtUnix": 1797500000, "isBlocked": true },
                "snapshot": { "limitReached": false, "planType": "plus", "credits": { "hasCredits": false, "unlimited": false, "balance": null } }
              }
            }
            """
        }
    }

    func codexFixture() throws -> CodexParityFixture {
        try JSONDecoder().decode(CodexParityFixture.self, from: Data(codexJSON.utf8))
    }

    /// Claude has no Rust path yet, so its fixture is a fixed stand-in for the
    /// shipped web reading: rounded session and weekly percent with resets.
    var claude: ClaudeFixture {
        switch self {
        case .freshRust:
            return ClaudeFixture(plan: "Max", sessionPercent: 34, weeklyPercent: 12,
                                 sessionResetsAtUnix: 1797012000, weeklyResetsAtUnix: 1797600000)
        case .staleRust:
            return ClaudeFixture(plan: "Pro", sessionPercent: 100, weeklyPercent: 71,
                                 sessionResetsAtUnix: 1797006000, weeklyResetsAtUnix: 1797550000)
        }
    }

    /// ChatGPT is manual-ping only and has no five-hour window. One fixed
    /// counter stands in for its web-sourced display.
    var chatGPT: ChatGPTFixture {
        ChatGPTFixture(plan: "Plus", messagePercent: self == .freshRust ? 22 : 80)
    }

    var nowUnix: Int64 { 1797000000 }
}

struct ClaudeFixture: Equatable {
    var plan: String
    var sessionPercent: Int
    var weeklyPercent: Int
    var sessionResetsAtUnix: Int64
    var weeklyResetsAtUnix: Int64
}

struct ChatGPTFixture: Equatable {
    var plan: String
    var messagePercent: Int
}
