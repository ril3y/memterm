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
    public static let version = 3
    /// The first keeper whose revive starts a new session instead of typing
    /// into a shell, and whose records are process-proven.
    public static let safeReviveVersion = 3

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
    /// `like`: the Hosts tab this one was opened from (new tab, split); a new
    /// session starts in that tab's current folder on the host.
    public static func attachCommand(id: String, cwd: String?, replay: Int, like: String? = nil) -> String? {
        guard isSessionId(id) else { return nil }
        let folder = (cwd?.isEmpty == false && !(cwd ?? "").contains(where: \.isNewline)) ? cwd! : "~"
        var args = ["attach", id, folder, String(max(0, replay))]
        if let like, isSessionId(like) { args.append(like) }
        return command(args, fallback: #"exec "${SHELL:-/bin/sh}" -l"#)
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
        /// The version of the keeper that answered (a server already
        /// running on the host may be older than the source memterm sends).
        public var version: Int = 0
        /// False when the host's saved-agent file exists but couldn't be read:
        /// an empty `gone` then means "unknown", not "nothing saved".
        public var inventoryReadable: Bool = true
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
        /// Keeper v3: "shell" when the session's own shell is in front,
        /// "other" when another program is, nil when unknown.
        public var front: String? = nil
    }

    public enum LaunchOutcome: Equatable, Sendable { case running, exited, unknown }

    /// What a list taken shortly after a revive says about the agent it
    /// started (Codex review 2026-12-13). "Exited" needs positive evidence:
    /// the session is gone, or its own shell is back in front. An agent of
    /// that kind in front is running. Anything else (no list, no argv, some
    /// other program in front) is unknown.
    public static func launchOutcome(id: String, kind: String, after: Listing?) -> LaunchOutcome {
        guard let after else { return .unknown }
        guard let session = after.sessions.first(where: { $0.id == id }) else { return .exited }
        if session.front == "shell" { return .exited }
        let agentInFront = session.front == "other" && session.cmd.prefix(3).contains {
            ($0 as NSString).lastPathComponent.lowercased().hasPrefix(kind.lowercased())
        }
        return agentInFront ? .running : .unknown
    }

    private struct ListReply: Decodable {
        let ok: Bool; let v: Int; let sessions: [Session]?; let gone: [Gone]?; let inventory: Bool?
    }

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
        return Listing(sessions: sessions, gone: gone, version: reply.v, inventoryReadable: reply.inventory ?? true)
    }

    public enum Revive: Equatable, Sendable {
        /// A new session started with the recorded resume command.
        case started
        /// The session is still there with the agent in front.
        case running
        /// The session is there with its shell in front: nothing was typed.
        case shell
        /// The recorded folder no longer exists: nothing ran.
        case folderMissing(String)
    }

    /// What revive did; nil for a failure, garbage or an older keeper
    /// (whose "typed" reply is not accepted).
    public static func parseRevive(_ data: Data) -> Revive? {
        guard data.count < 1 << 16,
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if reply["ok"] as? Bool == true {
            switch reply["state"] as? String {
            case "started": return .started
            case "running": return .running
            case "shell": return .shell
            default: return nil
            }
        }
        if reply["error"] as? String == "folder missing" { return .folderMissing(reply["cwd"] as? String ?? "") }
        return nil
    }

    public static let source: String = #"""
# memterm session keeper (Hosts). Sent by memterm over its own SSH
# connection as `python3 -c <this> <op> ...`; nothing is installed. A small
# background server holds each Hosts tab's shell on this host, so the shell
# and whatever runs in it (an agent) keep running when the link drops, the
# Mac sleeps, or memterm quits. memterm reattaches by the tab's id.
# Ops: attach <id> <cwd> <replay-bytes> [like-id] | list | kill <id> | revive <id> | version
# It also remembers which agent each session runs and that agent's exact
# resume command (agents.json beside the socket), so after the host restarts
# memterm's Restore Sessions can start each one again (revive).
import errno, fcntl, json, os, pty, re, select, signal, socket, stat, struct, subprocess, sys, termios, time

V = 3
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
# Only exact, process-proven conversations are remembered (a --continue or
# --last guess could open another session's conversation).
RESUME = re.compile(r"^(?:claude --resume %s|codex resume %s|hermes --continue)$" % (UUID, UUID))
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

INTERPRETERS = ("node", "nodejs", "bun", "deno", "python", "python3")


