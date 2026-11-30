import AppKit
import MemtermCore

/// FR-66: the running app's side of `memterm agent …`. A Unix socket (mode
/// 0600, in the state dir) that exists only while `[agents] messaging` is on.
/// Never writes into any terminal.
///
/// Ownership: every descriptor belongs to the io queue. Connections are
/// nonblocking, each with absolute deadlines (5 s to send a request, 5 s to
/// take a reply), so one slow client never holds the queue. Requests are
/// size-capped before parsing and handled on the main thread, where the
/// mailbox lives. Inbox replies carry a mailbox reservation that is committed
/// only once the reply was fully written, and released otherwise. Pausing
/// bumps the server generation, closes the listener in its source's cancel
/// handler and closes every connection of the old generation.
final class AgentMailServer {
    private unowned let app: MemtermAppDelegate
    let mailbox = AgentMailbox()
    private let io = DispatchQueue(label: "memterm.agent-mail.io")
    static let maxConnections = 32
    static let maxWaiters = 16
    static let ioDeadline: TimeInterval = 5

    // io queue state
    private final class Connection {
        let fd: Int32
        let generation: Int
        var buffer = Data()
        var source: DispatchSourceProtocol?
        var deadline: DispatchSourceTimer?
        var closed = false
        init(fd: Int32, generation: Int) { self.fd = fd; self.generation = generation }
    }
    private var connections: [Int32: Connection] = [:]
    private var listenSource: DispatchSourceRead?
    private var ioGeneration = 0

    // main state
    private struct Waiter {
        let fd: Int32
        let generation: Int
        let token: String
        let paneId: String
        let peek: Bool
        let timer: DispatchSourceTimer
    }
    private var waiters: [Waiter] = []
    private var generation = 0
    private var socketInode: ino_t?
    private var expiryTimer: Timer?
    private(set) var isRunning = false
    var probeWaiterCount: Int { waiters.count }

    init(app: MemtermAppDelegate) { self.app = app }

    var socketURL: URL { MemoryEngine.baseDir.appendingPathComponent("agent.sock") }

    // MARK: Lifecycle

