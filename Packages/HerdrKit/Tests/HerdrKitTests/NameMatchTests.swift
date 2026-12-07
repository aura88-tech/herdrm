import XCTest
@testable import HerdrKit

/// ⌘K matches what is typed against a name by its words: a space, a dash, an
/// underscore, a dot, a slash and a colon all separate words alike, and every
/// word of the query has to appear in the name, in any order.
final class NameMatchTests: XCTestCase {
    private func matches(_ query: String, _ name: String) -> Bool {
        NameMatch.matches(query: query, in: name)
    }

    func testASpaceFindsAWordSeparatedByADash() {
        XCTAssertTrue(matches("ckl pi", "ckl-pi"))
    }

    func testAnyOfTheSeparatorsReadsAsAnyOther() {
        for name in ["ckl-pi", "ckl_pi", "ckl pi", "ckl.pi", "ckl/pi", "ckl:pi"] {
            for query in ["ckl pi", "ckl-pi", "ckl_pi", "ckl.pi", "ckl/pi", "ckl:pi"] {
                XCTAssertTrue(matches(query, name), "\(query) should find \(name)")
            }
        }
    }

    func testTheDashedQueryStillFindsItsName() {
        XCTAssertTrue(matches("ckl-pi", "ckl-pi"))
    }

    func testWordsMatchInAnyOrder() {
        XCTAssertTrue(matches("pi ckl", "ckl-pi"))
    }

    func testEveryWordMustAppear() {
        XCTAssertFalse(matches("ckl xyz", "ckl-pi"))
        XCTAssertFalse(matches("xyz", "ckl-pi"))
    }

    func testAWordMatchesInsideAWord() {
        XCTAssertTrue(matches("ckl pi", "ckl-api"))
        XCTAssertTrue(matches("ck", "ckl-pi"))
    }

    func testExtraAndSurroundingWhitespaceDoesNotMatter() {
        XCTAssertTrue(matches("  ckl   pi  ", "ckl-pi"))
        XCTAssertTrue(matches("ckl--pi", "ckl-pi"))
        XCTAssertTrue(matches("-ckl-", "ckl-pi"))
    }

    func testCaseDoesNotMatter() {
        XCTAssertTrue(matches("CKL Pi", "ckl-PI"))
    }

    func testAnEmptyQueryMatchesEverything() {
        XCTAssertTrue(matches("", "ckl-pi"))
        XCTAssertTrue(matches("   ", "ckl-pi"))
        XCTAssertTrue(matches("-", "ckl-pi"), "only separators asks for nothing")
        XCTAssertTrue(matches("", ""))
    }

    func testCyrillicNamesMatchByWord() {
        XCTAssertTrue(matches("отчёт пятница", "Отчёт-Пятница"))
        XCTAssertFalse(matches("отчёт среда", "Отчёт-Пятница"))
    }

    func testAnEmptyNameMatchesOnlyAnEmptyQuery() {
        XCTAssertFalse(matches("a", ""))
    }

    func testSeparatorsInTheNameDoNotMakeAWordAcrossThem() {
        // "klp" is not "ckl-pi" with the dash dropped.
        XCTAssertFalse(matches("klpi", "ckl-pi"))
    }
}
