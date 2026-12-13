import Foundation

/// Hosts session keeper (founder decision 2026-12-07, after herdr's
/// background server): a small Python 3 server on the host holds each Hosts
/// tab's shell, so the shell and what runs in it (an agent) keep running when
/// the link drops, the Mac sleeps, or memterm quits. memterm reattaches a
/// pane by its id. It is sent over memterm's own SSH connection as
/// `python3 -c <source> <op> …`: nothing is installed; its socket, lock and
/// log live in `~/.memterm/holder/` (mode 0700). A host without python3 gets
/// a plain login shell, as before. The remembered agent and its typed resume
/// remain the fallback for a host reboot. Never runs anything memterm sends
/// but the person's own login shell.
public enum HostHolder {
    public static let version = 2

    /// A pane id the keeper accepts (it checks again).
    public static func isSessionId(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Run through `sh` whatever the login shell is: python3 runs the keeper
    /// (its source is `$0`), else `fallback` runs.
    static func command(_ args: [String], fallback: String) -> String {
        let script = "command -v python3 >/dev/null 2>&1 || \(fallback); exec python3 -c \"$0\" \"$@\""
        return (["sh", "-c", quote(script), quote(source)] + args.map(quote)).joined(separator: " ")
    }

    /// The remote command of a Hosts pane: attach to (or start) session `id`
    /// in `cwd`. `replay` is how much earlier output a reattach shows.
    public static func attachCommand(id: String, cwd: String?, replay: Int) -> String? {
        guard isSessionId(id) else { return nil }
        let folder = (cwd?.isEmpty == false && !(cwd ?? "").contains(where: \.isNewline)) ? cwd! : "~"
        return command(["attach", id, folder, String(max(0, replay))], fallback: #"exec "${SHELL:-/bin/sh}" -l"#)
    }

    public static func listCommand() -> String { command(["list"], fallback: "exit 69") }

    public static func killCommand(id: String) -> String? {
        isSessionId(id) ? command(["kill", id], fallback: "exit 69") : nil
    }

    /// Restore Sessions (founder decision 2026-12-08): start session `id`'s
    /// remembered agent again. The keeper runs only the resume command it
    /// recorded itself (`claude --resume <id>`, `codex resume <id>`,
    /// `hermes --continue`); memterm sends no command text.
    public static func reviveCommand(id: String) -> String? {
        isSessionId(id) ? command(["revive", id], fallback: "exit 69") : nil
    }

    /// The agent a session runs (or ran), as the keeper recorded it.
    public struct Agent: Decodable, Equatable, Sendable {
        public let kind: String
        public let resume: String
        public let cwd: String
        /// The tab's name, when one was recorded with it.
        public let name: String?
    }

    /// A remembered agent whose session is gone (the host restarted).
    public struct Gone: Decodable, Equatable, Sendable {
        public let id: String
        public let kind: String
        public let resume: String
        public let cwd: String
        public let name: String?
    }

    public struct Listing: Equatable, Sendable {
        public let sessions: [Session]
        public let gone: [Gone]
    }

    /// One held session, as `list` reports it.
    public struct Session: Decodable, Equatable, Sendable {
        public let id: String
        public let pid: Int
        public let created: Int
        public let title: String
        public let attached: Int
        public let cwd: String
        public let cmd: [String]
        /// Keeper v2 and later; nil when no agent is remembered.
        public let agent: Agent?
    }

    private struct ListReply: Decodable { let ok: Bool; let v: Int; let sessions: [Session]?; let gone: [Gone]? }

    /// nil unless the reply is one well-formed list of valid sessions.
    public static func parseList(_ data: Data) -> [Session]? {
        guard data.count < 4 << 20,
              let reply = try? JSONDecoder().decode(ListReply.self, from: data), reply.ok,
              let sessions = reply.sessions, sessions.allSatisfy({ isSessionId($0.id) }) else { return nil }
        return sessions
    }

    /// The whole list reply. An older keeper reports no gone agents.
    public static func parseListing(_ data: Data) -> Listing? {
        guard let sessions = parseList(data),
              let reply = try? JSONDecoder().decode(ListReply.self, from: data) else { return nil }
        let gone = (reply.gone ?? []).filter { isSessionId($0.id) }
        return Listing(sessions: sessions, gone: gone)
    }

    /// "started", "typed" or "running" when the keeper revived (or found
    /// running) the agent; nil otherwise, including an older keeper.
    public static func parseRevive(_ data: Data) -> String? {
        guard data.count < 1 << 16,
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["ok"] as? Bool == true, let state = reply["state"] as? String,
              ["started", "typed", "running"].contains(state) else { return nil }
        return state
    }

    public static let source: String = #"""
# memterm session keeper (Hosts). Sent by memterm over its own SSH
# connection as `python3 -c <this> <op> ...`; nothing is installed. A small
# background server holds each Hosts tab's shell on this host, so the shell
# and whatever runs in it (an agent) keep running when the link drops, the
# Mac sleeps, or memterm quits. memterm reattaches by the tab's id.
# Ops: attach <id> <cwd> <replay-bytes> | list | kill <id> | revive <id> | version
# It also remembers which agent each session runs and that agent's exact
# resume command (agents.json beside the socket), so after the host restarts
# memterm's Restore Sessions can start each one again (revive).
import errno, fcntl, json, os, pty, re, select, signal, socket, stat, struct, sys, termios, time

V = 2
HOME = os.path.expanduser("~")
DIR = os.environ.get("MEMTERM_HOLDER_DIR") or os.path.join(HOME, ".memterm", "holder")
SOCK = os.path.join(DIR, "sock")
KEY = re.compile(r"^[A-Za-z0-9-]{1,64}$")
KEEP = 1024 * 1024
MAXFRAME = 1 << 20
IDLE_EXIT = 600
ALT_ON = re.compile(rb"\x1b\[\?(?:1049|1047|47)h")
ALT_OFF = re.compile(rb"\x1b\[\?(?:1049|1047|47)l")
TITLE = re.compile(rb"\x1b\][02];([^\x07\x1b]*)(?:\x07|\x1b\\)")
AGENTS = os.path.join(DIR, "agents.json")
UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
RESUME = re.compile(r"^(?:claude --resume %s|claude --continue|codex resume %s|codex resume --last|hermes --continue)$" % (UUID, UUID))
SCAN_EVERY = 5


def frame(kind, data):
    return kind + struct.pack(">I", len(data)) + data


class Frames:
    def __init__(self):
        self.buf = b""

    def feed(self, data):
        self.buf += data
        out = []
        while len(self.buf) >= 5:
            n = struct.unpack(">I", self.buf[1:5])[0]
            if n > MAXFRAME:
                raise ValueError("frame too large")
            if len(self.buf) < 5 + n:
                break
            out.append((self.buf[0:1], self.buf[5:5 + n]))
            self.buf = self.buf[5 + n:]
        return out


def ensure_dir():
    os.makedirs(DIR, mode=0o700, exist_ok=True)
    st = os.lstat(DIR)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
        raise SystemExit("memterm: unsafe keeper folder " + DIR)
    os.chmod(DIR, 0o700)


def set_size(fd, rows, cols):
    try:
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    except OSError:
        pass


def get_size(fd):
    try:
        rows, cols = struct.unpack("HHHH", fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\0" * 8))[:2]
        if rows and cols:
            return rows, cols
    except OSError:
        pass
    return 24, 80


def nonblock(fd):
    fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) | os.O_NONBLOCK)


def read_link(path):
    try:
        return os.readlink(path)
    except OSError:
        return ""


def read_cmdline(pid):
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as f:
            return [a.decode("utf-8", "replace") for a in f.read().split(b"\0") if a]
    except OSError:
        return []


# ---------------------------------------------------------------- agents

def agent_kind(cmd):
    for arg in cmd[:2]:
        name = os.path.basename(arg).lower()
        for kind in ("claude", "codex", "hermes"):
            if name in (kind, kind + ".js", kind + ".py"):
                return kind
    return None


def claude_session(pid):
    try:
        with open(os.path.join(HOME, ".claude", "sessions", "%d.json" % pid)) as f:
            sid = json.load(f).get("sessionId", "")
    except (OSError, ValueError, AttributeError):
        return None
    return sid if re.fullmatch(UUID, str(sid)) else None


def proc_start(pid):
    try:
        with open("/proc/%d/stat" % pid) as f:
            ticks = int(f.read().rsplit(")", 1)[1].split()[19])
        with open("/proc/stat") as f:
            btime = next(int(line.split()[1]) for line in f if line.startswith("btime"))
        return btime + ticks / os.sysconf("SC_CLK_TCK")
    except (OSError, ValueError, StopIteration, IndexError):
        return 0.0


ROLLOUT_TIME = re.compile(r"^rollout-(\d{4}-\d\d-\d\dT\d\d-\d\d-\d\d)-")


def codex_session(cwd, since=0.0, taken=()):
    # The most recently used Codex conversation in this folder that started
    # after this Codex did and isn't another session's (two Codexes in one
    # folder each keep their own).
    root = os.path.join(HOME, ".codex", "sessions")
    best = None
    now = time.time()
    for back in range(0, 31):
        folder = os.path.join(root, time.strftime("%Y/%m/%d", time.localtime(now - back * 86400)))
        try:
            names = os.listdir(folder)
        except OSError:
            continue
        for name in names:
            if not (name.startswith("rollout-") and name.endswith(".jsonl")):
                continue
            path = os.path.join(folder, name)
            m = ROLLOUT_TIME.match(name)
            try:
                if since and m and time.mktime(time.strptime(m.group(1), "%Y-%m-%dT%H-%M-%S")) < since - 10:
                    continue
            except (ValueError, OverflowError):
                pass
            try:
                mtime = os.stat(path).st_mtime
                if best is not None and mtime <= best[0]:
                    continue
                with open(path, "rb") as f:
                    meta = json.loads(f.readline(1 << 20).decode("utf-8", "replace")).get("payload") or {}
            except (OSError, ValueError, AttributeError):
                continue
            sid = str(meta.get("id") or meta.get("session_id") or "")
            if meta.get("cwd") == cwd and re.fullmatch(UUID, sid) and sid not in taken:
                best = (mtime, sid)
    return best[1] if best else None


def resume_for(kind, pid, cwd, taken=()):
    if kind == "claude":
        sid = claude_session(pid)
        return "claude --resume " + sid if sid else "claude --continue"
    if kind == "codex":
        sid = codex_session(cwd, proc_start(pid), taken)
        return "codex resume " + sid if sid else "codex resume --last"
    return "hermes --continue"


def load_agents():
    try:
        with open(AGENTS) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}
    return {k: v for k, v in data.items()
            if KEY.match(str(k)) and isinstance(v, dict) and RESUME.match(str(v.get("resume", "")))
            and len(str(v.get("name", ""))) <= 200}


def save_agents(agents):
    tmp = AGENTS + ".tmp"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(agents, f, sort_keys=True)
        os.replace(tmp, AGENTS)
    except OSError:
        pass


# ---------------------------------------------------------------- server

class Session:
    def __init__(self, key, cwd, rows, cols, term):
        self.key = key
        self.buf = bytearray()
        self.alt = None  # offset in buf of the last alternate-screen entry
        self.title = ""
        self.clients = set()
        self.created = int(time.time())
        self.inbuf = b""
        self.eof = False
        self.pending = b""  # typed once the new shell is ready (revive)
        self.pending_since = 0.0
        self.last_out = 0.0
        shell = os.environ.get("SHELL") or "/bin/sh"
        pid, fd = pty.fork()
        if pid == 0:
            try:
                os.chdir(cwd)
            except OSError:
                try:
                    os.chdir(HOME)
                except OSError:
                    pass
            os.environ["TERM"] = term
            os.environ["MEMTERM_HOLDER_SESSION"] = key
            try:
                os.execv(shell, ["-" + os.path.basename(shell)])
            except OSError:
                os.execv("/bin/sh", ["-sh"])
        self.pid = pid
        self.fd = fd
        set_size(fd, rows, cols)
        self.size = (rows, cols)
        nonblock(fd)

