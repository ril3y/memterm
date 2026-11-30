import AppKit
import MemtermCore

/// FR-66: the running app's side of `memterm agent …`. A Unix socket (mode
/// 0600, in the state dir) that exists only while `[agents] messaging` is on;
/// requests are size-capped before parsing and handled on the main thread,
/// where the mailbox lives. Never writes into any terminal.
final class AgentMailServer {
    private unowned let app: MemtermAppDelegate
    let mailbox = AgentMailbox()
    private let io = DispatchQueue(label: "memterm.agent-mail.io")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var activeConnections = 0             // io queue only
    static let maxConnections = 32
    static let maxWaiters = 16
    private struct Waiter {
        let fd: Int32
        let token: String
        let paneId: String
        let peek: Bool
        let timer: DispatchSourceTimer
    }
    private var waiters: [Waiter] = []            // main only
    private(set) var isRunning = false
    var probeWaiterCount: Int { waiters.count }

    init(app: MemtermAppDelegate) { self.app = app }

    var socketURL: URL { MemoryEngine.baseDir.appendingPathComponent("agent.sock") }

    // MARK: Lifecycle

    /// Starts or stops with the config. Stopping is the kill switch: the
    /// socket goes, waits are cancelled, every queue is dropped.
    func apply(enabled: Bool) {
        if enabled, !isRunning { start() }
        if !enabled, isRunning { stop() }
    }

