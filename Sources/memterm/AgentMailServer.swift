import AppKit
import MemtermCore

/// FR-66: the running app's side of `memterm agent …`. A Unix socket (mode
/// 0600, in the state dir) that exists only while `[agents] messaging` is on.
/// Never writes into any terminal.
///
/// Ownership: descriptors belong to the io queue. Each connection has a
/// never-reused id (AgentConnectionTable); every request, waiter, timer and
/// reply carries that id, so a late reply can only reach its own connection.
/// Connections are nonblocking with absolute deadlines (5 s to send a request,
/// 5 s to take a reply). A descriptor is closed only after the last dispatch
/// source on it has finished cancelling. Requests are size-capped before
/// parsing and handled on the main thread, where the mailbox lives. A
/// consuming inbox reply carries a reservation that is committed once the
/// reply was fully written, released (and the pane's waiters re-served)
/// otherwise. Pausing bumps the server generation, closes the listener in its
/// source's cancel handler and closes every connection.
final class AgentMailServer {
    private unowned let app: MemtermAppDelegate
    let mailbox = AgentMailbox()
    private let io = DispatchQueue(label: "memterm.agent-mail.io")
    static let maxConnections = 32
    static let maxWaiters = 16
    static let ioDeadline: TimeInterval = 5

    // MARK: io queue state

    private final class Connection {
        let id: UInt64
        let fd: Int32
        let generation: Int
        var buffer = Data()
        var source: DispatchSourceProtocol?
        var deadline: DispatchSourceTimer?
        var closed = false
        var retiring = 0
        init(id: UInt64, fd: Int32, generation: Int) { self.id = id; self.fd = fd; self.generation = generation }
    }
    private var table = AgentConnectionTable()
    private var connections: [UInt64: Connection] = [:]
    private var listenSource: DispatchSourceRead?
    private var ioGeneration = 0

    // MARK: main state

