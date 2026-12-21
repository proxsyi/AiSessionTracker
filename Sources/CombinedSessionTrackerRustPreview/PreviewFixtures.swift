import CodexParityHarness
import Foundation

/// The fixed fixture displayed by the Rust preview. Provider/scenario
/// switching is intentionally not exposed in the review UI.
enum PreviewFixtures {
    static let nowUnix: Int64 = 1797000000

    static let codexJSON = """
    {
      "scenario": "fixture readings, web slightly behind",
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

    static func codexFixture() throws -> CodexParityFixture {
        try JSONDecoder().decode(CodexParityFixture.self, from: Data(codexJSON.utf8))
    }

    /// Claude has no Rust path yet, so this is a fixed stand-in for its
    /// shipped web reading: rounded session and weekly percent with resets.
    static let claude = ClaudeFixture(
        plan: "Max", sessionPercent: 34, weeklyPercent: 12,
        sessionResetsAtUnix: 1797012000, weeklyResetsAtUnix: 1797600000
    )
}

struct ClaudeFixture: Equatable {
    var plan: String
    var sessionPercent: Int
    var weeklyPercent: Int
    var sessionResetsAtUnix: Int64
    var weeklyResetsAtUnix: Int64
}
