import XCTest
@testable import MemtermCore

/// Pasting an image (2026-12-07): Claude Code and Codex attach an image when
/// its file path is pasted, so memterm turns an image on the clipboard into
/// a saved file's path, and a file copied in Finder into its path.
final class ImagePasteTests: XCTestCase {
    func testFilesCopiedInFinderPasteTheirPaths() {
        let urls = [URL(fileURLWithPath: "/Users/me/Desktop/shot one.png"), URL(fileURLWithPath: "/tmp/b.png")]
        XCTAssertEqual(ImagePaste.classify(hasText: true, fileURLs: urls, hasImage: true),
                       .paths(["/Users/me/Desktop/shot\\ one.png", "/tmp/b.png"]))
    }

    func testTextPastesAsTextEvenAlongsideAnImage() {
        XCTAssertEqual(ImagePaste.classify(hasText: true, fileURLs: [], hasImage: true), .text)
    }

    func testAnImageAloneBecomesASavedFile() {
        XCTAssertEqual(ImagePaste.classify(hasText: false, fileURLs: [], hasImage: true), .image)
        XCTAssertEqual(ImagePaste.classify(hasText: false, fileURLs: [], hasImage: false), .text)
    }

    func testPathsAreEscapedLikeAFinderDrag() {
        XCTAssertEqual(ImagePaste.escapePath(#"/a b/c'd"e(f)&g$h;i*?[]!#~|<>{}`\j"#),
                       ##"/a\ b/c\'d\"e\(f\)\&g\$h\;i\*\?\[\]\!\#\~\|\<\>\{\}\`\\j"##)
        XCTAssertEqual(ImagePaste.escapePath("/plain/path.png"), "/plain/path.png")
    }

    func testPayloadIsBracketedWhenTheProgramAskedForIt() {
        XCTAssertEqual(ImagePaste.payload("/x.png", bracketed: true), Data("\u{1b}[200~/x.png\u{1b}[201~".utf8))
        XCTAssertEqual(ImagePaste.payload("/x.png", bracketed: false), Data("/x.png".utf8))
        XCTAssertEqual(ImagePaste.payload("a\u{1b}[201~b", bracketed: true), Data("\u{1b}[200~ab\u{1b}[201~".utf8),
                       "a pasted end marker can never end the paste early")
    }

    func testSavedImagesGetDistinctNamesWithoutSpaces() {
        let date = Date(timeIntervalSince1970: 1_796_600_000)
        let first = ImagePaste.fileName(date: date, counter: 1)
        XCTAssertTrue(first.hasPrefix("paste-") && first.hasSuffix(".png"))
        XCTAssertFalse(first.contains(" "))
        XCTAssertNotEqual(first, ImagePaste.fileName(date: date, counter: 2))
    }

    func testAFileCopiedToAHostGetsASafeDistinctName() {
        XCTAssertEqual(ImagePaste.remoteFileName(forLocalPath: "/Users/me/Desktop/Screen Shot (2).png", tag: "a1b2c3"),
                       "Screen_Shot__2_-a1b2c3.png")
        XCTAssertEqual(ImagePaste.remoteFileName(forLocalPath: "/x/../;rm -rf", tag: "t"), "_rm_-rf-t")
        XCTAssertEqual(ImagePaste.remoteFileName(forLocalPath: "/x/.hidden.jpg", tag: "t"), "_hidden-t.jpg")
        XCTAssertNotEqual(ImagePaste.remoteFileName(forLocalPath: "/a.png"), ImagePaste.remoteFileName(forLocalPath: "/a.png"))
    }

    /// Codex review 2026-12-07 #1: a path paste never carries control input.
    func testPathsWithControlCharactersAreRefusedWhole() {
        XCTAssertEqual(ImagePaste.pasteText(forPaths: ["/a b.png", "/c.png"]), "/a\\ b.png /c.png")
        for bad in ["/a\nb.png", "/a\rb", "/a\u{1b}[201~b", "/a\u{7f}", "/a\u{9b}b", "/a\u{2028}b", "/a\tb", ""] {
            XCTAssertNil(ImagePaste.pasteText(forPaths: ["/ok.png", bad]), bad.debugDescription)
        }
        XCTAssertNil(ImagePaste.pasteText(forPaths: []))
    }
}
