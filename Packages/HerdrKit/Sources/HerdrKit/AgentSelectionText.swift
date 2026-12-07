import Foundation

/// Text copied from an agent's pane. Claude Code draws its answers two columns in, and a
/// quoted passage behind a vertical bar; copying drops both so the text pastes as written.
public enum AgentSelectionText {
    private static let gutter = "  "
    /// The bar Claude Code puts in front of every line of a quote.
    private static let quoteBar: Character = "▎"

    /// - A selection whose first line is a quote (a bar, after any spaces) loses the bar and
    ///   the one space after it from every line that has one.
    /// - Otherwise, and for any line without a bar, the two-column gutter comes off every line
    ///   that starts with it. Lines with less indentation (a marker line, a selection begun
    ///   mid-line) stay as they are, and deeper indentation keeps its extra columns, so lists
    ///   and code keep their shape.
    public static func trimmingGutter(_ text: String) -> String {
        guard text.contains(gutter) || text.contains(quoteBar) else { return text }
        // Not `split(separator: "\n")`: Swift reads "\r\n" as one character, which that never matches.
        let lines = text.components(separatedBy: "\n")
        let isQuote = lines.first.map(startsWithBar) ?? false
        return lines
            .map { line in
                if isQuote, startsWithBar(line) { return withoutBar(line) }
                return line.hasPrefix(gutter) ? String(line.dropFirst(gutter.count)) : line
            }
            .joined(separator: "\n")
    }

    private static func startsWithBar(_ line: String) -> Bool {
        line.drop { $0 == " " }.first == quoteBar
    }

    private static func withoutBar(_ line: String) -> String {
        var rest = line.drop { $0 == " " }.dropFirst()
        if rest.first == " " { rest = rest.dropFirst() }
        return String(rest)
    }
}
