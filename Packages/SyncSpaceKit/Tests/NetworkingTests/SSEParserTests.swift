import XCTest
@testable import Networking

final class SSEParserTests: XCTestCase {
    private func parse(_ lines: [String]) -> [SSEMessage] {
        var parser = SSEParser()
        return lines.compactMap { parser.feed(line: $0) }
    }

    func testABlankLineDispatchesTheBufferedEvent() {
        let messages = parse(["id: 7", "event: changed", "data: {\"a\":1}", ""])
        XCTAssertEqual(messages, [SSEMessage(event: "changed", data: "{\"a\":1}", id: "7")])
    }

    func testEventsDefaultToTheMessageType() {
        XCTAssertEqual(parse(["data: hi", ""]).first?.event, "message")
    }

    func testMultipleDataLinesAreJoinedWithNewlines() {
        XCTAssertEqual(parse(["data: one", "data: two", ""]).first?.data, "one\ntwo")
    }

    func testCommentsAndUnknownFieldsAreIgnored() {
        XCTAssertEqual(parse([": ping", "retry: 2000", "bogus: x", ""]), [], "nothing buffered, so nothing to dispatch")
        XCTAssertEqual(parse([": ping", "data: kept", ""]).count, 1)
    }

    func testStateResetsBetweenEvents() {
        let messages = parse(["event: a", "data: 1", "", "data: 2", ""])
        XCTAssertEqual(messages.map(\.event), ["a", "message"], "the event type must not leak into the next event")
        XCTAssertEqual(messages.map(\.data), ["1", "2"])
    }

    func testOnlyOneLeadingSpaceAfterTheColonIsRemoved() {
        XCTAssertEqual(parse(["data:  two spaces", ""]).first?.data, " two spaces")
        XCTAssertEqual(parse(["data:nospace", ""]).first?.data, "nospace")
    }

    func testAFieldWithoutAColonHasAnEmptyValue() {
        XCTAssertEqual(parse(["data", ""]).first?.data, "")
    }

    func testBlankLinesWithNoDataDispatchNothing() {
        XCTAssertEqual(parse(["", "", "event: x", ""]), [])
    }

    func testDecodingMapsKnownEventsAndRejectsGarbage() {
        XCTAssertEqual(RESTRemoteAPI.decode(SSEMessage(event: "hello", data: "{\"cursor\":3}", id: nil)), .hello(cursor: 3))
        XCTAssertEqual(RESTRemoteAPI.decode(SSEMessage(event: "changed", data: "{\"cursor\":4,\"projectId\":\"p\"}", id: nil)), .changed(cursor: 4, projectID: "p"))
        XCTAssertNil(RESTRemoteAPI.decode(SSEMessage(event: "changed", data: "{\"cursor\":4}", id: nil)), "a change without a project is unusable")
        XCTAssertNil(RESTRemoteAPI.decode(SSEMessage(event: "mystery", data: "{\"cursor\":1}", id: nil)))
        XCTAssertNil(RESTRemoteAPI.decode(SSEMessage(event: "hello", data: "not json", id: nil)))
    }
}
