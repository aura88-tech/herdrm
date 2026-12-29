import SwiftUI
import UIKit
import HerdrKit

extension MarkdownBlock {
    /// Inline markdown (bold, italics, code, links) as styled text.
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// An agent's message as blocks: paragraphs, headings, code, lists, quotes, tables.
struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .paragraph(let text):
            Text(MarkdownBlock.inline(text))
                .font(.body)
                .textSelection(.enabled)
        case .heading(let level, let text):
            Text(MarkdownBlock.inline(text))
                .font(Self.headingFont(level))
        case .code(let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
        case .list(let items):
            MarkdownListView(items: items)
        case .quote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 3)
                MarkdownBlocksView(blocks: inner)
                    .foregroundStyle(.secondary)
            }
        case .table(let table):
            MarkdownTableView(table: table)
        case .rule:
            Divider()
        }
    }

    private static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.bold()
        case 2: return .headline
        default: return .subheadline.bold()
        }
    }
}

private struct MarkdownListView: View {
    let items: [MarkdownBlock.ListItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.marker)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(minWidth: 18, alignment: .trailing)
                    Text(MarkdownBlock.inline(item.text))
                        .textSelection(.enabled)
                }
                .padding(.leading, CGFloat(item.indent) * 16)
            }
        }
    }
}

// MARK: - Tables

/// A table in the chat: columns sized to their text (long cells wrap, capped at
/// `maxWidth`), scrolling sideways when it is wider than the screen, with a
/// button to open it full screen.
struct MarkdownTableView: View {
    let table: MarkdownBlock.Table
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                MarkdownTableGrid(table: table)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.3), lineWidth: 1))

            Button {
                expanded = true
            } label: {
                Label(String(localized: "Open table"), systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
        .sheet(isPresented: $expanded) {
            MarkdownTableSheet(table: table)
        }
    }
}

/// The grid itself: a header row, then the body rows with alternating shading.
struct MarkdownTableGrid: View {
    let table: MarkdownBlock.Table

    var body: some View {
        let widths = MarkdownTableMetrics.columnWidths(for: table)
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            gridRow(table.header, isHeader: true, shaded: false, widths: widths)
            ForEach(Array(table.rows.enumerated()), id: \.offset) { index, cells in
                Divider()
                gridRow(cells, isHeader: false, shaded: index % 2 == 1, widths: widths)
            }
        }
    }

    private func gridRow(_ cells: [String], isHeader: Bool, shaded: Bool, widths: [CGFloat]) -> some View {
        GridRow {
            ForEach(Array(cells.enumerated()), id: \.offset) { column, text in
                cell(text, column: column, isHeader: isHeader, shaded: shaded, widths: widths)
            }
        }
    }

    private func cell(_ text: String, column: Int, isHeader: Bool, shaded: Bool, widths: [CGFloat]) -> some View {
        let alignment = column < table.alignments.count ? table.alignments[column] : .leading
        let width = column < widths.count ? widths[column] : MarkdownTableMetrics.minWidth
        let background: Color = isHeader
            ? Color(.tertiarySystemFill)
            : (shaded ? Color(.secondarySystemFill).opacity(0.5) : Color.clear)
        return Text(MarkdownBlock.inline(text))
            .font(.footnote.weight(isHeader ? .semibold : .regular))
            .multilineTextAlignment(Self.textAlignment(alignment))
            .frame(width: width - 2 * MarkdownTableMetrics.padding, alignment: Self.frameAlignment(alignment))
            .padding(.horizontal, MarkdownTableMetrics.padding)
            .padding(.vertical, 6)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(background)
    }

    private static func textAlignment(_ alignment: MarkdownBlock.Table.Alignment) -> TextAlignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private static func frameAlignment(_ alignment: MarkdownBlock.Table.Alignment) -> Alignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

/// Column widths from the text: the widest cell of each column, bounded.
enum MarkdownTableMetrics {
    static let padding: CGFloat = 8
    static let minWidth: CGFloat = 44
    static let maxWidth: CGFloat = 220

    static func columnWidths(for table: MarkdownBlock.Table) -> [CGFloat] {
        let regular = UIFont.preferredFont(forTextStyle: .footnote)
        let bold = UIFont.systemFont(ofSize: regular.pointSize, weight: .semibold)
        return table.header.indices.map { column in
            var widest = textWidth(plain(table.header[column]), font: bold)
            for row in table.rows where column < row.count {
                widest = max(widest, textWidth(plain(row[column]), font: regular))
            }
            return min(maxWidth, max(minWidth, ceil(widest) + 2 * padding + 2))
        }
    }

    private static func plain(_ markdown: String) -> String {
        String(MarkdownBlock.inline(markdown).characters)
    }

    /// The longest line; a longer cell wraps inside the capped column anyway.
    private static func textWidth(_ text: String, font: UIFont) -> CGFloat {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { (String($0) as NSString).size(withAttributes: [.font: font]).width }
            .max() ?? 0
    }
}

/// The table on its own screen: scrolls both ways, pinch to zoom, text can be selected.
private struct MarkdownTableSheet: View {
    let table: MarkdownBlock.Table
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var pinchBase: CGFloat = 1
    @State private var natural: CGSize = .zero

    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                MarkdownTableGrid(table: table)
                    .textSelection(.enabled)
                    .fixedSize()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { natural = $0 }
                    .scaleEffect(scale, anchor: .topLeading)
                    .frame(width: natural.width * scale, height: natural.height * scale, alignment: .topLeading)
                    .padding()
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { scale = min(3, max(0.5, pinchBase * $0.magnification)) }
                    .onEnded { _ in pinchBase = scale }
            )
            .navigationTitle(String(localized: "Table"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
    }
}
