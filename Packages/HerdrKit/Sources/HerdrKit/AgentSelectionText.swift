import Foundation

/// Text copied from an agent's pane. Claude Code draws its answers two columns in,
/// so a selection carries two spaces in front of every line; copying drops them.
public enum AgentSelectionText {
    private static let gutter = "  "

    /// Removes the two-column gutter from every line that starts with it. Lines with
    /// less indentation (a marker line, a selection begun mid-line) stay as they are,
    /// and deeper indentation keeps its extra columns, so lists and code keep their shape.
    public static func trimmingGutter(_ text: String) -> String {
        guard text.contains(gutter) else { return text }
        // Not `split(separator: "\n")`: Swift reads "\r\n" as one character, which that never matches.
        return text
            .components(separatedBy: "\n")
            .map { $0.hasPrefix(gutter) ? String($0.dropFirst(gutter.count)) : $0 }
            .joined(separator: "\n")
    }
}