    def output(self, data):
        self.last_out = time.time()
        base = len(self.buf)
        self.buf += data
        on = [m.start() for m in ALT_ON.finditer(data)]
        off = [m.start() for m in ALT_OFF.finditer(data)]
        last_on = on[-1] if on else -1
        last_off = off[-1] if off else -1
        if last_on > last_off:
            self.alt = base + last_on
        elif last_off > last_on:
            self.alt = None
        titles = TITLE.findall(data)
        if titles:
            self.title = titles[-1].decode("utf-8", "replace")[:200]
        if len(self.buf) > KEEP:
            drop = len(self.buf) - KEEP // 2
            del self.buf[:drop]
            if self.alt is not None:
                self.alt = max(0, self.alt - drop)

    def replay(self, limit):
        if limit <= 0 or not self.buf:
            return b""
        if self.alt is not None:
            start = max(self.alt, len(self.buf) - max(limit, 256 * 1024))
            data = bytes(self.buf[start:])
            return data if start == self.alt else b"\x1b[?1049h" + data
        start = max(0, len(self.buf) - limit)
        if start > 0:
            nl = self.buf.find(b"\n", start)
            start = nl + 1 if nl >= 0 else start
        return bytes(self.buf[start:])

    def resize(self, rows, cols, timers):
        if (rows, cols) == self.size and cols > 2:
            # Same size: a one-column wiggle makes full-screen programs redraw.
            set_size(self.fd, rows, cols - 1)
            timers.append((time.time() + 0.08, lambda: self.fd >= 0 and set_size(self.fd, rows, cols)))
        else:
            set_size(self.fd, rows, cols)
        self.size = (rows, cols)

