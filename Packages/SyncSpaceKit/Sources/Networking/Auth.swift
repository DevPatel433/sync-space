import Foundation
import Security
import SyncCore

public struct Session: Codable, Equatable, Sendable {
    public let userID: String
    public let displayName: String
    public let token: String

    public init(userID: String, displayName: String, token: String) {
        self.userID = userID
        self.displayName = displayName
        self.token = token
    }
}

/// Demo sign-in against the reference backend. In production this is where Sign in with Apple's
/// identity token would be exchanged for a session token; everything downstream only sees `Session`.
public struct AuthClient: Sendable {
    private let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func signIn(name: String) async throws -> Session {
        struct Body: Encodable { let name: String }
        struct Response: Decodable {
            struct User: Decodable { let id: String; let name: String }
            let user: User
            let token: String
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("/v1/auth/login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(name: name))
        request.timeoutInterval = 15
        do {
            let (data, response) = try await session.data(for: request)
            try RESTRemoteAPI.validate(response, body: data)
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            return Session(userID: decoded.user.id, displayName: decoded.user.name, token: decoded.token)
        } catch {
            throw RESTRemoteAPI.map(error)
        }
    }
}

public protocol SessionStoring: AuthTokenProviding {
    func load() -> Session?
    func save(_ session: Session) throws
    func clear()
}

/// Stores the session in the Keychain. `AfterFirstUnlock` (not `WhenUnlocked`) so a background sync
/// woken by a silent push can still authenticate while the phone is locked.
public final class KeychainSessionStore: SessionStoring, @unchecked Sendable {
    private let service: String
    private let account = "session"

    public init(service: String = "com.syncspace.session") { self.service = service }

    public func currentToken() async -> String? { load()?.token }

    public func load() -> Session? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    public func save(_ session: Session) throws {
        let data = try JSONEncoder().encode(session)
        clear()
        var attributes = baseQuery()
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unhandled(status) }
    }

    public func clear() {
        SecItemDelete(baseQuery() as CFDictionary)
    }

    private func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
}

public enum KeychainError: Error, Equatable {
    case unhandled(OSStatus)
}

/// In-memory session holder for tests, previews and demo mode.
public final class InMemorySessionStore: SessionStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var session: Session?

    public init(session: Session? = nil) { self.session = session }

    public func currentToken() async -> String? { load()?.token }
    public func load() -> Session? { lock.lock(); defer { lock.unlock() }; return session }
    public func save(_ session: Session) throws { lock.lock(); self.session = session; lock.unlock() }
    public func clear() { lock.lock(); session = nil; lock.unlock() }
}
