import Foundation
import Observation

struct VocabEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var term: String
    var aliases: [String] = []
}

@Observable @MainActor
final class VocabularyStore {
    static let defaultEntries: [VocabEntry] = [
        .init(term: "PromptVoice", aliases: ["prompt voice"]),
        .init(term: "SwiftUI", aliases: ["swift ui"]),
        .init(term: "GitHub", aliases: ["git hub"]),
        .init(term: "TypeScript", aliases: ["type script"]),
        .init(term: "JavaScript", aliases: ["java script"]),
        .init(term: "macOS", aliases: ["mac os", "macos"]),
        .init(term: "Xcode", aliases: ["x code", "ex code"]),
        .init(term: "Next.js", aliases: ["next js", "nextjs"]),
        .init(term: "PostgreSQL", aliases: ["postgres ql", "postgre sql"]),
        .init(term: "GraphQL", aliases: ["graph ql"]),
        .init(term: "Wispr Flow", aliases: ["whisper flow"]),
        .init(term: "Whisper"),
        .init(term: "API"),
        .init(term: "CLI"),
        .init(term: "JSON"),
        .init(term: "SQL"),
        .init(term: "React")
    ]

    private static let key = "CustomVocabulary"
    private let defaults: UserDefaults
    private(set) var entries: [VocabEntry] {
        didSet {
            if let data = try? JSONEncoder().encode(entries) {
                defaults.set(data, forKey: Self.key)
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([VocabEntry].self, from: $0)
        } ?? Self.defaultEntries
    }

    @discardableResult
    func add(rawInput: String) -> Bool {
        let parts = rawInput.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let term = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return false }

        let index = entries.firstIndex { $0.term.caseInsensitiveCompare(term) == .orderedSame }
        var entry = index.map { entries[$0] } ?? VocabEntry(term: term)
        entry.term = term
        if parts.count == 2 {
            var seen = Set(entry.aliases.map { $0.lowercased() })
            seen.insert(term.lowercased())
            for value in parts[1].split(separator: ",") {
                let alias = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !alias.isEmpty, seen.insert(alias.lowercased()).inserted {
                    entry.aliases.append(alias)
                }
            }
        }
        if let index {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        return true
    }

    func remove(id: UUID) {
        entries.removeAll { $0.id == id }
    }

    func resetDefaults() {
        entries = Self.defaultEntries
    }

    var whisperPrompt: String {
        var prompt = ""
        for entry in entries {
            let addition = prompt.isEmpty ? entry.term : ", " + entry.term
            guard prompt.count + addition.count <= 420 else { break }
            prompt += addition
        }
        return prompt
    }

    nonisolated static func apply(_ entries: [VocabEntry], to text: String, includeAliases: Bool = true) -> String {
        guard !entries.isEmpty, !text.isEmpty else { return text }
        let patterns = entries.flatMap { entry in
            ((includeAliases ? entry.aliases : []) + [entry.term]).map { (pattern: $0, canonical: entry.term) }
        }.sorted { $0.pattern.count > $1.pattern.count }

        // Match the original once per pattern so replacements cannot trigger other aliases.
        let range = NSRange(text.startIndex..., in: text)
        var occupied = IndexSet()
        var edits: [(range: NSRange, value: String)] = []
        for (pattern, canonical) in patterns {
            let literal = pattern.split(whereSeparator: \.isWhitespace)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"\s+"#)
            guard !literal.isEmpty, let regex = try? NSRegularExpression(
                pattern: #"(?<![A-Za-z0-9_])"# + literal + #"(?![A-Za-z0-9_])"#,
                options: .caseInsensitive
            ) else { continue }
            let template = NSRegularExpression.escapedTemplate(for: canonical)
            for match in regex.matches(in: text, range: range) {
                let span = match.range.location..<NSMaxRange(match.range)
                guard !occupied.intersects(integersIn: span) else { continue }
                occupied.insert(integersIn: span)
                let value = regex.replacementString(for: match, in: text, offset: 0, template: template)
                edits.append((match.range, value))
            }
        }
        let result = NSMutableString(string: text)
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: edit.range, with: edit.value)
        }
        return result as String
    }
}