    def info(self):
        fg = self.pid
        try:
            fg = os.tcgetpgrp(self.fd)
        except OSError:
            pass
        return {"id": self.key, "pid": self.pid, "created": self.created, "title": self.title,
                "attached": len(self.clients),
                "cwd": read_link("/proc/%d/cwd" % fg) or read_link("/proc/%d/cwd" % self.pid),
                "cmd": read_cmdline(fg), "shell": read_cmdline(self.pid)}


class Client:
    def __init__(self, sock):
        self.sock = sock
        self.frames = Frames()
        self.out = b""
        self.session = None
        self.closing = False

    def send(self, kind, data):
        self.out += frame(kind, data)


def serve(lst):
    sessions = {}
    clients = {}
    timers = []
    idle = time.time()
    agents = load_agents()
    seen = set()   # sessions whose agent was seen running by this server
    found = {}     # key -> (agent pid, when, record): lookups are cached
    scanned = [0.0]

    def forget(key):
        seen.discard(key)
        found.pop(key, None)
        if agents.pop(key, None) is not None:
            save_agents(agents)

    def scan():
        changed = False
        fronts = []
        for s in list(sessions.values()):
            if s.fd < 0 or s.eof:
                continue
            try:
                fg = os.tcgetpgrp(s.fd)
            except OSError:
                continue
            fronts.append((s, fg, agent_kind(read_cmdline(fg)) if fg != s.pid else None))
        # Newest agents first, so each Codex claims the newest conversation
        # that began after it did.
        fronts.sort(key=lambda x: -proc_start(x[1]) if x[2] else 0)
        taken = set()
        for s, fg, kind in fronts:
            if kind:
                hit = found.get(s.key)
                if hit is None or hit[0] != fg or time.time() - hit[1] > 60 or hit[2]["resume"].split()[-1] in taken:
                    cwd = read_link("/proc/%d/cwd" % fg) or HOME
                    hit = (fg, time.time(), {"kind": kind, "resume": resume_for(kind, fg, cwd, taken), "cwd": cwd})
                    found[s.key] = hit
                if kind == "codex":
                    taken.add(hit[2]["resume"].split()[-1])
                seen.add(s.key)
                old = agents.get(s.key) or {}
                rec = hit[2]
                if any(old.get(k) != rec[k] for k in rec):
                    # A name memterm gave it is kept.
                    agents[s.key] = dict(old, **rec, at=int(time.time()))
                    changed = True
            elif fg == s.pid and s.key in seen and s.key in agents:
                # The person quit the agent; the shell is back in front.
                seen.discard(s.key)
                del agents[s.key]
                changed = True
        if changed:
            save_agents(agents)