    /// Starts or stops with the config. Stopping is the kill switch.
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
        // Never remove something that isn't a stale socket of ours.
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                NSLog("memterm: agent messaging: \(path) exists and is not a socket; not starting")
                return
            }
            if AgentCLI.isListening(socketPath: path) {
                NSLog("memterm: agent messaging: another process is listening on \(path); not starting")
                return
            }
            unlink(path)
        }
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
        guard bound == 0 else { close(fd); return }     // we created nothing: nothing to unlink
        guard chmod(path, 0o600) == 0, listen(fd, 16) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            unlink(path)
            return
        }
        var bound_st = stat()
        socketInode = lstat(path, &bound_st) == 0 ? bound_st.st_ino : nil
        generation += 1
        let gen = generation
        io.async { [self] in
            ioGeneration = gen
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
            source.setEventHandler { [weak self] in self?.acceptPending(listenFD: fd, generation: gen) }
            source.setCancelHandler { close(fd) }
            source.resume()
            listenSource = source
        }
        isRunning = true
        expiryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, self.mailbox.expireNow() else { return }
            self.app.agentMailChanged()
        }
    }

    private func stop() {
        isRunning = false
        generation += 1
        expiryTimer?.invalidate()
        expiryTimer = nil
        for waiter in waiters { waiter.timer.cancel() }
        let gone = waiters
        waiters.removeAll()
        // Unlink only the socket we bound.
        var st = stat()
        let path = socketURL.path
        if let inode = socketInode, lstat(path, &st) == 0, st.st_ino == inode { unlink(path) }
        socketInode = nil
        io.async { [self] in
            ioGeneration = -1
            listenSource?.cancel()          // its cancel handler closes the listener
            listenSource = nil
            for waiter in gone { sendLocked(waiter.fd, AgentWire.error("cancelled: messaging paused"), done: nil) }
            for connection in Array(connections.values) where !gone.contains(where: { $0.fd == connection.fd }) {
                closeLocked(connection)
            }
        }
        mailbox.pause()
        app.agentMailChanged()
    }

    // MARK: Enrollment (called when a pane's shell is spawned)

    /// Environment entries for a freshly spawned shell, enrolling the pane in
    /// a new generation (the previous one is revoked through the server, so
    /// its waits end too). Nil while messaging is off or no secure token can
    /// be made: the pane stays unenrolled until a new spawn.
    func enrollmentEnvironment(paneId: String, workspaceId: String, label: String) -> [String]? {
        guard isRunning else { return nil }
        revoke(paneId: paneId)
        guard let token = mailbox.enroll(paneId: paneId, workspaceId: workspaceId, label: label) else {
            return nil
        }
        var entries = ["MEMTERM_AGENT_SOCKET=\(socketURL.path)",
                       "MEMTERM_AGENT_TOKEN=\(token)",
                       "MEMTERM_AGENT_HANDLE=\(paneId)"]
        if let path = Bundle.main.executablePath { entries.append("MEMTERM_CLI=\(path)") }
        return entries
    }

    /// Mailbox variables are never inherited: a shell gets fresh ones or none.
    static func strippingMailEnvironment(_ environment: [String]) -> [String] {
        environment.filter { !$0.hasPrefix("MEMTERM_AGENT_") && !$0.hasPrefix("MEMTERM_CLI=") }
    }

    /// The pane's shell exited, the pane closed, it moved workspace, or it is
    /// about to re-enroll.
    func revoke(paneId: String) {
        let hadWaiters = waiters.contains { $0.paneId == paneId }
        guard mailbox.isEnrolled(paneId: paneId) || hadWaiters else { return }
        mailbox.revoke(paneId: paneId)
        for waiter in waiters where waiter.paneId == paneId {
            waiter.timer.cancel()
            reply(waiter.fd, waiter.generation, AgentWire.error("cancelled: pane no longer enrolled"))
        }
        waiters.removeAll { $0.paneId == paneId }
        app.agentMailChanged()
    }

    // MARK: Connections (io queue)

    private func acceptPending(listenFD: Int32, generation gen: Int) {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }       // EAGAIN: drained
            guard gen == ioGeneration, connections.count < Self.maxConnections else { close(fd); continue }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let connection = Connection(fd: fd, generation: gen)
            connections[fd] = connection
            armDeadline(connection)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
            source.setEventHandler { [weak self] in self?.readAvailable(connection) }
            connection.source = source
            source.resume()
        }
    }

    private func armDeadline(_ connection: Connection) {
        connection.deadline?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: io)
        timer.schedule(deadline: .now() + Self.ioDeadline)
        timer.setEventHandler { [weak self] in self?.closeLocked(connection) }
        timer.resume()
        connection.deadline = timer
    }

    private func readAvailable(_ connection: Connection) {
        guard !connection.closed else { return }
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(connection.fd, &chunk, chunk.count)
            if n > 0 {
                connection.buffer.append(chunk, count: n)
                if connection.buffer.count > AgentWire.maxRequestBytes {
                    sendLocked(connection.fd, AgentWire.error("request too large"), done: nil)
                    return
                }
                if connection.buffer.contains(0x0A) { break }
                continue
            }
            if n == 0 { closeLocked(connection); return }        // peer gone mid-request
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            closeLocked(connection)
            return
        }
        // A full request: stop the request deadline; keep watching for EOF so
        // a waiter that goes away is noticed before anything is reserved.
        connection.deadline?.cancel()
        connection.deadline = nil
        var line = connection.buffer
        if let newline = line.firstIndex(of: 0x0A) { line = line.prefix(upTo: newline) }
        connection.buffer.removeAll()
        let fd = connection.fd, gen = connection.generation
        (connection.source as? DispatchSourceRead)?.setEventHandler { [weak self] in
            self?.watchForHangUp(connection)
        }
        switch AgentWire.decodeRequest(Data(line)) {
        case .failure(let error):
            sendLocked(fd, AgentWire.error(error == .tooLarge ? "request too large" : "malformed request"), done: nil)
        case .success(let request):
            DispatchQueue.main.async { [weak self] in self?.handle(request, fd: fd, generation: gen) }
        }
    }

    private func watchForHangUp(_ connection: Connection) {
        var byte: UInt8 = 0
        let n = read(connection.fd, &byte, 1)
        if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            let fd = connection.fd
            closeLocked(connection)
            DispatchQueue.main.async { [weak self] in self?.clientWentAway(fd: fd) }
        }
    }

    /// Writes the whole reply (nonblocking, with a deadline) then closes;
    /// `done` learns whether every byte was written.
    private func sendLocked(_ fd: Int32, _ data: Data, done: ((Bool) -> Void)?) {
        guard let connection = connections[fd], !connection.closed else { done?(false); return }
        connection.source?.cancel()
        connection.source = nil
        armDeadline(connection)
        var offset = 0
        func pump() -> Bool? {    // true done, false failed, nil would block
            while offset < data.count {
                let n = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, data.count - offset) }
                if n > 0 { offset += n; continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return nil }
                return false
            }
            return true
        }
        if let finished = pump() {
            closeLocked(connection)
            done?(finished)
            return
        }
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: io)
        source.setEventHandler { [weak self] in
            guard let finished = pump() else { return }
            self?.closeLocked(connection)
            done?(finished)
        }
        connection.source = source
        // A deadline close before completion counts as a failed write.
        connection.deadline?.setEventHandler { [weak self] in
            self?.closeLocked(connection)
            done?(false)
        }
        source.resume()
    }

    private func closeLocked(_ connection: Connection) {
        guard !connection.closed else { return }
        connection.closed = true
        connection.deadline?.cancel()
        connection.deadline = nil
        connections[connection.fd] = nil
        let fd = connection.fd
        if let source = connection.source {
            source.setCancelHandler { close(fd) }     // the fd outlives its last source
            source.cancel()
            connection.source = nil
        } else {
            close(fd)
        }
    }

    // MARK: Requests (main thread)

    private func reply(_ fd: Int32, _ gen: Int, _ data: Data, reservation: Int? = nil) {
        io.async { [weak self] in
            guard let self else { return }
            guard gen == self.ioGeneration else {
                if let reservation { DispatchQueue.main.async { self.mailbox.release(reservation) } }
                return
            }
            self.sendLocked(fd, data) { written in
                guard let reservation else { return }
                DispatchQueue.main.async {
                    if written { self.mailbox.commit(reservation) } else { self.mailbox.release(reservation) }
                    self.app.agentMailChanged()
                }
            }
        }
    }

    private func clientWentAway(fd: Int32) {
        guard let index = waiters.firstIndex(where: { $0.fd == fd }) else { return }
        waiters[index].timer.cancel()
        waiters.remove(at: index)
    }

    private func handle(_ request: AgentWire.Request, fd: Int32, generation gen: Int) {
        guard isRunning, gen == generation else { return }
        let token = request.token
        switch request.op {
        case .list:
            guard let peers = mailbox.list(token: token) else {
                reply(fd, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            reply(fd, gen, AgentWire.ok(["peers": peers.map { describe($0) }]))
        case .send:
            let (result, newlyQueued) = mailbox.sendDetailed(token: token, to: request.to ?? "",
                                                             body: request.body ?? "", requestId: request.id)
            switch result {
            case .queued(let id):
                reply(fd, gen, AgentWire.ok(["id": id]))
                if newlyQueued, let to = request.to {
                    serveWaiters(paneId: to)
                    app.agentMailChanged()
                }
            case .refused(let reason):
                reply(fd, gen, AgentWire.error(reason.rawValue))
            }
        case .inbox:
            guard let paneId = mailbox.paneId(forToken: token) else {
                reply(fd, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            if mailbox.unreadCount(paneId: paneId) == 0, let wait = request.wait, wait > 0 {
                guard waiters.count < Self.maxWaiters else {
                    reply(fd, gen, AgentWire.error("too many waiters")); return
                }
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + wait)
                timer.setEventHandler { [weak self] in self?.timeOut(fd: fd) }
                waiters.append(Waiter(fd: fd, generation: gen, token: token, paneId: paneId,
                                      peek: request.peek, timer: timer))
                timer.resume()
                return
            }
            deliver(fd: fd, generation: gen, token: token, peek: request.peek)
        case .status:
            reply(fd, gen, AgentWire.ok(["status": mailbox.status(token: token, id: request.id ?? "").rawValue]))
        case .cancel:
            if mailbox.cancel(token: token, id: request.id ?? "") {
                reply(fd, gen, AgentWire.ok())
                app.agentMailChanged()
            } else {
                reply(fd, gen, AgentWire.error("not cancellable"))
            }
        }
    }

    /// Current tab label, agent kind and state for a peer (not the spawn-time label).
    private func describe(_ peer: AgentMailbox.Peer) -> [String: Any] {
        var info: [String: Any] = ["handle": peer.handle, "label": peer.label]
        for controller in app.controllers {
            guard let pane = controller.allPanes().first(where: { $0.paneId == peer.handle }) else { continue }
            info["label"] = controller.titleWithoutMail
            if let kind = pane.agentKind {
                info["kind"] = kind.rawValue
                info["state"] = AgentList.stateLabel(app.agentStatus.badge(forPane: pane.paneId))
            }
        }
        return info
    }

    private func deliver(fd: Int32, generation gen: Int, token: String, peek: Bool) {
        if peek {
            // A peek takes nothing, so it needs no reservation.
            guard let messages = mailbox.inbox(token: token, peek: true) else {
                reply(fd, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            reply(fd, gen, AgentWire.ok(["messages": messages.map {
                ["id": $0.id, "from": $0.senderHandle, "label": $0.senderLabel, "body": $0.body]
            }]))
            return
        }
        guard let reservation = mailbox.reserveInbox(token: token, peek: false) else {
            reply(fd, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
        }
        reply(fd, gen, AgentWire.ok(["messages": reservation.messages.map {
            ["id": $0.id, "from": $0.senderHandle, "label": $0.senderLabel, "body": $0.body]
        }]), reservation: reservation.id)
    }

    /// New mail for a pane: waiters are served oldest first. A peeking waiter
    /// sees it without taking it, so the next waiter is served too; the first
    /// consuming waiter takes it (main thread: never two takers).
    private func serveWaiters(paneId: String) {
        while let index = waiters.firstIndex(where: { $0.paneId == paneId }),
              mailbox.unreadCount(paneId: paneId) > 0 {
            let waiter = waiters.remove(at: index)
            waiter.timer.cancel()
            deliver(fd: waiter.fd, generation: waiter.generation, token: waiter.token, peek: waiter.peek)
            if !waiter.peek { break }
        }
    }

    private func timeOut(fd: Int32) {
        guard let index = waiters.firstIndex(where: { $0.fd == fd }) else { return }
        let waiter = waiters.remove(at: index)
        reply(waiter.fd, waiter.generation, AgentWire.ok(["messages": [[String: Any]]()]))
    }
}
