import Foundation

/// A class-based recommendation, not a measurement of remaining allowance or
/// a guarantee about the cost of a particular prompt. Only rank advertised IDs.
enum TerminalModelClassOrder {
    struct Choice: Identifiable, Equatable {
        let id: String
        let title: String
        let canonicalID: String

        init(id: String, title: String, canonicalID: String? = nil) {
            self.id = id
            self.title = title
            self.canonicalID = canonicalID ?? id
        }
    }

    enum Provider {
        case claude, codex

        var classes: [String] {
            switch self {
            case .claude: ["Haiku", "Sonnet", "Opus"]
            case .codex: ["Luna", "Terra", "Sol", "Astra"]
            }
        }
    }

    struct Group: Identifiable, Equatable {
        let title: String
        let choices: [Choice]
        var id: String { title }
    }

    static func grouped(_ choices: [Choice], provider: Provider) -> [Group] {
        let classes = provider.classes
        let asParts: (Choice) -> [Substring] = { $0.canonicalID.lowercased().split(separator: "-") }
        func family(_ choice: Choice) -> Int {
            let parts = asParts(choice)
            let identifier: Substring?
            switch provider {
            case .claude:
                identifier = parts.first == "claude" && parts.count >= 3 ? parts[1] : nil
            case .codex:
                identifier = parts.first == "gpt" && parts.count == 3 && Int(parts[1].split(separator: ".").first ?? "") != nil
                    ? parts[2] : nil
            }
            return classes.firstIndex { $0.lowercased() == identifier.map(String.init) } ?? classes.count
        }
        func version(_ choice: Choice) -> [Int] {
            let parts = asParts(choice)
            let digits: [Substring]
            switch provider {
            case .claude: digits = Array(parts.dropFirst(2).prefix(3))
            case .codex: digits = parts.count >= 2 ? parts[1].split(separator: ".") : []
            }
            let components = digits.prefix(3).compactMap { Int($0) }.filter { (0...999).contains($0) }
            return Array((components + [0, 0, 0]).prefix(3))
        }
        return (classes + ["Unranked"]).enumerated().compactMap { index, name in
            let matching = choices.filter { family($0) == index }.sorted { a, b in
                let lhs = version(a)
                let rhs = version(b)
                if lhs != rhs { return lhs.lexicographicallyPrecedes(rhs) }
                if a.canonicalID == b.canonicalID, (a.id == "default") != (b.id == "default") {
                    return a.id != "default"
                }
                return a.id < b.id
            }
            return matching.isEmpty ? nil : Group(title: name, choices: matching)
        }
    }
}
