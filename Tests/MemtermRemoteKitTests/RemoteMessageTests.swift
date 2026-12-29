import XCTest
@testable import MemtermRemoteKit

// Remote-attach wire contract (Task 5, decision doc 2026-09-19): the inner
// RemoteMessage protocol and outer RemoteEnvelope are the JSON spoken between
// the phone client, the Node relay, and this host. The relay and a future
// TypeScript client parse the same bytes, so every tag and field name here is
// a cross-language contract — these tests pin the exact wire shape and the
// promise that decode() never traps on garbage.
final class RemoteMessageTests: XCTestCase {
    private func roundTrip(_ message: RemoteMessage, file: StaticString = #filePath, line: UInt = #line) {
        let data = message.encode()
        XCTAssertEqual(RemoteMessage.decode(data), message, file: file, line: line)
    }

    func testUniversalPairingLinksMatchOnlyTheHostedPairingPage() throws {
        let url = try XCTUnwrap(RemotePairingPage.url(relay: "wss://relay.test", webBase: "https://ril3y.github.io/memterm/", fragment: "pair=token"))
        XCTAssertTrue(RemotePairingPage.isUniversalPairingLink(url))
        for other in ["https://ril3y.github.io/memterm/", "https://ril3y.github.io/memterm/#pair=",
                      "https://ril3y.github.io/other/#pair=x", "https://example.com/memterm/#pair=x",
                      "http://ril3y.github.io/memterm/#pair=x", "https://ril3y.github.io/memterm/?pair=x"] {
            XCTAssertFalse(RemotePairingPage.isUniversalPairingLink(try XCTUnwrap(URL(string: other))))
        }
    }

    func testListRoundTrips() {
        roundTrip(.list)
    }

