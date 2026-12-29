import XCTest
@testable import HerdrKit

/// What the phone's chat makes of an agent's markdown: blocks, not inline marks.
final class MarkdownBlockTests: XCTestCase {
    private func parse(_ text: String) -> [MarkdownBlock] { MarkdownBlock.parse(text) }

    // MARK: Existing behaviour

    func testParagraphsHeadingsAndCode() {
        let blocks = parse("""
        # Title

        First line
        second line

        ```swift
        let x = 1
        ```
        """)
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Title"),
            .paragraph("First line\nsecond line"),
            .code("let x = 1"),
        ])
    }

    func testUnclosedFenceRunsToTheEnd() {
        XCTAssertEqual(parse("```\na\nb"), [.code("a\nb")])
    }

    func testHashWithoutSpaceIsNotAHeading() {
        XCTAssertEqual(parse("#hashtag"), [.paragraph("#hashtag")])
        XCTAssertEqual(parse("### Three"), [.heading(level: 3, text: "Three")])
    }

    // MARK: Lists

    func testBulletsAndNumbers() {
        let blocks = parse("""
        - one
        * two
        + three

        1. first
        2. second
        """)
        XCTAssertEqual(blocks, [
            .list([
                .init(marker: "•", indent: 0, text: "one"),
                .init(marker: "•", indent: 0, text: "two"),
                .init(marker: "•", indent: 0, text: "three"),
            ]),
            .list([
                .init(marker: "1.", indent: 0, text: "first"),
                .init(marker: "2.", indent: 0, text: "second"),
            ]),
        ])
    }

    func testNestedListByIndentation() {
        let blocks = parse("""
        - a
          - b
            - c
        - d
        """)
        XCTAssertEqual(blocks, [.list([
            .init(marker: "•", indent: 0, text: "a"),
            .init(marker: "•", indent: 1, text: "b"),
            .init(marker: "•", indent: 2, text: "c"),
            .init(marker: "•", indent: 0, text: "d"),
        ])])
    }

    func testFourSpaceNestingIsOneLevel() {
        let blocks = parse("- a\n    - b")
        XCTAssertEqual(blocks, [.list([
            .init(marker: "•", indent: 0, text: "a"),
            .init(marker: "•", indent: 1, text: "b"),
        ])])
    }

    func testBlankLineBetweenItemsKeepsOneList() {
        let blocks = parse("- a\n\n- b")
        XCTAssertEqual(blocks, [.list([
            .init(marker: "•", indent: 0, text: "a"),
            .init(marker: "•", indent: 0, text: "b"),
        ])])
    }

    func testIndentedLineContinuesAnItem() {
        let blocks = parse("- a\n  more of a\n- b")
        XCTAssertEqual(blocks, [.list([
            .init(marker: "•", indent: 0, text: "a\nmore of a"),
            .init(marker: "•", indent: 0, text: "b"),
        ])])
    }

    func testBoldAtTheStartOfALineIsNotABullet() {
        XCTAssertEqual(parse("**bold** text"), [.paragraph("**bold** text")])
    }

    func testANumberInsideASentenceIsNotAList() {
        XCTAssertEqual(
            parse("It was long\n2024. was a year"),
            [.paragraph("It was long\n2024. was a year")]
        )
    }

    func testListCanFollowAParagraphDirectly() {
        XCTAssertEqual(parse("Steps:\n1. a\n2. b"), [
            .paragraph("Steps:"),
            .list([.init(marker: "1.", indent: 0, text: "a"), .init(marker: "2.", indent: 0, text: "b")]),
        ])
    }

    func testNumbersKeepTheirSourceValue() {
        let blocks = parse("3. c\n4. d")
        XCTAssertEqual(blocks, [.list([
            .init(marker: "3.", indent: 0, text: "c"),
            .init(marker: "4.", indent: 0, text: "d"),
        ])])
    }

    // MARK: Quotes and rules

    func testQuoteHoldsBlocks() {
        XCTAssertEqual(parse("> note\n> - a\n> - b"), [
            .quote([
                .paragraph("note"),
                .list([.init(marker: "•", indent: 0, text: "a"), .init(marker: "•", indent: 0, text: "b")]),
            ]),
        ])
    }

    func testRule() {
        XCTAssertEqual(parse("a\n\n---\n\nb"), [.paragraph("a"), .rule, .paragraph("b")])
        XCTAssertEqual(parse("* * *"), [.rule])
    }

    // MARK: Tables

    func testSimpleTable() {
        let blocks = parse("""
        | Name | Count |
        |------|------:|
        | a    | 1     |
        | b    | 22    |
        """)
        XCTAssertEqual(blocks, [.table(.init(
            header: ["Name", "Count"],
            alignments: [.leading, .trailing],
            rows: [["a", "1"], ["b", "22"]]
        ))])
    }

    func testAlignments() {
        let blocks = parse("a|b|c\n:--|:-:|--:\n1|2|3")
        XCTAssertEqual(blocks, [.table(.init(
            header: ["a", "b", "c"],
            alignments: [.leading, .center, .trailing],
            rows: [["1", "2", "3"]]
        ))])
    }

    func testTableWithoutOuterPipes() {
        let blocks = parse("x | y\n--|--\n1 | 2")
        XCTAssertEqual(blocks, [.table(.init(
            header: ["x", "y"], alignments: [.leading, .leading], rows: [["1", "2"]]
        ))])
    }

    func testEscapedAndCodePipesStayInTheCell() {
        let blocks = parse("""
        | cmd | note |
        |-----|------|
        | `a | b` | x \\| y |
        """)
        XCTAssertEqual(blocks, [.table(.init(
            header: ["cmd", "note"],
            alignments: [.leading, .leading],
            rows: [["`a | b`", "x | y"]]
        ))])
    }

    func testShortAndLongRowsAreFittedToTheHeader() {
        let blocks = parse("| a | b |\n|---|---|\n| 1 |\n| 1 | 2 | 3 |")
        XCTAssertEqual(blocks, [.table(.init(
            header: ["a", "b"], alignments: [.leading, .leading],
            rows: [["1", ""], ["1", "2"]]
        ))])
    }

    func testEmptyCellsKeepTheirPlace() {
        let blocks = parse("| a | b | c |\n|---|---|---|\n| | x | |")
        XCTAssertEqual(blocks, [.table(.init(
            header: ["a", "b", "c"], alignments: [.leading, .leading, .leading],
            rows: [["", "x", ""]]
        ))])
    }

    func testBreakTagsBecomeNewlines() {
        let blocks = parse("| a |\n|---|\n| one<br>two |")
        XCTAssertEqual(blocks, [.table(.init(header: ["a"], alignments: [.leading], rows: [["one\ntwo"]]))])
    }

    func testTableEndsAtABlankLine() {
        let blocks = parse("| a |\n|---|\n| 1 |\n\nafter")
        XCTAssertEqual(blocks, [
            .table(.init(header: ["a"], alignments: [.leading], rows: [["1"]])),
            .paragraph("after"),
        ])
    }

    func testTableDirectlyAfterAParagraph() {
        let blocks = parse("Results:\n| a | b |\n|---|---|\n| 1 | 2 |")
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.first, .paragraph("Results:"))
    }

    func testHeaderWithoutADelimiterIsJustText() {
        XCTAssertEqual(parse("| a | b |\n| 1 | 2 |"), [.paragraph("| a | b |\n| 1 | 2 |")])
    }

    func testMismatchedDelimiterIsNotATable() {
        XCTAssertEqual(parse("| a | b |\n|---|\n| 1 | 2 |"), [.paragraph("| a | b |\n|---|\n| 1 | 2 |")])
    }

    func testTableInsideAQuote() {
        let blocks = parse("> | a |\n> |---|\n> | 1 |")
        XCTAssertEqual(blocks, [.quote([
            .table(.init(header: ["a"], alignments: [.leading], rows: [["1"]])),
        ])])
    }

    func testWindowsLineEndings() {
        XCTAssertEqual(parse("a\r\n\r\nb"), [.paragraph("a"), .paragraph("b")])
    }
}
