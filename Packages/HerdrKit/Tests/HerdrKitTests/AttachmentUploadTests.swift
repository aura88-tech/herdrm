import XCTest
@testable import HerdrKit

/// What the phone sends to a device when a document is attached: the remote
/// file name, the upload script, and the prompt that carries the path.
final class AttachmentUploadTests: XCTestCase {
    private let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    func testFilenameKeepsASafeExtension() {
        XCTAssertEqual(
            AttachmentUpload.remoteFilename(for: "Report Q3.PDF", id: id),
            "11111111-2222-3333-4444-555555555555.pdf"
        )
    }

    func testFilenameDropsAnUnsafeExtension() {
        XCTAssertEqual(
            AttachmentUpload.remoteFilename(for: "x.p;df", id: id),
            "11111111-2222-3333-4444-555555555555"
        )
        XCTAssertEqual(
            AttachmentUpload.remoteFilename(for: "noextension", id: id),
            "11111111-2222-3333-4444-555555555555"
        )
    }

    func testFilenameNeverCarriesTheOriginalName() {
        let name = AttachmentUpload.remoteFilename(for: "../../etc/passwd; rm -rf ~.pdf", id: id)
        XCTAssertEqual(name, "11111111-2222-3333-4444-555555555555.pdf")
    }

    func testCommandWritesToThePrivateCacheAndPrintsThePath() throws {
        let command = try XCTUnwrap(AttachmentUpload.command(remoteFilename: "abc.pdf"))
        XCTAssertTrue(command.hasPrefix("exec /bin/sh -c "))
        XCTAssertTrue(command.contains("herdrm/attachments"))
        XCTAssertTrue(command.contains("umask 077"))
        XCTAssertTrue(command.contains("cat > "))
        XCTAssertTrue(command.contains("dest="))
    }

    func testCommandRefusesAnUnsafeRemoteName() {
        XCTAssertNil(AttachmentUpload.command(remoteFilename: "a b.pdf"))
        XCTAssertNil(AttachmentUpload.command(remoteFilename: "$(reboot).pdf"))
        XCTAssertNil(AttachmentUpload.command(remoteFilename: "../x.pdf"))
        XCTAssertNil(AttachmentUpload.command(remoteFilename: ".hidden"))
        XCTAssertNil(AttachmentUpload.command(remoteFilename: ""))
    }

    func testPathFromOutputTakesTheLastAbsoluteLine() {
        let output = Data("motd noise\n/home/u/.cache/herdrm/attachments/abc.pdf\n".utf8)
        XCTAssertEqual(
            AttachmentUpload.path(fromOutput: output),
            "/home/u/.cache/herdrm/attachments/abc.pdf"
        )
        XCTAssertNil(AttachmentUpload.path(fromOutput: Data("no path here\n".utf8)))
        XCTAssertNil(AttachmentUpload.path(fromOutput: Data()))
    }

    func testPromptPutsQuotedPathsAfterTheMessage() {
        XCTAssertEqual(
            AttachmentUpload.promptText(message: "Summarize this", paths: ["/h/a b/x.pdf"]),
            "Summarize this\n\n'/h/a b/x.pdf'"
        )
    }

    func testPromptWithoutMessageIsJustThePaths() {
        XCTAssertEqual(
            AttachmentUpload.promptText(message: "  \n", paths: ["/h/x.pdf", "/h/y.pdf"]),
            "'/h/x.pdf' '/h/y.pdf'"
        )
    }

    func testPromptWithoutPathsIsTheTrimmedMessage() {
        XCTAssertEqual(AttachmentUpload.promptText(message: " hi \n", paths: []), "hi")
    }

    func testSizeLimitMatchesTheMacApp() {
        XCTAssertEqual(AttachmentUpload.maximumBytes, 50 * 1024 * 1024)
    }
}
