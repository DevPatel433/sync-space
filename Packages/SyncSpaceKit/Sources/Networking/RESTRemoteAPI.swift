import Foundation
import SyncCore

public protocol AuthTokenProviding: Sendable {
    func currentToken() async -> String?
}

/// `RemoteAPI` over the SyncSpace REST + SSE backend (`backend/`).
///
/// Error policy: anything that means "the network isn't there right now" maps to `RemoteError.offline`
/// and 5xx/429/408 are transient; both are retried with backoff by the engine. 401 and other 4xx are
/// permanent, so the engine stops and surfaces them instead of hammering the server.
public struct RESTRemoteAPI: RemoteAPI {
    private let baseURL: URL
    private let session: URLSession
    private let tokens: AuthTokenProviding

    public init(baseURL: URL, session: URLSession = .shared, tokens: AuthTokenProviding) {
        self.baseURL = baseURL
        self.session = session
        self.tokens = tokens
    }

    // MARK: RemoteAPI

    public func push(deviceID: String, mutations: [Mutation]) async throws -> PushResponse {
        struct Body: Encodable { let deviceId: String; let mutations: [Mutation] }
        let body = try JSONEncoder().encode(Body(deviceId: deviceID, mutations: mutations))
        return try await send(try await makeRequest("POST", "/v1/sync/push", body: body))
    }

    public func pull(since cursor: Int, limit: Int) async throws -> PullResponse {
        let query = [URLQueryItem(name: "since", value: String(cursor)), URLQueryItem(name: "limit", value: String(limit))]
        return try await send(try await makeRequest("GET", "/v1/sync/pull", query: query))
    }

    public func members() async throws -> [Member] {
        struct Response: Decodable { let users: [Member] }
        let response: Response = try await send(try await makeRequest("GET", "/v1/users"))
        return response.users
    }

    public func addMember(projectID: String, userID: String) async throws {
        struct Body: Encodable { let userId: String }
        // Strict: only RFC 3986 unreserved characters pass through, so an id can never add a path segment.
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = projectID.addingPercentEncoding(withAllowedCharacters: unreserved) ?? projectID
        let body = try JSONEncoder().encode(Body(userId: userID))
        _ = try await sendRaw(try await makeRequest("POST", "/v1/projects/\(encoded)/members", body: body))
    }

    public func registerDevice(deviceID: String, apnsToken: String) async throws {
        struct Body: Encodable { let deviceId: String; let apnsToken: String }
        let body = try JSONEncoder().encode(Body(deviceId: deviceID, apnsToken: apnsToken))
        _ = try await sendRaw(try await makeRequest("POST", "/v1/devices", body: body))
    }

    public func events(deviceID: String) -> AsyncThrowingStream<RemoteEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = try await makeRequest("GET", "/v1/events", query: [URLQueryItem(name: "deviceId", value: deviceID)])
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    request.timeoutInterval = 60 // server heartbeats every 15s; silence means a dead connection
                    let (bytes, response) = try await session.bytes(for: request)
                    try Self.validate(response, body: nil)

                    var parser = SSEParser()
                    var line: [UInt8] = []
                    // Split on "\n" manually: `bytes.lines` drops empty lines, and SSE uses a blank line as the event terminator.
                    for try await byte in bytes {
                        guard byte == 0x0A else { line.append(byte); continue }
                        var text = String(decoding: line, as: UTF8.self)
                        line.removeAll(keepingCapacity: true)
                        if text.hasSuffix("\r") { text.removeLast() }
                        if let message = parser.feed(line: text), let event = Self.decode(message) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.map(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Plumbing

    private func makeRequest(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil) async throws -> URLRequest {
        // `path` is already percent-encoded. Setting `percentEncodedPath` keeps it as is; going through
        // `appendingPathComponent` would encode the `%` signs a second time.
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw RemoteError.invalidResponse
        }
        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.percentEncodedPath = basePath + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw RemoteError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 30
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        guard let token = await tokens.currentToken() else { throw RemoteError.unauthorized }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await sendRaw(request)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw RemoteError.invalidResponse
        }
    }

    private func sendRaw(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            try Self.validate(response, body: data)
            return data
        } catch {
            throw Self.map(error)
        }
    }

    static func validate(_ response: URLResponse, body: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw RemoteError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw RemoteError.unauthorized }
            struct ErrorBody: Decodable { let error: String? }
            let code = body.flatMap { try? JSONDecoder().decode(ErrorBody.self, from: $0).error }
            throw RemoteError.server(status: http.statusCode, code: code)
        }
    }

    static func map(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let remote = error as? RemoteError { return remote }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
                 .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed:
                return RemoteError.offline
            case .cancelled:
                return CancellationError()
            default:
                return RemoteError.invalidResponse
            }
        }
        return error
    }

    static func decode(_ message: SSEMessage) -> RemoteEvent? {
        struct Payload: Decodable { let cursor: Int; let projectId: String? }
        guard let data = message.data.data(using: .utf8), let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        switch message.event {
        case "hello": return .hello(cursor: payload.cursor)
        case "changed": return payload.projectId.map { .changed(cursor: payload.cursor, projectID: $0) }
        default: return nil
        }
    }
}