    private func start() {
        let path = socketURL.path
        guard path.utf8.count < 100 else {
            NSLog("memterm: agent messaging socket path too long: \(path)")
            return
        }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let oldMask = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            close(fd)
            unlink(path)
            return
        }
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
        source.setEventHandler { [weak self] in self?.acceptOne() }
        source.resume()
        acceptSource = source
        isRunning = true
    }

    private func stop() {
        isRunning = false
        acceptSource?.cancel()
        acceptSource = nil
        if listenFD >= 0 { close(listenFD) }
        listenFD = -1
        unlink(socketURL.path)
        for waiter in waiters { finish(waiter, AgentWire.error("cancelled: messaging paused")) }
        waiters.removeAll()
        mailbox.pause()
        app.agentMailChanged()
    }

    // MARK: Enrollment (called when a pane's shell is spawned)

    /// Environment entries for a freshly spawned shell, enrolling the pane;
    /// nil while messaging is off (the pane stays unenrolled until a new spawn).
    func enrollmentEnvironment(paneId: String, workspaceId: String, label: String) -> [String]? {
        guard isRunning else { return nil }
        let token = mailbox.enroll(paneId: paneId, workspaceId: workspaceId, label: label)
        var entries = ["MEMTERM_AGENT_SOCKET=\(socketURL.path)",
                       "MEMTERM_AGENT_TOKEN=\(token)",
                       "MEMTERM_AGENT_HANDLE=\(paneId)"]
        if let dir = Bundle.main.executableURL?.deletingLastPathComponent().path {
            entries.append("MEMTERM_CLI=\(dir)/memterm")
        }
        return entries
    }

    /// The pane's shell exited, the pane closed, or it moved workspace.
    func revoke(paneId: String) {
        guard mailbox.isEnrolled(paneId: paneId) else { return }
        mailbox.revoke(paneId: paneId)
        for waiter in waiters where waiter.paneId == paneId {
            finish(waiter, AgentWire.error("cancelled: pane no longer enrolled"))
        }
        waiters.removeAll { $0.paneId == paneId }
        app.agentMailChanged()
    }

    // MARK: Connections

    private func acceptOne() {  // io queue
        let fd = accept(listenFD, nil, nil)
        guard fd >= 0 else { return }
        guard activeConnections < Self.maxConnections else { close(fd); return }
        activeConnections += 1
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= AgentWire.maxRequestBytes {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            data.append(buffer, count: n)
            if buffer[n - 1] == 0x0A { break }
        }
        if data.last == 0x0A { data.removeLast() }
        switch AgentWire.decodeRequest(data) {
        case .failure(let error):
            writeAndClose(fd, AgentWire.error(error == .tooLarge ? "request too large" : "malformed request"))
        case .success(let request):
            DispatchQueue.main.async { [weak self] in self?.handle(request, fd: fd) }
        }
    }

    private func writeAndClose(_ fd: Int32, _ reply: Data) {
        io.async { [weak self] in
            reply.withUnsafeBytes { _ = write(fd, $0.baseAddress, reply.count) }
            close(fd)
            self?.activeConnections -= 1
        }
    }

    // MARK: Requests (main thread)

    private func handle(_ request: AgentWire.Request, fd: Int32) {
        guard isRunning else { writeAndClose(fd, AgentWire.error("messaging is off")); return }
        let token = request.token
        switch request.op {
        case .list:
            guard let peers = mailbox.list(token: token) else {
                writeAndClose(fd, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            writeAndClose(fd, AgentWire.ok(["peers": peers.map { ["handle": $0.handle, "label": $0.label] }]))
        case .send:
            switch mailbox.send(token: token, to: request.to ?? "", body: request.body ?? "",
                                requestId: request.id) {
            case .queued(let id):
                writeAndClose(fd, AgentWire.ok(["id": id]))
                if let to = request.to { serveWaiters(paneId: to) }
                app.agentMailChanged()
            case .refused(let reason):
                writeAndClose(fd, AgentWire.error(reason.rawValue))
            }
        case .inbox:
            guard let messages = mailbox.inbox(token: token, peek: true) else {
                writeAndClose(fd, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            if messages.isEmpty, let wait = request.wait, wait > 0,
               let paneId = mailbox.paneId(forToken: token) {
                guard waiters.count < Self.maxWaiters else {
                    writeAndClose(fd, AgentWire.error("too many waiters")); return
                }
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + wait)
                let waiter = Waiter(fd: fd, token: token, paneId: paneId, peek: request.peek, timer: timer)
                timer.setEventHandler { [weak self] in self?.timeOut(fd: fd) }
                timer.resume()
                waiters.append(waiter)
                return
            }
            deliverInbox(fd: fd, token: token, peek: request.peek)
        case .status:
            writeAndClose(fd, AgentWire.ok(["status": mailbox.status(token: token, id: request.id ?? "").rawValue]))
        case .cancel:
            if mailbox.cancel(token: token, id: request.id ?? "") {
                writeAndClose(fd, AgentWire.ok())
                app.agentMailChanged()
            } else {
                writeAndClose(fd, AgentWire.error("not cancellable"))
            }
        }
    }

    private func deliverInbox(fd: Int32, token: String, peek: Bool) {
        let messages = mailbox.inbox(token: token, peek: peek) ?? []
        writeAndClose(fd, AgentWire.ok(["messages": messages.map {
            ["id": $0.id, "from": $0.senderHandle, "label": $0.senderLabel, "body": $0.body]
        }]))
        if !peek, !messages.isEmpty { app.agentMailChanged() }
    }

    /// New mail for a pane: the oldest waiter on it claims it (main thread, so
    /// two waiters can never take the same message).
    private func serveWaiters(paneId: String) {
        guard let index = waiters.firstIndex(where: { $0.paneId == paneId }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.timer.cancel()
        deliverInbox(fd: waiter.fd, token: waiter.token, peek: waiter.peek)
    }

    private func timeOut(fd: Int32) {
        guard let index = waiters.firstIndex(where: { $0.fd == fd }) else { return }
        let waiter = waiters.remove(at: index)
        finish(waiter, AgentWire.ok(["messages": [[String: Any]]()]))
    }

    private func finish(_ waiter: Waiter, _ reply: Data) {
        waiter.timer.cancel()
        writeAndClose(waiter.fd, reply)
    }
}
