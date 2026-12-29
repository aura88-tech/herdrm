import Foundation

/// The block structure of a chat message's markdown: what the phone's chat
/// draws as paragraphs, headings, code, lists, quotes and tables. Inline
/// markup (bold, links, code spans) stays in the text for the view to render.
///
/// This is not a full CommonMark parser. It covers what coding agents write:
/// fenced code, ATX headings, bullet and numbered lists (nested by
/// indentation), `>` quotes, GFM pipe tables and horizontal rules.
public indirect enum MarkdownBlock: Equatable, Sendable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case code(String)
    case list([ListItem])
    case quote([MarkdownBlock])
    case table(Table)
    case rule

    public struct ListItem: Equatable, Sendable {
        /// "•" for a bullet, or the source's number with its dot: "3.".
        public let marker: String
        /// Nesting depth, 0 for the outermost items.
        public let indent: Int
        public var text: String

        public init(marker: String, indent: Int, text: String) {
            self.marker = marker
            self.indent = indent
            self.text = text
        }
    }

    public struct Table: Equatable, Sendable {
        public enum Alignment: Equatable, Sendable { case leading, center, trailing }

        public let header: [String]
        public let alignments: [Alignment]
        /// Every row has exactly `header.count` cells.
        public let rows: [[String]]

        public init(header: [String], alignments: [Alignment], rows: [[String]]) {
            self.header = header
            self.alignments = alignments
            self.rows = rows
        }
    }

    public static func parse(_ text: String) -> [MarkdownBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        return parse(lines: lines)
    }

    // MARK: - Blocks

    private static func parse(lines: [String]) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var i = 0

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flush()
                i += 1
                var code: [String] = []
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[i])
                    i += 1
                }
                i += 1 // the closing fence; or past the end when it never closed
                blocks.append(.code(code.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flush()
                i += 1
                continue
            }

            if let head = parseHeading(trimmed) {
                flush()
                blocks.append(head)
                i += 1
                continue
            }

            if isRule(trimmed) {
                flush()
                blocks.append(.rule)
                i += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flush()
                var inner: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var rest = Substring(t).dropFirst()
                    if rest.first == " " { rest = rest.dropFirst() }
                    inner.append(String(rest))
                    i += 1
                }
                blocks.append(.quote(parse(lines: inner)))
                continue
            }

            if let parsed = parseTable(lines, at: i) {
                flush()
                blocks.append(.table(parsed.table))
                i = parsed.next
                continue
            }

            // "2024. was a year" in the middle of a sentence is not a list: only
            // a bullet, or a list that starts at 1, may interrupt a paragraph.
            if let first = listItem(line), paragraph.isEmpty || first.marker == "•" || first.marker == "1." || first.marker == "1)" {
                flush()
                var items: [ListItem] = []
                var depths: [Int] = [] // the raw indents of the open levels
                // Switching between bullets and numbers at the outer level starts a new list.
                let firstIsBullet = first.marker == "•"
                func continuesList(_ raw: RawItem) -> Bool {
                    (raw.marker == "•") == firstIsBullet || raw.indent > (depths.first ?? 0)
                }
                while i < lines.count {
                    let current = lines[i]
                    let currentTrimmed = current.trimmingCharacters(in: .whitespaces)
                    if currentTrimmed.isEmpty {
                        // A blank line keeps the list going only if another item follows.
                        var next = i
                        while next < lines.count, lines[next].trimmingCharacters(in: .whitespaces).isEmpty { next += 1 }
                        if next < lines.count, let raw = listItem(lines[next]), continuesList(raw) {
                            i = next
                            continue
                        }
                        break
                    }
                    if let raw = listItem(current) {
                        if !items.isEmpty, !continuesList(raw) { break }
                        while let last = depths.last, raw.indent < last { depths.removeLast() }
                        if depths.last != raw.indent { depths.append(raw.indent) }
                        items.append(ListItem(marker: raw.marker, indent: depths.count - 1, text: raw.text))
                        i += 1
                        continue
                    }
                    // An indented line under an item continues its text.
                    if (current.hasPrefix(" ") || current.hasPrefix("\t")), !items.isEmpty,
                       !currentTrimmed.hasPrefix("```"), !currentTrimmed.hasPrefix(">"), parseHeading(currentTrimmed) == nil {
                        items[items.count - 1].text += "\n" + currentTrimmed
                        i += 1
                        continue
                    }
                    break
                }
                blocks.append(.list(items))
                continue
            }

            paragraph.append(line)
            i += 1
        }
        flush()
        return blocks
    }

    private static func parseHeading(_ trimmed: String) -> MarkdownBlock? {
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " else { return nil }
        return .heading(level: hashes, text: rest.trimmingCharacters(in: .whitespaces))
    }

    /// `---`, `***` or `___` (three or more, spaces allowed between).
    private static func isRule(_ trimmed: String) -> Bool {
        let marks = trimmed.filter { !$0.isWhitespace }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    // MARK: - Lists

    private struct RawItem {
        let indent: Int
        let marker: String
        let text: String
    }

    private static func listItem(_ line: String) -> RawItem? {
        var indent = 0
        var index = line.startIndex
        while index < line.endIndex, line[index] == " " || line[index] == "\t" {
            indent += line[index] == "\t" ? 4 : 1
            index = line.index(after: index)
        }
        let rest = line[index...]
        if isRule(rest.trimmingCharacters(in: .whitespaces)) { return nil }

        if let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            let text = rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
            return RawItem(indent: indent, marker: "•", text: text)
        }

        let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
        if (1...9).contains(digits.count) {
            let after = rest.dropFirst(digits.count)
            if let mark = after.first, mark == "." || mark == ")", after.dropFirst().first == " " {
                let text = after.dropFirst(2).trimmingCharacters(in: .whitespaces)
                return RawItem(indent: indent, marker: "\(digits)\(mark)", text: text)
            }
        }
        return nil
    }

    // MARK: - Tables

    /// A GFM table starting at `start`: a header row, a `---|:---:` delimiter
    /// row with as many cells, then body rows until a blank or pipe-less line.
    private static func parseTable(_ lines: [String], at start: Int) -> (table: Table, next: Int)? {
        guard start + 1 < lines.count, lines[start].contains("|") else { return nil }
        let header = splitRow(lines[start])
        guard !header.isEmpty,
              let alignments = delimiterRow(lines[start + 1]),
              alignments.count == header.count else { return nil }

        var rows: [[String]] = []
        var next = start + 2
        while next < lines.count {
            let trimmed = lines[next].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || !trimmed.contains("|") { break }
            var cells = splitRow(lines[next])
            if cells.count < header.count {
                cells += Array(repeating: "", count: header.count - cells.count)
            } else if cells.count > header.count {
                cells = Array(cells.prefix(header.count))
            }
            rows.append(cells)
            next += 1
        }
        return (Table(header: header, alignments: alignments, rows: rows), next)
    }

    /// The cells of one table row. A pipe inside a code span, or written `\|`,
    /// belongs to the cell; the outer pipes are optional.
    static func splitRow(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        let characters = Array(text)

        var cells: [String] = []
        var current = ""
        var inCode = false
        var index = 0
        while index < characters.count {
            let c = characters[index]
            if c == "\\", index + 1 < characters.count, characters[index + 1] == "|" {
                current.append("|")
                index += 2
                continue
            }
            if c == "`" { inCode.toggle() }
            if c == "|", !inCode {
                cells.append(current)
                current = ""
                index += 1
                continue
            }
            current.append(c)
            index += 1
        }
        // What follows the last pipe is a cell, unless it is blank (a closing pipe).
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { cells.append(current) }
        return cells.map(cleanCell)
    }

    private static func cleanCell(_ cell: String) -> String {
        var text = cell.trimmingCharacters(in: .whitespaces)
        for br in ["<br>", "<br/>", "<br />", "<BR>"] {
            text = text.replacingOccurrences(of: br, with: "\n")
        }
        return text
    }

    private static func delimiterRow(_ line: String) -> [Table.Alignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        let cells = splitRow(trimmed)
        guard !cells.isEmpty else { return nil }
        var result: [Table.Alignment] = []
        for cell in cells {
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":")
            let core = cell.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(left && right ? .center : (right ? .trailing : .leading))
        }
        return result
    }
}