    def drop(c):
        clients.pop(c.sock, None)
        if c.session is not None:
            c.session.clients.discard(c)
        try:
            c.sock.close()
        except OSError:
            pass

    def end(s, code):
        sessions.pop(s.key, None)
        forget(s.key)  # its shell exited: nothing to bring back
        for c in list(s.clients):
            c.send(b"X", str(code).encode())
            c.closing = True
            c.session = None
        s.clients.clear()
        if s.fd >= 0:
            try:
                os.close(s.fd)
            except OSError:
                pass
            s.fd = -1

    def hang_up(s):
        # As closing a terminal window does: the terminal goes away (the
        # kernel hangs up its programs), then the group is told directly, and
        # anything still there after three seconds is stopped for good.
        if s.fd >= 0:
            try:
                os.close(s.fd)
            except OSError:
                pass
            s.fd = -1
        s.eof = True
        s.inbuf = b""
        for sig in (signal.SIGHUP, signal.SIGCONT):
            try:
                os.killpg(s.pid, sig)
            except OSError:
                pass

        def stop():
            if sessions.get(s.key) is s:
                try:
                    os.killpg(s.pid, signal.SIGKILL)
                except OSError:
                    pass
        timers.append((time.time() + 3, stop))

    def hello(c, msg):
        op = msg.get("op")
        if op == "list":
            scan()
            listed = []
            for s in sessions.values():
                info = s.info()
                info["agent"] = agents.get(s.key)
                listed.append(info)
            gone = [dict(rec, id=k) for k, rec in sorted(agents.items()) if k not in sessions]
            c.send(b"H", json.dumps({"ok": True, "v": V, "sessions": listed, "gone": gone}).encode())
            c.closing = True
        elif op == "kill":
            s = sessions.get(msg.get("id"))
            if s is not None:
                hang_up(s)
            forget(str(msg.get("id", "")))
            c.send(b"H", json.dumps({"ok": True, "v": V, "found": s is not None}).encode())
            c.closing = True
        elif op == "attach":
            key = str(msg.get("id", ""))
            if not KEY.match(key):
                c.send(b"H", json.dumps({"ok": False, "error": "bad id"}).encode())
                c.closing = True
                return
            rows = max(1, min(int(msg.get("rows", 24)), 1000))
            cols = max(1, min(int(msg.get("cols", 80)), 1000))
            s = sessions.get(key)
            new = s is None
            if new:
                term = str(msg.get("term") or "xterm-256color")
                if not re.match(r"^[A-Za-z0-9._+-]{1,64}$", term):
                    term = "xterm-256color"
                s = Session(key, str(msg.get("cwd") or HOME), rows, cols, term)
                sessions[key] = s
            c.session = s
            s.clients.add(c)
            c.send(b"H", json.dumps({"ok": True, "v": V, "new": new}).encode())
            if not new:
                data = s.replay(int(msg.get("replay", 65536)))
                if data:
                    c.send(b"D", data)
                s.resize(rows, cols, timers)
        elif op == "revive":
            # Start the remembered agent again: in a new session if its shell
            # is gone (the host restarted), or in its shell if that is back at
            # its prompt. Only the keeper's own recorded resume command runs.
            key = str(msg.get("id", ""))
            rec = agents.get(key)
            if not KEY.match(key) or rec is None:
                c.send(b"H", json.dumps({"ok": False, "error": "nothing remembered"}).encode())
                c.closing = True
                return
            s = sessions.get(key)
            state = "running"
            if s is None:
                s = Session(key, str(rec.get("cwd") or HOME), 24, 80, "xterm-256color")
                sessions[key] = s
                state = "started"
            elif not s.eof and s.fd >= 0:
                try:
                    if os.tcgetpgrp(s.fd) == s.pid:
                        state = "typed"
                except OSError:
                    pass
            if state != "running":
                seen.discard(key)
                found.pop(key, None)
                s.pending = (str(rec["resume"]) + "\r").encode()
                s.pending_since = time.time()
            c.send(b"H", json.dumps({"ok": True, "v": V, "state": state}).encode())
            c.closing = True
        else:
            c.send(b"H", json.dumps({"ok": False, "error": "unknown op"}).encode())
            c.closing = True

