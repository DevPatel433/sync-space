import Foundation

struct SSEMessage: Equatable {
    var event: String
    var data: String
    var id: String?
}

/// Incremental Server-Sent Events parser (WHATWG "event stream" format). Feed it one line at a time
/// (without the newline). A blank line dispatches the buffered event; lines starting with ":" are
/// comments (the server's heartbeat) and are ignored.
struct SSEParser {
    private var event = "message"
    private var data: [String] = []
    private var id: String?

    mutating func feed(line: String) -> SSEMessage? {
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil }

        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }

        switch field {
        case "event": event = String(value)
        case "data": data.append(String(value))
        case "id": id = String(value)
        default: break // "retry" and unknown fields are ignored
        }
        return nil
    }

    private mutating func dispatch() -> SSEMessage? {
        defer {
            event = "message"
            data = []
        }
        guard !data.isEmpty else { return nil }
        return SSEMessage(event: event, data: data.joined(separator: "\n"), id: id)
    }
}