def agent_kind(cmd):
    # The agent binary itself, or a known interpreter running the agent's
    # entry script. Anything else (cat codex, an editor on a file named
    # claude) is not an agent.
    if not cmd:
        return None
    first = os.path.basename(cmd[0]).lower()
    for kind in ("claude", "codex", "hermes"):
        if first == kind:
            return kind
    if first in INTERPRETERS or re.match(r"^python3\.\d+$", first):
        for arg in cmd[1:3]:
            if arg.startswith("-"):
                continue
            name = os.path.basename(arg).lower()
            for kind in ("claude", "codex", "hermes"):
                if name in (kind, kind + ".js", kind + ".mjs", kind + ".py"):
                    return kind
            break
    return None


def proc_env(pid, name):
    try:
        with open("/proc/%d/environ" % pid, "rb") as f:
            for item in f.read().split(b"\0"):
                if item.startswith(name.encode() + b"="):
                    return item.split(b"=", 1)[1].decode("utf-8", "replace")
    except OSError:
        pass
    return ""


def stat_ticks(pid):
    try:
        with open("/proc/%d/stat" % pid) as f:
            return int(f.read().rsplit(")", 1)[1].split()[19])
    except (OSError, ValueError, IndexError):
        return None


def claude_session(pid):
    # Claude's registry entry for this exact process: same pid and the same
    # process start (a reused pid never matches).
    root = proc_env(pid, "CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")
    try:
        with open(os.path.join(root, "sessions", "%d.json" % pid)) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or data.get("pid") != pid:
        return None
    ticks = stat_ticks(pid)
    if ticks is None or str(data.get("procStart", "")) != str(ticks):
        return None
    sid = str(data.get("sessionId", ""))
    return sid if re.fullmatch(UUID, sid) else None


def proc_start(pid):
    ticks = stat_ticks(pid)
    if ticks is None:
        return 0.0
    try:
        with open("/proc/stat") as f:
            btime = next(int(line.split()[1]) for line in f if line.startswith("btime"))
        return btime + ticks / os.sysconf("SC_CLK_TCK")
    except (OSError, ValueError, StopIteration):
        return 0.0