    while True:
        now = time.time()
        for t in [t for t in timers if t[0] <= now]:
            timers.remove(t)
            t[1]()
        # Reap children; a session whose shell is gone ends.
        while True:
            try:
                pid, status = os.waitpid(-1, os.WNOHANG)
            except ChildProcessError:
                break
            if pid == 0:
                break
            for s in list(sessions.values()):
                if s.pid == pid:
                    code = os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status)
                    end(s, code)
        # A revived session's command goes in once its shell has drawn its
        # prompt and gone quiet (or after five seconds regardless).
        for s in sessions.values():
            if s.pending and s.fd >= 0 and not s.eof and (
                    (s.last_out and now - s.last_out > 0.4) or now - s.pending_since > 5):
                s.inbuf += s.pending
                s.pending = b""
        if now - scanned[0] > SCAN_EVERY:
            scanned[0] = now
            scan()
        if sessions or clients:
            idle = now
        elif now - idle > IDLE_EXIT:
            try:
                os.unlink(SOCK)
            except OSError:
                pass
            return
        reads = [lst] + [s.fd for s in sessions.values() if not s.eof] + [c.sock for c in clients.values() if not c.closing]
        writes = [c.sock for c in clients.values() if c.out] + [s.fd for s in sessions.values() if s.inbuf and s.fd >= 0]
        timeout = 0.05 if any(s.eof or s.pending for s in sessions.values()) else 1.0
        if timers:
            timeout = max(0.0, min(timeout, min(t[0] for t in timers) - now))
        try:
            r, w, _ = select.select(reads, writes, [], timeout)
        except InterruptedError:
            continue
        for c in [clients[x] for x in w if x in clients]:
            try:
                n = c.sock.send(c.out)
                c.out = c.out[n:]
            except BlockingIOError:
                pass
            except OSError:
                drop(c)
        for s in [s for s in list(sessions.values()) if s.fd >= 0 and s.fd in w]:
            try:
                n = os.write(s.fd, s.inbuf)
                s.inbuf = s.inbuf[n:]
            except BlockingIOError:
                pass
            except OSError:
                s.inbuf = b""
        for c in list(clients.values()):
            if c.closing and not c.out:
                drop(c)
            elif len(c.out) > 8 * 1024 * 1024:
                drop(c)  # a stalled viewer never holds the session up
        for x in r:
            if x is lst:
                try:
                    sock, _ = lst.accept()
                    sock.setblocking(False)
                    clients[sock] = Client(sock)
                except OSError:
                    pass
                continue
            s = next((s for s in sessions.values() if s.fd >= 0 and s.fd == x), None)
            if s is not None:
                try:
                    data = os.read(s.fd, 65536)
                except BlockingIOError:
                    continue
                except OSError:
                    data = b""
                if not data:
                    # The terminal closed: the session ends when its shell is
                    # reaped (above), so the shell's own exit status is kept.
                    s.eof = True
                    continue
                s.output(data)
                for c in s.clients:
                    c.send(b"D", data)
                continue
            c = clients.get(x)
            if c is None:
                continue
            try:
                data = c.sock.recv(65536)
            except BlockingIOError:
                continue
            except OSError:
                data = b""
            if not data:
                drop(c)
                continue
            try:
                for kind, payload in c.frames.feed(data):
                    if kind == b"H" and c.session is None:
                        hello(c, json.loads(payload.decode("utf-8")))
                    elif kind == b"D" and c.session is not None and not c.session.eof:
                        c.session.inbuf += payload
                    elif kind == b"R" and c.session is not None and len(payload) == 4:
                        rows, cols = struct.unpack(">HH", payload)
                        if rows and cols and c.session.fd >= 0:
                            c.session.resize(rows, cols, timers)
            except (ValueError, KeyError, TypeError):
                drop(c)


