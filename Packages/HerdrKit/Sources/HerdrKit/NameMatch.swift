import Foundation

/// How ⌘K matches a query against a name. A space, a dash, an underscore, a dot, a slash
/// and a colon all separate words alike, so `ckl pi` finds `ckl-pi`; every word of the
/// query has to appear in the name, in any order, as part of a word or all of it.
public enum NameMatch {
    private static let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_./:"))

    public static func matches(query: String, in name: String) -> Bool {
        let wanted = words(of: query)
        guard !wanted.isEmpty else { return true }
        let haystack = words(of: name).joined(separator: " ")
        return wanted.allSatisfy { haystack.contains($0) }
    }

    private static func words(of text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: separators)
            .filter { !$0.isEmpty }
    }
}