def descendants(pid):
    kids = {}
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            with open("/proc/%s/stat" % name) as f:
                ppid = int(f.read().rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            continue
        kids.setdefault(ppid, []).append(int(name))
    out, todo = [], [pid]
    while todo and len(out) < 256:
        p = todo.pop()
        out.append(p)
        todo.extend(kids.get(p, []))
    return out


HOME_VARS = {"codex": "CODEX_HOME", "claude": "CLAUDE_CONFIG_DIR"}
ROLLOUT_ID = re.compile(r"^rollout-.*-(%s)\.jsonl$" % UUID)


def codex_session(pid):
    # The conversation file this Codex (or a process under it) has open.
    # Codex writes its rollout as it goes, so an open file is the process's
    # own conversation; nothing is guessed from times or folders.
    root = os.path.realpath(os.path.join(proc_env(pid, "CODEX_HOME") or os.path.join(HOME, ".codex"), "sessions"))
    ids = set()
    for p in descendants(pid):
        try:
            fds = os.listdir("/proc/%d/fd" % p)
        except OSError:
            continue
        for fd in fds:
            target = read_link("/proc/%d/fd/%s" % (p, fd))
            if target.startswith(root + "/"):
                m = ROLLOUT_ID.match(os.path.basename(target))
                if m:
                    ids.add(m.group(1))
    return ids.pop() if len(ids) == 1 else None


def resume_for(kind, pid):
    # The exact resume command, or None when this process's own
    # conversation can't be told for certain (nothing is recorded then).
    if kind == "claude":
        sid = claude_session(pid)
        return "claude --resume " + sid if sid else None
    if kind == "codex":
        sid = codex_session(pid)
        return "codex resume " + sid if sid else None
    return "hermes --continue"


def load_agents():
    # (records, ok). ok is False when the file exists but can't be read or
    # parsed: absence from an unreadable inventory proves nothing.
    try:
        with open(AGENTS) as f:
            data = json.load(f)
    except FileNotFoundError:
        return {}, True
    except (OSError, ValueError):
        return {}, False
    if not isinstance(data, dict):
        return {}, False
    return {k: v for k, v in data.items()
            if KEY.match(str(k)) and isinstance(v, dict) and RESUME.match(str(v.get("resume", "")))
            and len(str(v.get("name", ""))) <= 200 and valid_home(v.get("home"))}, True


def proc_table():
    # (pid, pgrp, session, start) for every process, from /proc; None where
    # there is no /proc (macOS), so callers fall back to what they can check.
    try:
        names = os.listdir("/proc")
    except OSError:
        return None
    rows = []
    for name in names:
        if not name.isdigit():
            continue
        try:
            with open("/proc/%s/stat" % name) as f:
                fields = f.read().rsplit(")", 1)[1].split()
            rows.append((int(name), int(fields[2]), int(fields[3]), int(fields[19])))
        except (OSError, ValueError, IndexError):
            continue
    return rows


def close_targets(sid, leader_start, extra, table, delayed=False):
    # The process groups to signal for a closed terminal session `sid`.
    # A group counts only while a live process of it is still in that very
    # session: a session id can't be handed to a new process while any
    # member lives, and a leader with another start time means the number
    # was reused, so nothing is signalled. Never group 0 or 1, or negative.
    # At close the leader is not yet reaped, so its number is still ours.
    # Later (`delayed`) identity must be proven by the start time recorded
    # at close: without /proc, or without that start time, nothing is
    # signalled (a leader number reused meanwhile would look the same).
    if delayed and (table is None or leader_start is None):
        return set()
    if table is None:
        # No /proc: only groups the system confirms are in this session.
        out = set()
        for g in {sid} | set(extra):
            try:
                if g > 1 and os.getsid(g) == sid:
                    out.add(g)
            except OSError:
                pass
        return out
    for pid, _, _, start in table:
        if pid == sid and leader_start is not None and start != leader_start:
            return set()
    return {pgrp for _, pgrp, session, _ in table if session == sid and pgrp > 1}


def valid_home(home):
    return home is None or (isinstance(home, str) and home.startswith("/") and len(home) < 1024
                            and not any(c in home for c in "\n\r\0"))


def save_agents(agents):
    # True only once the new file is durably in place.
    import tempfile
    try:
        fd, tmp = tempfile.mkstemp(prefix=".agents-", dir=DIR)
    except OSError:
        return False
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(agents, f, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, AGENTS)
        dfd = os.open(DIR, os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
        return True
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return False


def lock_dir():
    # The lock a running server holds for its whole life: holding it here
    # means no server is running or starting while this edits agents.json.
    try:
        fd = os.open(os.path.join(DIR, "lock"), os.O_RDWR | os.O_CREAT, 0o600)
    except OSError:
        return -1  # can't even take the lock: nothing can be saved
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd
    except OSError:
        os.close(fd)
        return None


# ---------------------------------------------------------------- server

class Session:
    def __init__(self, key, cwd, rows, cols, term, command=None, hold=False, home=None):
        self.key = key
        self.buf = bytearray()
        self.alt = None  # offset in buf of the last alternate-screen entry
        self.title = ""
        self.clients = set()
        self.created = int(time.time())
        self.inbuf = b""
        self.eof = False
        self.ending = False  # hung up; gone once reaped
        self.cwd = cwd
        self.term = term
        self.size = (rows, cols)
        self.pid = None
        self.fd = -1
        # Held: opened for a saved agent after the host restarted. Nothing
        # runs until Restore starts the agent here or the person types (a
        # plain shell then). The saved agent stays restorable meanwhile.
        self.held = hold
        if not hold:
            self.start(command, home)

    def start(self, command=None, home=None):
        self.held = False
        shell = os.environ.get("SHELL") or "/bin/sh"
        cwd, key, term = self.cwd, self.key, self.term
        pid, fd = pty.fork()
        if pid == 0:
            try:
                os.chdir(cwd)
            except OSError:
                if command:
                    os._exit(66)  # a resume never runs in another folder
                try:
                    os.chdir(HOME)
                except OSError:
                    pass
            os.environ["TERM"] = term
            os.environ["MEMTERM_HOLDER_SESSION"] = key
            try:
                if command:
                    # The recorded resume command (checked against RESUME)
                    # runs in this new session, in the verified folder (again
                    # after login files run), with the agent's own data folder
                    # when it had one; the shell takes over when it ends.
                    # Nothing is typed into an existing shell.
                    kind = command.split()[0]
                    if home and kind in HOME_VARS:
                        os.environ[HOME_VARS[kind]] = home
                    # The login shell sets PATH up, then a POSIX sh with job
                    # control (set -m) runs the agent as the terminal's
                    # foreground job, so it is seen as the agent it is.
                    import shlex
                    posix = "cd -- %s || exit 66; set -m; %s; exec \"$SHELL\" -l" % (shlex.quote(cwd), command)
                    os.execv(shell, [shell, "-l", "-c", "exec /bin/sh -c " + shlex.quote(posix)])
                os.execv(shell, ["-" + os.path.basename(shell)])
            except OSError:
                os._exit(127)
        self.pid = pid
        self.fd = fd
        set_size(fd, self.size[0], self.size[1])
        nonblock(fd)

    def output(self, data):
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
        if self.fd < 0:
            self.size = (rows, cols)
            return
        if (rows, cols) == self.size and cols > 2:
            # Same size: a one-column wiggle makes full-screen programs redraw.
            set_size(self.fd, rows, cols - 1)
            timers.append((time.time() + 0.08, lambda: self.fd >= 0 and set_size(self.fd, rows, cols)))
        else:
            set_size(self.fd, rows, cols)
        self.size = (rows, cols)

    def info(self):
        fg = self.pid
        fg_known = False
        try:
            fg = os.tcgetpgrp(self.fd)
            fg_known = True
        except OSError:
            pass
        return {"id": self.key, "pid": self.pid, "created": self.created, "title": self.title,
                "attached": len(self.clients),
                "cwd": read_link("/proc/%d/cwd" % fg) or read_link("/proc/%d/cwd" % self.pid),
                "cmd": read_cmdline(fg), "shell": read_cmdline(self.pid),
                # Which is in front: the session's own shell, another
                # program, or unknown (the terminal couldn't be asked).
                "front": "shell" if fg == self.pid and self.fd >= 0 and fg_known else
                         ("other" if fg_known else None)}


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
    agents, loaded = load_agents()
    inventory = [loaded]  # False: the file exists but couldn't be read
    seen = {}      # session -> the agent pid this server saw running in it
    found = {}     # key -> (agent pid, its start time, proven resume or None)
    scanned = [0.0]

    def forget(key):
        # Dropped from memory only once the file says so too; an inventory
        # that couldn't be read proves nothing, so nothing is acknowledged.
        seen.pop(key, None)
        found.pop(key, None)
        if not inventory[0]:
            disk, ok = load_agents()
            if not ok:
                return False
            agents.clear()
            agents.update(disk)
            inventory[0] = True
        if key in agents:
            rest = {k: v for k, v in agents.items() if k != key}
            if not save_agents(rest):
                return False
            agents.pop(key, None)
        return True

    def alive(pid):
        try:
            with open("/proc/%d/stat" % pid) as f:
                return f.read().rsplit(")", 1)[1].split()[0] != "Z"
        except (OSError, IndexError):
            return False

    def scan():
        changed = False
        for s in list(sessions.values()):
            if s.fd < 0 or s.eof or s.ending:
                continue
            try:
                fg = os.tcgetpgrp(s.fd)
            except OSError:
                continue
            kind = agent_kind(read_cmdline(fg)) if fg != s.pid else None
            if kind:
                # Re-proven on every scan: a process that moved to another
                # conversation is followed; an earlier proof counts only for
                # this exact process (same pid and start).
                start = proc_start(fg)
                hit = found.get(s.key)
                proof = resume_for(kind, fg)
                same = hit is not None and hit[0] == fg and hit[1] == start
                if proof is None and same:
                    proof = hit[2]
                if proof is None and hit is not None and not same and hit[2] is not None and s.key in agents:
                    # A different, unproven agent runs here now: the old
                    # record is not what this session runs any more.
                    del agents[s.key]
                    changed = True
                found[s.key] = (fg, start, proof)
                seen[s.key] = fg
                if proof is None:
                    continue  # not proven: remember nothing new
                cwd = read_link("/proc/%d/cwd" % fg)
                if not cwd:
                    continue
                old = agents.get(s.key) or {}
                rec = {"kind": kind, "resume": proof, "cwd": cwd}
                if kind in HOME_VARS:
                    home = proc_env(fg, HOME_VARS[kind]) or None
                    rec["home"] = home if valid_home(home) else None
                if any(old.get(k) != rec[k] for k in rec):
                    # A name memterm gave it is kept.
                    agents[s.key] = dict(old, **rec, at=int(time.time()))
                    changed = True
            elif fg == s.pid and s.key in seen and s.key in agents and not alive(seen[s.key]):
                # The agent this server saw has exited (not stopped or put in
                # the background) and the shell is back in front.
                changed = True
                seen.pop(s.key, None)
                del agents[s.key]
        if changed and (not inventory[0] or not save_agents(agents)):
            # Keep memory and disk the same: what is on disk stands.
            disk, ok = load_agents()
            agents.clear()
            agents.update(disk)
            inventory[0] = ok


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
        forget(s.key)  # its shell exited: nothing to bring back (kept on disk if the save fails)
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
        if s.held:
            end(s, 0)  # nothing ever ran in it
            return
        # As closing a terminal window does: the terminal goes away (the
        # kernel hangs up its programs), then every process group in this
        # terminal's session is told directly (the shell's, the job in front
        # such as an agent, background jobs). Three seconds later whatever of
        # that session is still alive is stopped for good, even if the shell
        # itself already exited (a job that ignores the hangup outlives it).
        sid = s.pid
        table = proc_table()
        leader_start = next((st for pid, _, _, st in table or [] if pid == sid), None)
        extra = set()
        if s.fd >= 0:
            try:
                extra.add(os.tcgetpgrp(s.fd))
            except OSError:
                pass
            try:
                os.close(s.fd)
            except OSError:
                pass
            s.fd = -1
        s.eof = True
        s.ending = True
        s.inbuf = b""
        for g in close_targets(sid, leader_start, extra, table):
            for sig in (signal.SIGHUP, signal.SIGCONT):
                try:
                    os.killpg(g, sig)
                except OSError:
                    pass

        def stop():
            # Checked again now: only groups still in this same session.
            for g in close_targets(sid, leader_start, extra, proc_table(), delayed=True):
                try:
                    os.killpg(g, signal.SIGKILL)
                except OSError:
                    pass
        timers.append((time.time() + 3, stop))

    def hello(c, msg):
        op = msg.get("op")
        if op == "list":
            scan()
            listed = []
            for s in sessions.values():
                if s.ending or s.held:
                    continue  # closed and on its way out, or nothing running yet
                info = s.info()
                info["agent"] = agents.get(s.key)
                listed.append(info)
            if not inventory[0]:
                # Try again: the file may be readable now.
                disk, inventory[0] = load_agents()
                if inventory[0]:
                    agents.update({k: v for k, v in disk.items() if k not in agents})
            gone = [dict(rec, id=k) for k, rec in sorted(agents.items())
                    if k not in sessions or sessions[k].held]
            c.send(b"H", json.dumps({"ok": True, "v": V, "sessions": listed, "gone": gone,
                                     "inventory": bool(inventory[0])}).encode())
            c.closing = True
        elif op == "kill":
            s = sessions.get(msg.get("id"))
            if s is not None:
                hang_up(s)
            saved = forget(str(msg.get("id", "")))
            c.send(b"H", json.dumps({"ok": saved, "v": V, "found": s is not None,
                                     "error": None if saved else "could not save"}).encode())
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
            if s is not None and s.ending:
                c.send(b"H", json.dumps({"ok": False, "error": "this session was closed"}).encode())
                c.closing = True
                return
            new = s is None
            if new:
                term = str(msg.get("term") or "xterm-256color")
                if not re.match(r"^[A-Za-z0-9._+-]{1,64}$", term):
                    term = "xterm-256color"
                rec = agents.get(key)
                s = Session(key, str(msg.get("cwd") or HOME), rows, cols, term, hold=rec is not None)
                sessions[key] = s
                if s.held:
                    what = str(rec.get("name") or "%s in %s" % (rec.get("kind"), os.path.basename(str(rec.get("cwd")))))
                    s.output(("\r\n[memterm] %s was running here before this host restarted.\r\n"
                              "[memterm] Use Restore Sessions on this host to start it again where it left off,\r\n"
                              "[memterm] or press any key for a plain shell.\r\n" % what).encode("utf-8", "replace"))
            c.session = s
            s.clients.add(c)
            c.send(b"H", json.dumps({"ok": True, "v": V, "new": new}).encode())
            if s.held and s.buf:
                c.send(b"D", bytes(s.buf))
            elif not new:
                data = s.replay(int(msg.get("replay", 65536)))
                if data:
                    c.send(b"D", data)
                s.resize(rows, cols, timers)
        elif op == "revive":
            # Start the remembered agent again, only in a NEW session (its
            # shell is gone, say the host restarted), only in its recorded
            # folder, and only with the resume command recorded here.
            # Nothing is ever typed into an existing shell.
            key = str(msg.get("id", ""))
            rec = agents.get(key)
            if not KEY.match(key) or rec is None or not RESUME.match(str(rec.get("resume", ""))):
                c.send(b"H", json.dumps({"ok": False, "error": "nothing remembered"}).encode())
                c.closing = True
                return
            s = sessions.get(key)
            if s is not None and not s.held:
                fg = None
                try:
                    fg = os.tcgetpgrp(s.fd) if s.fd >= 0 and not s.eof else None
                except OSError:
                    pass
                state = "shell" if fg == s.pid else "running"
                c.send(b"H", json.dumps({"ok": True, "v": V, "state": state}).encode())
                c.closing = True
                return
            cwd = str(rec.get("cwd") or "")
            if not (cwd.startswith("/") and os.path.isdir(cwd)):
                c.send(b"H", json.dumps({"ok": False, "error": "folder missing", "cwd": cwd}).encode())
                c.closing = True
                return
            if s is not None:
                # Held for this agent: it starts here, where its tab is.
                s.cwd = cwd
                s.start(str(rec["resume"]), rec.get("home"))
            else:
                s = Session(key, cwd, 24, 80, "xterm-256color", command=str(rec["resume"]), home=rec.get("home"))
                sessions[key] = s
            seen.pop(key, None)
            found.pop(key, None)
            c.send(b"H", json.dumps({"ok": True, "v": V, "state": "started", "pid": s.pid}).encode())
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
        reads = [lst] + [s.fd for s in sessions.values() if s.fd >= 0 and not s.eof] + [c.sock for c in clients.values() if not c.closing]
        writes = [c.sock for c in clients.values() if c.out] + [s.fd for s in sessions.values() if s.inbuf and s.fd >= 0]
        timeout = 0.05 if any(s.eof for s in sessions.values()) else 1.0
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
                        if c.session.held:
                            c.session.start()  # the key asked for a shell; it isn't typed
                        else:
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


def request(msg, spawn=False, timeout=None):
    s = server(spawn)
    if s is None:
        # No keeper running (say the host restarted): nothing is held, but
        # what it remembered is still on disk.
        if msg.get("op") == "kill":
            # Edit the file only while holding the server's lock, so no
            # server starting now reads it half-way; ok only once saved.
            for _ in range(100):
                lock = lock_dir()
                if lock == -1:
                    return {"ok": False, "v": V, "error": "could not save"}
                if lock is not None:
                    break
                s = server(False)
                if s is not None:
                    s.close()
                    return request(msg)
                time.sleep(0.05)
            else:
                return {"ok": False, "v": V, "error": "the keeper is starting"}
            try:
                agents, ok = load_agents()
                key = str(msg.get("id", ""))
                saved = ok and (key not in agents or save_agents({k: v for k, v in agents.items() if k != key}))
            finally:
                os.close(lock)
            return {"ok": saved, "v": V, "found": False, "error": None if saved else "could not save"}
        records, readable = load_agents()
        gone = [dict(rec, id=k) for k, rec in sorted(records.items())]
        return {"ok": True, "v": V, "sessions": [], "gone": gone, "found": False, "inventory": readable}
    if timeout is not None:
        s.settimeout(timeout)  # socket.timeout is an OSError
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


def pid_cwd(pid):
    """A process's current folder: /proc on Linux, lsof elsewhere (macOS)."""
    if pid <= 0:
        return ""
    if os.path.isdir("/proc/self"):
        return read_link("/proc/%d/cwd" % pid)
    try:
        out = subprocess.run(["lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"], capture_output=True,
                             timeout=2).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError):
        return ""
    for line in out.splitlines():
        if line.startswith("n/"):
            return line[1:]
    return ""


def folder_of(like):
    """Where held session `like` is now (a new tab opened from it starts
    there); "" when it isn't held here or its folder can't be read."""
    if not KEY.match(like):
        return ""
    try:
        # Bounded: a slow or stuck keeper costs the new tab its folder,
        # never its shell (Codex review).
        reply = request({"op": "list"}, timeout=2)
    except (OSError, SystemExit, ValueError):
        return ""
    for s in reply.get("sessions") or []:
        if s.get("id") == like:
            folder = str(s.get("cwd") or "") or pid_cwd(int(s.get("pid") or 0))
            return folder if folder.startswith("/") and os.path.isdir(folder) else ""
    return ""


def attach(key, cwd, replay, like=None):
    if not KEY.match(key):
        raise SystemExit("memterm: bad session id")
    if like:
        cwd = folder_of(like) or cwd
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
        sys.exit(attach(argv[1], argv[2], replay, argv[4] if len(argv) > 4 else None))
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
    raise SystemExit("usage: attach <id> <cwd> [replay [like-id]] | list | kill <id> | revive <id> | version")


if __name__ == "__main__":  # `python3 -c` runs it; tests load it to check pieces
    main(sys.argv[1:])
"""#
}