    private struct Waiter {
        let conn: UInt64
        let generation: Int
        let token: String
        let paneId: String
        let peek: Bool
        let timer: DispatchSourceTimer
    }
    private var waiters: [Waiter] = []
    private var inFlight: [Int: UInt64] = [:]        // consuming reservation -> connection
    private var generation = 0
    private var socketInode: ino_t?
    private var expiryTimer: Timer?
    private var lastExpiredCount = 0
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
        // Never remove something that isn't a stale socket.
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
        guard bound == 0 else { close(fd); return }      // nothing created: nothing to unlink
        guard chmod(path, 0o600) == 0, listen(fd, 16) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            unlink(path)
            return
        }
        var boundStat = stat()
        socketInode = lstat(path, &boundStat) == 0 ? boundStat.st_ino : nil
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
        lastExpiredCount = mailbox.expiredCount
        expiryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.checkExpiry()
        }
    }

    private func stop() {
        isRunning = false
        generation += 1
        expiryTimer?.invalidate()
        expiryTimer = nil
        for waiter in waiters { waiter.timer.cancel() }
        let goneWaiters = waiters.map(\.conn)
        waiters.removeAll()
        inFlight.removeAll()
        var st = stat()
        let path = socketURL.path
        if let inode = socketInode, lstat(path, &st) == 0, st.st_ino == inode { unlink(path) }
        socketInode = nil
        io.async { [self] in
            ioGeneration = -1
            listenSource?.cancel()          // its cancel handler closes the listener
            listenSource = nil
            for conn in goneWaiters { sendLocked(conn, AgentWire.error("cancelled: messaging paused"), done: nil) }
            for connection in Array(connections.values) where !goneWaiters.contains(connection.id) {
                closeLocked(connection)
            }
        }
        mailbox.pause()
        app.agentMailChanged()
    }

    /// Repaints badges when any mail expired since the last look, whoever
    /// expired it.
    private func checkExpiry() {
        mailbox.expireNow()
        guard mailbox.expiredCount != lastExpiredCount else { return }
        lastExpiredCount = mailbox.expiredCount
        app.agentMailChanged()
    }

    // MARK: Enrollment (called when a pane's shell is spawned)

    /// Environment entries for a freshly spawned shell, enrolling the pane in
    /// a new generation (the previous one is revoked through the server, so
    /// its waits and deliveries end too). Nil while messaging is off or no
    /// secure token can be made.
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
    /// about to re-enroll: its waits end and deliveries in flight to it are
    /// aborted (the mailbox cancels their mail).
    func revoke(paneId: String) {
        let paneWaiters = waiters.filter { $0.paneId == paneId }
        guard mailbox.isEnrolled(paneId: paneId) || !paneWaiters.isEmpty else { return }
        for reservation in mailbox.revoke(paneId: paneId) {
            if let conn = inFlight.removeValue(forKey: reservation) {
                io.async { [self] in if let c = connections[conn] { closeLocked(c) } }
            }
        }
        for waiter in paneWaiters {
            waiter.timer.cancel()
            reply(waiter.conn, waiter.generation, AgentWire.error("cancelled: pane no longer enrolled"))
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
            let connection = Connection(id: table.open(fd: fd), fd: fd, generation: gen)
            connections[connection.id] = connection
            armDeadline(connection, onExpire: nil)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
            source.setEventHandler { [weak self] in self?.readAvailable(connection) }
            connection.source = source
            source.resume()
        }
    }

    private func armDeadline(_ connection: Connection, onExpire: (() -> Void)?) {
        connection.deadline?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: io)
        timer.schedule(deadline: .now() + Self.ioDeadline)
        timer.setEventHandler { [weak self] in
            self?.closeLocked(connection)
            onExpire?()
        }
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
                    sendLocked(connection.id, AgentWire.error("request too large"), done: nil)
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
        let conn = connection.id, gen = connection.generation
        (connection.source as? DispatchSourceRead)?.setEventHandler { [weak self] in
            self?.watchForHangUp(connection)
        }
        switch AgentWire.decodeRequest(Data(line)) {
        case .failure(let error):
            sendLocked(conn, AgentWire.error(error == .tooLarge ? "request too large" : "malformed request"), done: nil)
        case .success(let request):
            DispatchQueue.main.async { [weak self] in self?.handle(request, conn: conn, generation: gen) }
        }
    }

    private func watchForHangUp(_ connection: Connection) {
        var byte: UInt8 = 0
        let n = read(connection.fd, &byte, 1)
        if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            let conn = connection.id
            closeLocked(connection)
            DispatchQueue.main.async { [weak self] in self?.clientWentAway(conn: conn) }
        }
    }

    /// Writes the whole reply to exactly that connection (nonblocking, with a
    /// deadline), then closes it; `done` learns whether every byte was written.
    private func sendLocked(_ conn: UInt64, _ data: Data, done: ((Bool) -> Void)?) {
        guard let connection = connections[conn], !connection.closed, table.fd(for: conn) == connection.fd else {
            done?(false)
            return
        }
        retireSource(connection)
        var offset = 0
        let fd = connection.fd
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
        var reported = false
        func report(_ ok: Bool) { guard !reported else { return }; reported = true; done?(ok) }
        armDeadline(connection) { report(false) }       // a deadline close is a failed write
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: io)
        source.setEventHandler { [weak self] in
            guard let finished = pump() else { return }
            self?.closeLocked(connection)
            report(finished)
        }
        connection.source = source
        source.resume()
    }

    /// Cancels the connection's current source; the fd stays open until every
    /// cancelled source has finished cancelling (see closeLocked).
    private func retireSource(_ connection: Connection) {
        guard let source = connection.source else { return }
        connection.source = nil
        connection.retiring += 1
        let fd = connection.fd
        source.setCancelHandler {   // strong: the fd must close even after the table drops it
            connection.retiring -= 1
            if connection.closed, connection.retiring == 0 { close(fd) }
        }
        source.cancel()
    }

    private func closeLocked(_ connection: Connection) {
        guard !connection.closed else { return }
        connection.closed = true
        connection.deadline?.cancel()
        connection.deadline = nil
        connections[connection.id] = nil
        table.close(connection.id)
        retireSource(connection)
        if connection.retiring == 0 { close(connection.fd) }
    }

    // MARK: Requests (main thread)

    private func reply(_ conn: UInt64, _ gen: Int, _ data: Data, reservation: Int? = nil) {
        io.async { [weak self] in
            guard let self else { return }
            guard gen == self.ioGeneration else {
                if let reservation { DispatchQueue.main.async { self.settle(reservation, written: false) } }
                return
            }
            self.sendLocked(conn, data) { written in
                guard let reservation else { return }
                DispatchQueue.main.async { self.settle(reservation, written: written) }
            }
        }
    }

    /// A consuming delivery finished: commit (then serve mail that arrived
    /// meanwhile) or put the mail back and serve the pane's next waiter.
    private func settle(_ reservation: Int, written: Bool) {
        guard inFlight.removeValue(forKey: reservation) != nil else { return }  // aborted by revoke/pause
        let pane = written ? mailbox.commit(reservation) : mailbox.release(reservation)
        if let pane { serveWaiters(paneId: pane) }
        app.agentMailChanged()
    }

    private func clientWentAway(conn: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.conn == conn }) else { return }
        waiters[index].timer.cancel()
        waiters.remove(at: index)
    }

    private func handle(_ request: AgentWire.Request, conn: UInt64, generation gen: Int) {
        guard isRunning, gen == generation else { return }
        let token = request.token
        switch request.op {
        case .list:
            guard let peers = mailbox.list(token: token) else {
                reply(conn, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            reply(conn, gen, AgentWire.ok(["peers": peers.map { describe($0) }]))
        case .send:
            let (result, newlyQueued) = mailbox.sendDetailed(token: token, to: request.to ?? "",
                                                             body: request.body ?? "", requestId: request.id)
            switch result {
            case .queued(let id):
                reply(conn, gen, AgentWire.ok(["id": id]))
                if newlyQueued, let to = request.to {
                    serveWaiters(paneId: to)
                    app.agentMailChanged()
                }
            case .refused(let reason):
                reply(conn, gen, AgentWire.error(reason.rawValue))
            }
        case .inbox:
            guard let paneId = mailbox.paneId(forToken: token) else {
                reply(conn, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            // Wait while nothing is takeable right now (mail in flight to
            // another read of this pane is not takeable).
            if mailbox.deliverableCount(paneId: paneId) == 0, let wait = request.wait, wait > 0 {
                guard waiters.count < Self.maxWaiters else {
                    reply(conn, gen, AgentWire.error("too many waiters")); return
                }
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + wait)
                timer.setEventHandler { [weak self] in self?.timeOut(conn: conn) }
                waiters.append(Waiter(conn: conn, generation: gen, token: token, paneId: paneId,
                                      peek: request.peek, timer: timer))
                timer.resume()
                return
            }
            deliver(conn: conn, generation: gen, token: token, peek: request.peek)
        case .status:
            reply(conn, gen, AgentWire.ok(["status": mailbox.status(token: token, id: request.id ?? "").rawValue]))
        case .cancel:
            if mailbox.cancel(token: token, id: request.id ?? "") {
                reply(conn, gen, AgentWire.ok())
                app.agentMailChanged()
            } else {
                reply(conn, gen, AgentWire.error("not cancellable"))
            }
        }
    }

    /// Current tab label (sanitized), agent kind and state for a peer.
    private func describe(_ peer: AgentMailbox.Peer) -> [String: Any] {
        var info: [String: Any] = ["handle": peer.handle, "label": peer.label]
        for controller in app.controllers {
            guard let pane = controller.allPanes().first(where: { $0.paneId == peer.handle }) else { continue }
            info["label"] = AgentMailbox.sanitizedLabel(controller.titleWithoutMail)
            if let kind = pane.agentKind {
                info["kind"] = kind.rawValue
                info["state"] = app.config.agentsStatus
                    ? AgentList.stateLabel(app.agentStatus.badge(forPane: pane.paneId)) : "untracked"
            }
        }
        return info
    }

    private func deliver(conn: UInt64, generation gen: Int, token: String, peek: Bool) {
        func encode(_ messages: [AgentMailbox.Message]) -> Data {
            AgentWire.ok(["messages": messages.map {
                ["id": $0.id, "from": $0.senderHandle, "label": $0.senderLabel, "body": $0.body]
            }])
        }
        if peek {
            // A peek takes nothing, so it needs no reservation.
            guard let messages = mailbox.inbox(token: token, peek: true) else {
                reply(conn, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
            }
            reply(conn, gen, encode(messages))
            return
        }
        guard let reservation = mailbox.reserveInbox(token: token, peek: false) else {
            reply(conn, gen, AgentWire.error(AgentMailbox.Refusal.notEnrolled.rawValue)); return
        }
        if reservation.messages.isEmpty {
            reply(conn, gen, encode([]))
            return
        }
        inFlight[reservation.id] = conn
        reply(conn, gen, encode(reservation.messages), reservation: reservation.id)
    }

    /// Mail is takeable for a pane: waiters are served oldest first. A peeking
    /// waiter sees it without taking it, so the next waiter is served too; the
    /// first consuming waiter takes it. Nothing is served while a consuming
    /// delivery to the pane is in flight (it re-serves when it settles).
    private func serveWaiters(paneId: String) {
        while let index = waiters.firstIndex(where: { $0.paneId == paneId }),
              mailbox.deliverableCount(paneId: paneId) > 0 {
            let waiter = waiters.remove(at: index)
            waiter.timer.cancel()
            deliver(conn: waiter.conn, generation: waiter.generation, token: waiter.token, peek: waiter.peek)
            if !waiter.peek { break }
        }
    }

    private func timeOut(conn: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.conn == conn }) else { return }
        let waiter = waiters.remove(at: index)
        reply(waiter.conn, waiter.generation, AgentWire.ok(["messages": [[String: Any]]()]))
    }
}