    func testAttachRoundTrips() {
        roundTrip(.attach(paneId: "pane-1"))
        roundTrip(.attach(paneId: "pane-1", includeHistory: true))
        roundTrip(.attach(paneId: "pane-1", includeHistory: true, styled: true))
        roundTrip(.screen(cols: 80, rows: 24, bytes: Data("text".utf8), palette: [0x123456]))
        XCTAssertEqual(RemoteMessage.decode(Data(#"{"t":"attach","paneId":"old"}"#.utf8)),
                       .attach(paneId: "old", includeHistory: false))
    }

    func testDetachRoundTrips() {
        roundTrip(.detach)
    }

    func testInputRoundTrips() {
        roundTrip(.input(Data([0x1b, 0x5b, 0x41, 0x00, 0xff])))
    }

    func testResizeRoundTrips() {
        roundTrip(.resize(cols: 120, rows: 40))
    }

    func testNewTabRoundTrips() {
        roundTrip(.newTab(workspaceId: "ws-1"))
    }

    func testUnlockRoundTrips() {
        roundTrip(.unlock(workspaceId: "ws-1", passphrase: "hunter2"))
    }

    func testTreeRoundTrips() {
        let pane = RemotePane(id: "p1", adapter: "shell", cwd: "/tmp")
        let tab = RemoteTab(id: "t1", title: "bash", panes: [pane])
        let window = RemoteWindow(id: "w1", tabs: [tab])
        let workspace = RemoteWorkspace(id: "ws1", name: "Default", color: "blue", locked: false, parked: false, windows: [window])
        roundTrip(.tree(RemoteTree(workspaces: [workspace])))
    }

    func testScreenRoundTrips() {
        roundTrip(.screen(cols: 80, rows: 24, bytes: Data([1, 2, 3, 250, 255])))
    }

    func testScreenWithHistoryRoundTrips() {
        roundTrip(.screen(cols: 80, rows: 24, bytes: Data("current".utf8), history: "earlier output"))
    }

    /// Paging older history (2026-12-06): the screen says where its history
    /// starts on the Mac, the phone asks for rows before that, and the Mac
    /// answers with a page and where it starts.
    func testHistoryPagingRoundTrips() {
        roundTrip(.screen(cols: 80, rows: 24, bytes: Data("now".utf8), historyStart: 4_200))
        roundTrip(.historyRequest(before: 4_200))
        roundTrip(.historyPage(before: 4_200, start: 3_100, text: "older\nrows"))
        XCTAssertEqual(String(decoding: RemoteMessage.historyRequest(before: 7).encode(), as: UTF8.self),
                       #"{"before":7,"t":"history-request"}"#)
        XCTAssertEqual(String(decoding: RemoteMessage.historyPage(before: 7, start: 2, text: "a").encode(), as: UTF8.self),
                       #"{"before":7,"history":"a","start":2,"t":"history-page"}"#)
    }

    func testOutputRoundTrips() {
        roundTrip(.output(Data("hello".utf8)))
    }

    func testTreeChangedRoundTrips() {
        roundTrip(.treeChanged)
    }

    func testRefusedRoundTrips() {
        roundTrip(.refused(reason: "locked"))
    }

    func testResizedRoundTrips() {
        roundTrip(.resized(cols: 100, rows: 30))
    }

    /// An unknown tag must decode to nil, never crash — the relay forwards
    /// bytes it never validates, so a future/foreign message tag must fail
    /// closed on this side.
    func testUnknownTagDecodesToNil() {
        let data = Data(#"{"t":"bogus"}"#.utf8)
        XCTAssertNil(RemoteMessage.decode(data))
    }

    func testGarbageJSONDecodesToNil() {
        let data = Data("not json".utf8)
        XCTAssertNil(RemoteMessage.decode(data))
    }

    /// "attach" without paneId must fail closed, not crash.
    func testMissingRequiredFieldDecodesToNil() {
        let data = Data(#"{"t":"attach"}"#.utf8)
        XCTAssertNil(RemoteMessage.decode(data))
    }

    func testInvalidBase64DecodesToNil() {
        let data = Data(#"{"t":"input","b":"not-valid-base64!!"}"#.utf8)
        XCTAssertNil(RemoteMessage.decode(data))
    }

    /// Binary bytes across the full byte range must survive base64
    /// round-tripping intact — the wire is JSON, so raw bytes can never
    /// appear un-encoded, and the tag key stays "b" per the brief.
    func testInputBytesSurviveBase64Roundtrip() {
        var bytes = [UInt8]()
        for value in 0...255 { bytes.append(UInt8(value)) }
        let message = RemoteMessage.input(Data(bytes))
        let data = message.encode()
        XCTAssertTrue(String(data: data, encoding: .utf8)?.contains("\"b\"") ?? false)
        XCTAssertEqual(RemoteMessage.decode(data), message)
    }
}

final class RemoteEnvelopeTests: XCTestCase {
    func testRoundTrips() {
        let envelope = RemoteEnvelope(to: "host-1", from: "phone-1", payload: Data("secret".utf8))
        let data = envelope.encode()
        XCTAssertEqual(RemoteEnvelope.decode(data), envelope)
    }

    /// The relay routes purely on `to`; an envelope missing it can never be
    /// forwarded, so decode must reject it rather than default to empty.
    func testMissingToDecodesToNil() {
        let data = Data(#"{"type":"env","from":"phone-1","payload":"AAAA"}"#.utf8)
        XCTAssertNil(RemoteEnvelope.decode(data))
    }

    func testWrongTypeDecodesToNil() {
        let data = Data(#"{"type":"other","to":"a","from":"b","payload":"AAAA"}"#.utf8)
        XCTAssertNil(RemoteEnvelope.decode(data))
    }
}

final class RemoteHistoryLimitTests: XCTestCase {
    private func randomData(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    /// The relay refuses any frame over 1 MiB and closes the socket. Encode
    /// through the real message and envelope encoders, with random bytes so
    /// base64 output carries its share of "/" (escaped in JSON), and a sealed
    /// payload of random bytes the size real sealing produces (+ nonce, tag).
    func testAFullHistoryPageFitsOneRelayFrame() {
        let text = String(repeating: "/", count: RemoteLimits.plainHistoryBytes)
        XCTAssertLessThan(frameSize(of: .historyPage(before: Int.max, start: Int.max - 1, text: text)), 1 << 20)
    }

    private func frameSize(of message: RemoteMessage) -> Int {
        let inner = message.encode()
        let sealed = randomData(inner.count + 28)
        return RemoteEnvelope(to: String(repeating: "a", count: 64), from: String(repeating: "b", count: 64),
                              payload: sealed).encode().count
    }

    func testFullStyledFirstScreenFitsOneRelayFrame() {
        let screen = randomData(RemoteLimits.styledFrameBytes)
        XCTAssertLessThan(frameSize(of: .screen(cols: 1000, rows: 400, bytes: screen,
                                                 palette: Array(repeating: 0xffffff, count: 16))), 1 << 20)
    }

    func testWorstCasePlainFirstScreenFitsOneRelayFrame() {
        let history = String(repeating: "/", count: RemoteLimits.plainHistoryBytes)
        XCTAssertLessThan(frameSize(of: .screen(cols: 1000, rows: 400, bytes: randomData(RemoteLimits.plainScreenBytes),
                                                 history: history)), 1 << 20)
    }

    func testAlmostFullHistoryKeepsTheScreenAndTheNewestRows() throws {
        let body = "\u{1b}[31mcolored live row\u{1b}[0m\r\nprompt\u{1b}[2;7H"
        let rows = (0..<20_000).map { "\u{1b}[32mhistory \($0)\u{1b}[0m\r\n" }   // newest first
        let screen = try XCTUnwrap(RemoteScreenBudget.assemble(head: "\u{1b}[2J\u{1b}[H", historyNewestFirst: rows, body: body))
        XCTAssertLessThanOrEqual(screen.utf8.count, RemoteLimits.styledFrameBytes)
        XCTAssertTrue(screen.hasSuffix(body), "the live screen, its colors and cursor are intact")
        XCTAssertTrue(screen.contains("history 0\u{1b}[0m\r\n\u{1b}[31mcolored"), "the newest history row sits right above it")
        XCTAssertFalse(screen.contains("history 19999\u{1b}"), "the oldest rows are the ones dropped")
        XCTAssertTrue(screen.hasPrefix("\u{1b}[2J\u{1b}[H\u{1b}[32mhistory "), "only whole rows are kept")
    }

    func testAScreenTooLargeOnItsOwnFallsBack() {
        XCTAssertNil(RemoteScreenBudget.assemble(head: "", historyNewestFirst: ["x\r\n"], body: String(repeating: "y", count: 11), limit: 10))
        XCTAssertEqual(RemoteScreenBudget.assemble(head: "h", historyNewestFirst: ["2\n", "1\n"], body: "b", limit: 4), "h2\nb")
    }

    /// A dense plain screen (1000 x 400 three-byte cells, about 1.2 MB) is
    /// bounded to the plain allowance and, beside a worst-case plain history,
    /// still fits one relay frame. The rows nearest the bottom survive.
    func testDensePlainScreenIsBoundedAndFitsOneFrame() {
        let row = String(repeating: "界", count: 1000)
        let parts = (0..<400).map { (separator: $0 == 0 ? "" : "\r\n", text: row + "\($0)") }
        let screen = RemoteScreenBudget.boundPlainRows(parts)
        XCTAssertLessThanOrEqual(screen.utf8.count, RemoteLimits.plainScreenBytes)
        XCTAssertEqual(screen.components(separatedBy: "\r\n").count, 400, "the grid keeps all its rows")
        XCTAssertTrue(screen.hasSuffix(row + "399"))
        let history = String(repeating: "/", count: RemoteLimits.plainHistoryBytes)
        XCTAssertLessThan(frameSize(of: .screen(cols: 1000, rows: 400, bytes: Data(screen.utf8), history: history)), 1 << 20)
        XCTAssertLessThan(frameSize(of: .screen(cols: 1000, rows: 400, bytes: Data(screen.utf8))), 1 << 20)
    }
}

/// Paging older history (2026-12-06): which Mac rows one page carries.
final class RemoteHistoryPageTests: XCTestCase {
    private func rows(_ count: Int, wrapped: Set<Int> = []) -> (Int) -> (text: String, isWrapped: Bool)? {
        { index in index >= 0 && index < count ? ("row \(index)", wrapped.contains(index)) : nil }
    }

    func testAPageTakesTheNewestRowsBeforeTheRequestThatFit() {
        // "row NN" + newline = 7 bytes; 30 bytes hold four rows.
        let page = RemoteHistoryPage.take(before: 50, floor: 0, limit: 30, row: rows(100))
        XCTAssertEqual(page.start, 46)
        XCTAssertEqual(page.rows.map(\.text), ["row 46", "row 47", "row 48", "row 49"])
    }

    func testAPageStopsAtTheOldestRowTheMacStillHas() {
        let page = RemoteHistoryPage.take(before: 3, floor: 1, limit: 10_000, row: rows(100))
        XCTAssertEqual(page.start, 1)
        XCTAssertEqual(page.rows.map(\.text), ["row 1", "row 2"])
        let none = RemoteHistoryPage.take(before: 1, floor: 1, limit: 10_000, row: rows(100))
        XCTAssertEqual(none.start, 1)
        XCTAssertTrue(none.rows.isEmpty, "nothing older: start == before")
    }

    func testAPageStartsAtTheBeginningOfAWrappedLine() {
        // Rows 45...47 are one wrapped line (46 and 47 continue 45). A budget
        // that reaches only row 46 would split it, so the page starts at 48.
        let page = RemoteHistoryPage.take(before: 50, floor: 0, limit: 28, row: rows(100, wrapped: [46, 47]))
        XCTAssertEqual(page.start, 48)
        XCTAssertEqual(page.rows.map(\.text), ["row 48", "row 49"])
    }

    func testOneLineLongerThanAPageIsStillSentInPart() {
        let page = RemoteHistoryPage.take(before: 50, floor: 0, limit: 14, row: rows(100, wrapped: Set(1..<50)))
        XCTAssertEqual(page.start, 48, "never an empty page while older rows exist")
        XCTAssertEqual(page.rows.count, 2)
    }
}

/// Pasting an image from the phone (2026-12-07): sent in chunks that each
/// fit a relay frame, reassembled on the Mac, then pasted like a local one.
final class RemoteImagePasteTests: XCTestCase {
    func testImageChunksRoundTrip() {
        let message = RemoteMessage.imageChunk(paneId: "pane-A", id: "img-1", index: 2, count: 3, bytes: Data([1, 2, 3]))
        XCTAssertEqual(RemoteMessage.decode(message.encode()), message)
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"image-chunk","paneId":"p","imageId":"x","index":3,"count":3,"b":"AQ=="}"#.utf8)),
                     "index past the end")
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"image-chunk","imageId":"x","index":0,"count":1,"b":"AQ=="}"#.utf8)),
                     "every chunk names the pane it is for")
    }

    /// Codex review #4: a cursor below zero never reaches the Mac's arithmetic.
    func testNegativeHistoryCursorsAreRefused() {
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"history-request","before":-1}"#.utf8)))
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"history-request","before":-9223372036854775808}"#.utf8)))
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"history-page","before":5,"start":-1,"history":""}"#.utf8)))
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"screen","cols":1,"rows":1,"b":"","historyStart":-4}"#.utf8)))
        let page = RemoteHistoryPage.take(before: Int.min, floor: 0) { _ in ("x", false) }
        XCTAssertEqual(page.start, Int.min)
        XCTAssertTrue(page.rows.isEmpty)
    }

    func testAnImageIsReassembledInAnyOrderAndOnlyOnce() {
        var assembler = RemoteImageAssembler()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 7, count: 10)
        let parts = [png.prefix(6), png.dropFirst(6).prefix(6), png.dropFirst(12)].map { Data($0) }
        XCTAssertNil(assembler.add(id: "a", index: 1, count: 3, bytes: parts[1]))
        XCTAssertNil(assembler.add(id: "a", index: 0, count: 3, bytes: parts[0]))
        let done = assembler.add(id: "a", index: 2, count: 3, bytes: parts[2])
        XCTAssertEqual(done?.data, png)
        XCTAssertEqual(done?.fileExtension, "png")
        XCTAssertNil(assembler.add(id: "a", index: 2, count: 3, bytes: parts[2]), "finished images are forgotten")
    }

    func testOnlyImagesWithinLimitsAreAccepted() {
        var assembler = RemoteImageAssembler(maxBytes: 16)
        XCTAssertNil(assembler.add(id: "t", index: 0, count: 1, bytes: Data("not an image".utf8)), "text is refused")
        let jpeg = Data([0xFF, 0xD8, 0xFF]) + Data(repeating: 1, count: 5)
        XCTAssertEqual(assembler.add(id: "j", index: 0, count: 1, bytes: jpeg)?.fileExtension, "jpg")
        XCTAssertNil(assembler.add(id: "big", index: 0, count: 2, bytes: Data(repeating: 0, count: 17)), "over the cap")
        XCTAssertNil(assembler.add(id: "big", index: 1, count: 2, bytes: Data([0xFF, 0xD8, 0xFF])))
        XCTAssertNil(assembler.add(id: "n", index: 0, count: RemoteImageAssembler.maxChunks + 1, bytes: jpeg))
    }

    func testAFullChunkFitsOneRelayFrame() {
        let message = RemoteMessage.imageChunk(paneId: String(repeating: "p", count: 36), id: String(repeating: "x", count: 36),
                                               index: 63, count: 64,
                                               bytes: Data((0..<RemoteImageAssembler.chunkBytes).map { UInt8($0 & 0xFF) }))
        let sealed = Data((0..<(message.encode().count + 28)).map { _ in UInt8.random(in: 0...255) })
        let frame = RemoteEnvelope(to: String(repeating: "a", count: 64), from: String(repeating: "b", count: 64),
                                   payload: sealed).encode()
        XCTAssertLessThan(frame.count, 1 << 20)
    }

    // Founder 2026-12-29: a swipe over Claude Code or Codex scrolls them.
    func testScrollMessagesRoundTripAndAreBounded() {
        for message: RemoteMessage in [.scrollMode(app: true), .scrollMode(app: false), .scroll(lines: 3), .scroll(lines: -7),
                                       .attach(paneId: "p", includeHistory: true, styled: true, appScroll: true)] {
            XCTAssertEqual(RemoteMessage.decode(message.encode()), message)
        }
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"scroll","lines":0}"#.utf8)))
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"scroll","lines":101}"#.utf8)))
        XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"scroll"}"#.utf8)))
        for bad in [Int.min, Int.max, -101, 101, 0] {
            XCTAssertNil(RemoteMessage.decode(Data(#"{"t":"scroll","lines":\#(bad)}"#.utf8)), "\(bad)")
        }
        for good in [-100, -1, 1, 100] {
            XCTAssertEqual(RemoteMessage.decode(Data(#"{"t":"scroll","lines":\#(good)}"#.utf8)), .scroll(lines: good))
        }
        // An older viewer's attach (no field) asks for nothing new.
        XCTAssertEqual(RemoteMessage.decode(Data(#"{"t":"attach","paneId":"p"}"#.utf8)), .attach(paneId: "p"))
    }
}
