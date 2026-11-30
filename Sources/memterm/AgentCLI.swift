import Foundation
import MemtermCore

/// FR-66: `memterm agent list | send | inbox | status | cancel`, run by an
/// agent (or anything) inside an enrolled memterm pane. Talks to the running
/// app over the socket named in the pane's environment; the credential comes
/// from the environment too and never appears in argv or output.
///
/// Exit codes: 0 ok, 1 refused, 2 usage, 3 not inside an enrolled pane,
/// 75 unknown outcome (connection closed before a reply; retry with the same
/// --id to dedupe).
enum AgentCLI {
    static let usage = """
        usage: memterm agent list
               memterm agent send <handle> <message…> [--id <request-id>]
               memterm agent inbox [--wait <seconds>] [--peek]
               memterm agent status <message-id>
               memterm agent cancel <message-id>
        """

    static func run(_ args: [String]) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        guard let socketPath = env["MEMTERM_AGENT_SOCKET"], let token = env["MEMTERM_AGENT_TOKEN"],
              !socketPath.isEmpty, !token.isEmpty else {
            FileHandle.standardError.write(Data("memterm agent: not inside an enrolled memterm pane (agent messaging is off, or this shell started before it was turned on)\n".utf8))
            return 3
        }
        guard let opName = args.first, let op = AgentWire.Op(rawValue: opName) else {
            print(usage)
            return 2
        }
        var rest = Array(args.dropFirst())
        func takeFlag(_ name: String) -> String? {
            guard let i = rest.firstIndex(of: name), i + 1 < rest.count else { return nil }
            let value = rest[i + 1]
            rest.removeSubrange(i...(i + 1))
            return value
        }
        func takeSwitch(_ name: String) -> Bool {
            guard let i = rest.firstIndex(of: name) else { return false }
            rest.remove(at: i)
            return true
        }
        var request = AgentWire.Request(op: op, token: token)
        switch op {
        case .list:
            break
        case .send:
            request.id = takeFlag("--id")
            guard rest.count >= 2 else { print(usage); return 2 }
            request.to = rest[0]
            request.body = rest.dropFirst().joined(separator: " ")
        case .inbox:
            if let raw = takeFlag("--wait") {
                guard let wait = Double(raw), wait.isFinite, wait >= 0 else { print(usage); return 2 }
                request.wait = min(wait, AgentWire.maxWaitSeconds)
            }
            request.peek = takeSwitch("--peek")
        case .status, .cancel:
            guard let id = rest.first else { print(usage); return 2 }
            request.id = id
        }
        let timeout = (request.wait ?? 0) + 15
        guard let reply = exchange(socketPath: socketPath, request: AgentWire.encode(request),
                                   timeout: timeout),
              let response = AgentWire.decodeResponse(reply) else {
            FileHandle.standardError.write(Data("memterm agent: unknown: connection closed\n".utf8))
            return 75
        }
        guard response["ok"] as? Bool == true else {
            FileHandle.standardError.write(Data("memterm agent: refused: \(response["error"] as? String ?? "unknown")\n".utf8))
            return 1
        }
        switch op {
        case .list:
            // handle, current tab label, agent kind and state ("-" when the
            // pane runs no agent).
            for peer in response["peers"] as? [[String: Any]] ?? [] {
                let fields = [peer["handle"] as? String ?? "", peer["label"] as? String ?? "",
                              peer["kind"] as? String ?? "-", peer["state"] as? String ?? "-"]
                print(fields.joined(separator: "\t"))
            }
        case .send:
            print("queued \(response["id"] as? String ?? "")")
        case .inbox:
            let messages = response["messages"] as? [[String: Any]] ?? []
            if messages.isEmpty { print("(no messages)") }
            for m in messages {
                print("[\(m["id"] as? String ?? "")] from \(m["label"] as? String ?? "") (\(m["from"] as? String ?? "")):")
                print(m["body"] as? String ?? "")
            }
        case .status:
            print(response["status"] as? String ?? "unknown")
        case .cancel:
            print("cancelled")
        }
        return 0
    }

    /// One request line out, one reply line back.
    /// True when something accepts connections on the socket (start-up
    /// check: never replace a live listener).
    static func isListening(socketPath: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return connectSocket(fd, socketPath)
    }

    private static func connectSocket(_ fd: Int32, _ socketPath: String) -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }

    static func exchange(socketPath: String, request: Data, timeout: Double) -> Data? {
        signal(SIGPIPE, SIG_IGN)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        guard connectSocket(fd, socketPath) else { return nil }
        let seconds = min(max(timeout, 1), AgentWire.maxWaitSeconds + 60)
        var tv = timeval(tv_sec: Int(seconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var offset = 0
        while offset < request.count {
            let n = request.withUnsafeBytes { write(fd, $0.baseAddress! + offset, request.count - offset) }
            guard n > 0 else { return nil }
            offset += n
        }
        return readReply(fd)
    }

    private static func readReply(_ fd: Int32) -> Data? {
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while reply.count < 1 << 20 {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            reply.append(buffer, count: n)
            if buffer[n - 1] == 0x0A { break }
        }
        return reply.isEmpty ? nil : reply
    }
}