def connect():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.connect(SOCK)
    except OSError:
        s.close()
        raise
    return s


def spawn_server():
    pid = os.fork()
    if pid:
        os.waitpid(pid, 0)
        return
    try:
        os.setsid()
        if os.fork():
            os._exit(0)
        lock = os.open(os.path.join(DIR, "lock"), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            connect().close()
            os._exit(0)  # one is already serving
        except OSError:
            pass
        try:
            os.unlink(SOCK)
        except OSError:
            pass
        lst = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        lst.bind(SOCK)
        os.chmod(SOCK, 0o600)
        lst.listen(16)
        lst.setblocking(False)
        null = os.open("/dev/null", os.O_RDWR)
        log = os.open(os.path.join(DIR, "log"), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        os.dup2(null, 0)
        os.dup2(null, 1)
        os.dup2(log, 2)
        os.chdir(HOME)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        signal.signal(signal.SIGPIPE, signal.SIG_IGN)
        serve(lst)
    except BaseException as e:
        try:
            os.write(2, ("memterm keeper stopped: %r\n" % (e,)).encode())
        except OSError:
            pass
    os._exit(0)


def server(spawn):
    ensure_dir()
    try:
        return connect()
    except OSError:
        if not spawn:
            return None
    spawn_server()
    for _ in range(100):
        try:
            return connect()
        except OSError:
            time.sleep(0.03)
    raise SystemExit("memterm: the session keeper did not start (see %s/log)" % DIR)


def request(msg, spawn=False):
    s = server(spawn)
    if s is None:
        # No keeper running (say the host restarted): nothing is held, but
        # what it remembered is still on disk.
        gone = [dict(rec, id=k) for k, rec in sorted(load_agents().items())]
        if msg.get("op") == "kill":
            agents = load_agents()
            if agents.pop(str(msg.get("id", "")), None) is not None:
                save_agents(agents)
        return {"ok": True, "v": V, "sessions": [], "gone": gone, "found": False}
    s.sendall(frame(b"H", json.dumps(msg).encode()))
    frames = Frames()
    while True:
        data = s.recv(65536)
        if not data:
            raise SystemExit("memterm: the session keeper closed the connection")
        for kind, payload in frames.feed(data):
            if kind == b"H":
                return json.loads(payload.decode("utf-8"))


# ---------------------------------------------------------------- attach

def write_all(fd, data):
    while data:
        try:
            n = os.write(fd, data)
            data = data[n:]
        except BlockingIOError:
            select.select([], [fd], [])


def attach(key, cwd, replay):
    if not KEY.match(key):
        raise SystemExit("memterm: bad session id")
    s = server(True)
    rows, cols = get_size(0)
    s.sendall(frame(b"H", json.dumps({"op": "attach", "id": key, "cwd": cwd, "rows": rows, "cols": cols,
                                      "replay": replay, "term": os.environ.get("TERM", "")}).encode()))
    wake_r, wake_w = os.pipe()
    nonblock(wake_w)
    signal.set_wakeup_fd(wake_w)
    signal.signal(signal.SIGWINCH, lambda *a: None)
    saved = None
    if os.isatty(0):
        import tty
        saved = termios.tcgetattr(0)
        tty.setraw(0)
    frames = Frames()
    code = 255
    try:
        stdin_open = True
        while True:
            reads = [s, wake_r] + ([0] if stdin_open else [])
            try:
                r, _, _ = select.select(reads, [], [])
            except InterruptedError:
                continue
            if wake_r in r:
                os.read(wake_r, 512)
                if os.isatty(0):
                    rows, cols = get_size(0)
                    s.sendall(frame(b"R", struct.pack(">HH", rows, cols)))
            if 0 in r:
                data = os.read(0, 65536)
                if not data:
                    stdin_open = False
                    code = 0
                    break
                s.sendall(frame(b"D", data))
            if s in r:
                data = s.recv(65536)
                if not data:
                    write_all(1, b"\r\n[memterm] The session keeper on this host stopped.\r\n")
                    code = 255
                    break
                done = False
                for kind, payload in frames.feed(data):
                    if kind == b"D":
                        write_all(1, payload)
                    elif kind == b"H":
                        msg = json.loads(payload.decode("utf-8"))
                        if not msg.get("ok"):
                            write_all(2, ("memterm: %s\r\n" % msg.get("error")).encode())
                            code, done = 1, True
                    elif kind == b"X":
                        try:
                            code = int(payload.decode())
                        except ValueError:
                            code = 1
                        code = 1 if code == 255 else code  # 255 means "the link dropped" to memterm
                        done = True
                if done:
                    break
    finally:
        if saved is not None:
            termios.tcsetattr(0, termios.TCSANOW, saved)
    return code


def main(argv):
    op = argv[0] if argv else ""
    if op == "attach" and len(argv) >= 3:
        replay = int(argv[3]) if len(argv) > 3 and argv[3].isdigit() else 65536
        sys.exit(attach(argv[1], argv[2], replay))
    if op == "list":
        print(json.dumps(request({"op": "list"})))
        return
    if op == "kill" and len(argv) == 2 and KEY.match(argv[1]):
        print(json.dumps(request({"op": "kill", "id": argv[1]})))
        return
    if op == "revive" and len(argv) == 2 and KEY.match(argv[1]):
        print(json.dumps(request({"op": "revive", "id": argv[1]}, spawn=True)))
        return
    if op == "version":
        print(V)
        return
    raise SystemExit("usage: attach <id> <cwd> [replay] | list | kill <id> | revive <id> | version")


main(sys.argv[1:])
"""#
}
