import XCTest
@testable import HerdrKit

/// Claude Code draws its answers two columns in, so a selection copied from its
/// pane carries two spaces in front of every line. Copying drops that gutter.
final class AgentSelectionTextTests: XCTestCase {
    private func trimmed(_ text: String) -> String { AgentSelectionText.trimmingGutter(text) }

    func testEveryIndentedLineLosesTwoSpaces() {
        XCTAssertEqual(trimmed("  one\n  two\n  three"), "one\ntwo\nthree")
    }

    func testTheMarkerLineAndIndentedFollowersCopyCleanly() {
        let copied = "● Done.\n\n  Task 1: confirmed.\n  Task 2: skipped."
        XCTAssertEqual(trimmed(copied), "● Done.\n\nTask 1: confirmed.\nTask 2: skipped.")
    }

    func testNestedIndentationKeepsItsStructure() {
        let copied = "  - item\n    continued\n      deeper\n  - next"
        XCTAssertEqual(trimmed(copied), "- item\n  continued\n    deeper\n- next")
    }

    func testASelectionStartedMidLineKeepsItsFirstLine() {
        XCTAssertEqual(trimmed("tail of a line\n  next line\n  last"), "tail of a line\nnext line\nlast")
    }

    func testALineWithASingleLeadingSpaceIsLeftAlone() {
        XCTAssertEqual(trimmed(" one\n  two"), " one\ntwo")
    }

    func testBlankAndWhitespaceOnlyLinesStayAsTheyAre() {
        XCTAssertEqual(trimmed("  a\n\n  b\n \n  c"), "a\n\nb\n \nc")
        XCTAssertEqual(trimmed("  a\n  \n  b"), "a\n\nb")
    }

    func testTextWithoutAGutterIsUnchanged() {
        let text = "plain\ntext\n"
        XCTAssertEqual(trimmed(text), text)
        XCTAssertEqual(trimmed(""), "")
    }

    func testTrailingNewlinesAndCRLFSurvive() {
        XCTAssertEqual(trimmed("  a\n  b\n"), "a\nb\n")
        XCTAssertEqual(trimmed("  a\r\n  b\r\n"), "a\r\nb\r\n")
    }

    func testOnlyTwoSpacesAreRemovedNotAllOfThem() {
        XCTAssertEqual(trimmed("      indented code"), "    indented code")
    }

    func testAPastedSampleFromAClaudePane() {
        let copied = """
        ● Обработал пачку — 5 ответов.

          Задача 3:
          - Список 6 пар для вторника (cascade 1 ↔ Wong 2020 и Jiang;
            cascade 5 K-IVC ↔ Nuckolls/Choi).
          - Блок «вне области» — cascade 6.
        """
        let expected = """
        ● Обработал пачку — 5 ответов.

        Задача 3:
        - Список 6 пар для вторника (cascade 1 ↔ Wong 2020 и Jiang;
          cascade 5 K-IVC ↔ Nuckolls/Choi).
        - Блок «вне области» — cascade 6.
        """
        XCTAssertEqual(trimmed(copied), expected)
    }

    // MARK: - Quote bars

    func testAQuotedSelectionLosesTheBarOnEveryLine() {
        let copied = "▎ first line\n▎ second line\n▎ third"
        XCTAssertEqual(trimmed(copied), "first line\nsecond line\nthird")
    }

    func testTheBarAfterLeadingSpacesCountsToo() {
        XCTAssertEqual(trimmed("  ▎ one\n  ▎ two"), "one\ntwo")
        XCTAssertEqual(trimmed("▎ one\n  ▎ two"), "one\ntwo")
    }

    func testBulletsInsideAQuoteKeepTheirDash() {
        XCTAssertEqual(trimmed("▎ A stack:\n▎ - one;\n▎ - two."), "A stack:\n- one;\n- two.")
    }

    func testAnEmptyQuotedLineBecomesEmpty() {
        XCTAssertEqual(trimmed("▎ a\n▎\n▎ b"), "a\n\nb")
    }

    func testOnlyOneSpaceAfterTheBarIsRemoved() {
        XCTAssertEqual(trimmed("▎ a\n▎   indented"), "a\n  indented")
    }

    func testLinesWithoutTheBarInAQuotedSelectionStillLoseTheGutter() {
        XCTAssertEqual(trimmed("▎ quoted\n\n  plain answer"), "quoted\n\nplain answer")
    }

    func testABarOnlyLaterInTheSelectionIsLeftAlone() {
        // The rule keys on the first line: a bar further down is part of the text.
        XCTAssertEqual(trimmed("intro\n▎ not a quote start"), "intro\n▎ not a quote start")
    }

    func testABarInTheMiddleOfALineIsLeftAlone() {
        XCTAssertEqual(trimmed("▎ a ▎ b\n▎ c"), "a ▎ b\nc")
    }

    func testThePastedQuoteFromClaude() {
        let copied = """
        ▎ A simulation stack forged for each customer's physical system:
        ▎ - for the system the customer chooses, we build a dedicated stack: nanometre physics → micrometre components →
        ▎ circuit;
        ▎ - already shown in MIND-MATTER: a per-device surrogate trained in 14 s.
        """
        let expected = """
        A simulation stack forged for each customer's physical system:
        - for the system the customer chooses, we build a dedicated stack: nanometre physics → micrometre components →
        circuit;
        - already shown in MIND-MATTER: a per-device surrogate trained in 14 s.
        """
        XCTAssertEqual(trimmed(copied), expected)
    }

    func testAQuoteWithTheGutterBeforeEveryBar() {
        // As it sits on screen: two columns in, then the bar.
        let copied = "  ▎ A stack:\n  ▎ - one;\n  ▎ circuit;\n  ▎ - two."
        XCTAssertEqual(trimmed(copied), "A stack:\n- one;\ncircuit;\n- two.")
    }
}
