import Foundation

/// How the app wires itself, decided once at launch.
///
/// - `live`: real REST/SSE backend, SwiftData on disk, Keychain session.
/// - `demo`: in-process loopback server with seeded data and a simulated teammate. Needs no backend.
/// - `uiTesting`: like demo but starts empty and in-memory, so UI tests are deterministic.
enum LaunchMode: Equatable {
    case live(baseURL: URL)
    case demo
    case uiTesting

    var isLive: Bool { if case .live = self { true } else { false } }
    /// Simulated modes expose the offline / teammate controls in the account menu.
    var isSimulated: Bool { !isLive }

    static func current(arguments: [String] = ProcessInfo.processInfo.arguments, bundle: Bundle = .main) -> LaunchMode {
        if arguments.contains("-UITesting") { return .uiTesting }
        if arguments.contains("-DemoMode") { return .demo }
        let raw = bundle.object(forInfoDictionaryKey: "SyncSpaceBackendURL") as? String ?? "http://localhost:8080"
        guard let url = URL(string: raw), url.scheme != nil else { return .demo }
        return .live(baseURL: url)
    }
}
