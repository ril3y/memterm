import Foundation

/// FR-66 wire format for `memterm agent …` ↔ the app's socket: one JSON
/// object per line each way. Requests are size-capped BEFORE parsing. The
/// token travels in the request body (from the CLI's environment), never in
/// argv, and is never echoed back.
public enum AgentWire {
    public static let maxRequestBytes = 16 * 1024
    public static let maxWaitSeconds = 600.0

    public enum Op: String, Sendable { case list, send, inbox, status, cancel }

    public struct Request: Equatable, Sendable {
        public var op: Op
        public var token: String
        public var to: String?
        public var body: String?
        public var id: String?
        public var peek: Bool
        public var wait: Double?

        public init(op: Op, token: String, to: String? = nil, body: String? = nil,
                    id: String? = nil, peek: Bool = false, wait: Double? = nil) {
            self.op = op; self.token = token; self.to = to; self.body = body
            self.id = id; self.peek = peek; self.wait = wait
        }
    }

    public enum DecodeError: String, Error, Equatable { case tooLarge, malformed }

    public static func encode(_ request: Request) -> Data {
        var object: [String: Any] = ["op": request.op.rawValue, "token": request.token]
        if let to = request.to { object["to"] = to }
        if let body = request.body { object["body"] = body }
        if let id = request.id { object["id"] = id }
        if request.peek { object["peek"] = true }
        if let wait = request.wait { object["wait"] = wait }
        return line(object)
    }

    public static func decodeRequest(_ data: Data) -> Result<Request, DecodeError> {
        guard data.count <= maxRequestBytes else { return .failure(.tooLarge) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let opName = object["op"] as? String, let op = Op(rawValue: opName),
              let token = object["token"] as? String, !token.isEmpty else { return .failure(.malformed) }
        var wait = object["wait"] as? Double
        if let w = wait { wait = min(max(0, w), maxWaitSeconds) }
        return .success(Request(op: op, token: token, to: object["to"] as? String,
                                body: object["body"] as? String, id: object["id"] as? String,
                                peek: object["peek"] as? Bool ?? false, wait: wait))
    }

    /// Responses: `{"ok":true, …}` or `{"ok":false,"error":"…"}`.
    public static func ok(_ fields: [String: Any] = [:]) -> Data {
        var object = fields
        object["ok"] = true
        return line(object)
    }

    public static func error(_ message: String) -> Data {
        line(["ok": false, "error": message])
    }

    public static func decodeResponse(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func line(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }
}
