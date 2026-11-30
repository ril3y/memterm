import XCTest
@testable import MemtermCore

final class AgentWireTests: XCTestCase {
    func testRoundTrip() throws {
        let request = AgentWire.Request(op: .send, token: "t", to: "B", body: "hi", id: "r1")
        var data = AgentWire.encode(request)
        data.removeLast()  // newline
        XCTAssertEqual(try AgentWire.decodeRequest(data).get(), request)
    }

    func testOversizeRefusedBeforeParsing() {
        let big = Data(repeating: 0x20, count: AgentWire.maxRequestBytes + 1)
        XCTAssertEqual(AgentWire.decodeRequest(big), .failure(.tooLarge))
    }

    func testMalformedAndMissingToken() {
        XCTAssertEqual(AgentWire.decodeRequest(Data("{".utf8)), .failure(.malformed))
        XCTAssertEqual(AgentWire.decodeRequest(Data(#"{"op":"list"}"#.utf8)), .failure(.malformed))
        XCTAssertEqual(AgentWire.decodeRequest(Data(#"{"op":"rm","token":"t"}"#.utf8)), .failure(.malformed))
    }

    func testWaitIsClamped() throws {
        let decoded = try AgentWire.decodeRequest(Data(#"{"op":"inbox","token":"t","wait":99999}"#.utf8)).get()
        XCTAssertEqual(decoded.wait, AgentWire.maxWaitSeconds)
    }

    func testErrorResponseCarriesNoToken() {
        let text = String(decoding: AgentWire.error("not enrolled"), as: UTF8.self)
        XCTAssertFalse(text.contains("token"))
        XCTAssertEqual(AgentWire.decodeResponse(Data(text.utf8))?["ok"] as? Bool, false)
    }
}
