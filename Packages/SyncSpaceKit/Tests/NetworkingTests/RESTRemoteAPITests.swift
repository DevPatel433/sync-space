import Foundation
import SyncCore
import XCTest
@testable import Networking

/// Intercepts every request made through a session configured with it, so the REST client is tested
/// against exact wire expectations without a network.
final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    /// URLSession turns `httpBody` into a stream before it reaches a protocol, so read the stream.
    static func body(of request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4096)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

struct StaticToken: AuthTokenProviding {
    let token: String?
    func currentToken() async -> String? { token }
}

final class RESTRemoteAPITests: XCTestCase {
    private let base = URL(string: "https://api.example.test")!

    private func makeAPI(token: String? = "tok", baseURL: URL? = nil) -> RESTRemoteAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return RESTRemoteAPI(baseURL: baseURL ?? base, session: URLSession(configuration: configuration), tokens: StaticToken(token: token))
    }

    private func response(_ url: URL, status: Int = 200, type: String = "application/json") -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": type])!
    }

    override func tearDown() { StubURLProtocol.handler = nil }

    // MARK: Requests

    func testPushSendsBearerTokenAndTheServersMutationShapeAndDecodesTheAck() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/sync/push")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: StubURLProtocol.body(of: request)) as? [String: Any])
            XCTAssertEqual(json["deviceId"] as? String, "dev-1")
            let mutation = try XCTUnwrap((json["mutations"] as? [[String: Any]])?.first)
            XCTAssertEqual(mutation["id"] as? String, "m1")
            XCTAssertEqual(mutation["recordId"] as? String, "t1")
            XCTAssertEqual(mutation["projectId"] as? String, "p1")
            XCTAssertNil(mutation["createdAt"], "local bookkeeping must not leak to the server")
            return (self.response(request.url!), Data(#"{"accepted":["m1"],"rejected":[{"id":"m2","reason":"forbidden"}],"cursor":5}"#.utf8))
        }
        let m = Mutation(id: "m1", recordID: "t1", kind: .task, projectID: "p1",
                         fields: [Field.title: Stamped(value: .string("x"), stamp: HLC(wall: 1, counter: 0, node: "a"))])
        let ack = try await makeAPI().push(deviceID: "dev-1", mutations: [m])
        XCTAssertEqual(ack.accepted, ["m1"])
        XCTAssertEqual(ack.rejected, [PushRejection(id: "m2", reason: "forbidden")])
        XCTAssertEqual(ack.cursor, 5)
    }

    func testPullSendsCursorAndLimitAndDecodesRecords() async throws {
        StubURLProtocol.handler = { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(items?.first { $0.name == "since" }?.value, "12")
            XCTAssertEqual(items?.first { $0.name == "limit" }?.value, "50")
            let body = #"{"records":[{"id":"t1","kind":"task","projectId":"p1","seq":13,"fields":{"title":{"value":"x","stamp":"000000000000001-0000-a"}}}],"cursor":13,"hasMore":true}"#
            return (self.response(request.url!), Data(body.utf8))
        }
        let page = try await makeAPI().pull(since: 12, limit: 50)
        XCTAssertEqual(page.records.first?.id, "t1")
        XCTAssertEqual(page.cursor, 13)
        XCTAssertTrue(page.hasMore)
    }

    func testMembersAndDeviceRegistration() async throws {
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/v1/users": return (self.response(request.url!), Data(#"{"users":[{"id":"alice","name":"Alice"}]}"#.utf8))
            case "/v1/devices":
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: StubURLProtocol.body(of: request)) as? [String: String])
                XCTAssertEqual(json, ["deviceId": "dev-1", "apnsToken": "abc123"])
                return (self.response(request.url!, status: 204), Data())
            default: throw URLError(.badURL)
            }
        }
        let api = makeAPI()
        let members = try await api.members()
        XCTAssertEqual(members, [Member(id: "alice", name: "Alice")])
        try await api.registerDevice(deviceID: "dev-1", apnsToken: "abc123")
    }

    func testProjectIDsAreEncodedExactlyOnceAndCannotAddPathSegments() async throws {
        var seen: String?
        StubURLProtocol.handler = { request in
            seen = request.url?.absoluteString
            return (self.response(request.url!), Data("{}".utf8))
        }
        try await makeAPI().addMember(projectID: "a b/c", userID: "bob")
        XCTAssertEqual(seen, "https://api.example.test/v1/projects/a%20b%2Fc/members")
    }

    func testABaseURLWithAPathPrefixIsRespected() async throws {
        var seen: String?
        StubURLProtocol.handler = { request in
            seen = request.url?.absoluteString
            return (self.response(request.url!), Data(#"{"users":[]}"#.utf8))
        }
        _ = try await makeAPI(baseURL: URL(string: "https://example.test/api/")!).members()
        XCTAssertEqual(seen, "https://example.test/api/v1/users")
    }

    func testWithoutATokenNoRequestIsMade() async {
        StubURLProtocol.handler = { _ in XCTFail("must not hit the network without credentials"); throw URLError(.badURL) }
        do { _ = try await makeAPI(token: nil).pull(since: 0, limit: 1); XCTFail("expected unauthorized") }
        catch { XCTAssertEqual(error as? RemoteError, .unauthorized) }
    }

    // MARK: Error mapping

    func testHTTPStatusesMapToTransientOrPermanentErrors() async {
        let cases: [(Int, String?, RemoteError)] = [
            (401, nil, .unauthorized),
            (503, #"{"error":"busy"}"#, .server(status: 503, code: "busy")),
            (422, #"{"error":"bad_stamp:title"}"#, .server(status: 422, code: "bad_stamp:title")),
            (500, "not json", .server(status: 500, code: nil)),
        ]
        for (status, body, expected) in cases {
            StubURLProtocol.handler = { request in (self.response(request.url!, status: status), Data((body ?? "").utf8)) }
            do { _ = try await makeAPI().pull(since: 0, limit: 1); XCTFail("expected an error for \(status)") }
            catch { XCTAssertEqual(error as? RemoteError, expected, "status \(status)") }
        }
        XCTAssertTrue(RemoteError.server(status: 503, code: nil).isTransient)
        XCTAssertFalse(RemoteError.server(status: 422, code: nil).isTransient)
    }

    func testConnectivityFailuresMapToOffline() async {
        for code in [URLError.Code.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .dnsLookupFailed] {
            StubURLProtocol.handler = { _ in throw URLError(code) }
            do { _ = try await makeAPI().members(); XCTFail("expected offline for \(code)") }
            catch { XCTAssertEqual(error as? RemoteError, .offline, "\(code)") }
        }
    }

    func testCancellationIsNotReportedAsAFailure() {
        XCTAssertTrue(RESTRemoteAPI.map(URLError(.cancelled)) is CancellationError)
        XCTAssertTrue(RESTRemoteAPI.map(CancellationError()) is CancellationError)
    }

    func testAnUnparseableSuccessBodyIsAnInvalidResponseNotACrash() async {
        StubURLProtocol.handler = { request in (self.response(request.url!), Data("<html>captive portal</html>".utf8)) }
        do { _ = try await makeAPI().pull(since: 0, limit: 1); XCTFail("expected invalidResponse") }
        catch { XCTAssertEqual(error as? RemoteError, .invalidResponse) }
    }

    // MARK: Realtime stream

    func testServerSentEventsAreParsedIntoHintsAndHeartbeatsAreIgnored() async throws {
        let stream = "retry: 2000\n\nid: 5\nevent: hello\ndata: {\"cursor\":5}\n\n: ping\n\nid: 6\nevent: changed\ndata: {\"cursor\":6,\"projectId\":\"p1\"}\n\n"
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/events")
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "deviceId" }?.value, "dev-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            return (self.response(request.url!, type: "text/event-stream"), Data(stream.utf8))
        }
        var events: [RemoteEvent] = []
        for try await event in makeAPI().events(deviceID: "dev-1") { events.append(event) }
        XCTAssertEqual(events, [.hello(cursor: 5), .changed(cursor: 6, projectID: "p1")])
    }
}
