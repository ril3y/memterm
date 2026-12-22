# Behavior checks for the Hosts session keeper (HostHolder.source), run by
# HostHolderTests with MEMTERM_HOLDER_SOURCE pointing at the embedded source.
import atexit, json, os, pty, select, subprocess, sys, time, tempfile, signal

HOLDER = os.environ["MEMTERM_HOLDER_SOURCE"]
SRC = open(HOLDER).read()
KEEPER_DIRS = []


def keeper_dir():
    # Every keeper this script starts lives in one of these; at exit each one's
    # sessions are ended, so a run (passed or failed) leaves no shells and no
    # pseudo-terminals behind. A keeper with no sessions then exits by itself.
    k = tempfile.mkdtemp(prefix="mth")
    KEEPER_DIRS.append(k)
    return k


def end_all_sessions():
    for k in KEEPER_DIRS:
        e = dict(os.environ, MEMTERM_HOLDER_DIR=k)
        try:
            lst = json.loads(subprocess.run([sys.executable, "-c", SRC, "list"], env=e,
                                            capture_output=True, timeout=10).stdout or b"{}")
        except Exception:
            continue
        for s in lst.get("sessions", []):
            subprocess.run([sys.executable, "-c", SRC, "kill", s["id"]], env=e,
                           capture_output=True, timeout=10)


atexit.register(end_all_sessions)
d = keeper_dir()
env = dict(os.environ, MEMTERM_HOLDER_DIR=d, SHELL="/bin/sh", TERM="xterm-256color", PS1="$ ")


def attach(key, cwd="/tmp", replay=65536, prompt=True, like=None):
    pid, fd = pty.fork()
    if pid == 0:
        extra = [like] if like else []
        os.execve(sys.executable, [sys.executable, "-c", SRC, "attach", key, cwd, str(replay)] + extra, env)
    if prompt:
        read_until(fd, b"$ ")
    return pid, fd


def read_until(fd, needle, timeout=5):
    buf = b""
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            buf += data
            if needle in buf:
                return buf
    raise AssertionError("did not see %r in %r" % (needle, buf[-500:]))


def run(*args):
    return json.loads(subprocess.check_output([sys.executable, "-c", SRC] + list(args), env=env))


ok = lambda m: print("PASS", m)

# 1. attach creates a session; typing works
pid, fd = attach("tab-1")
os.write(fd, b"echo hel''lo-one; export MARK=kept\n")
read_until(fd, b"hello-one")
ok("new session runs commands")

# 2. list shows it, attached
ls = run("list")["sessions"]
assert [s["id"] for s in ls] == ["tab-1"] and ls[0]["attached"] == 1, ls
ok("list shows the session")

# 3. client dies (link drop): session survives
os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0); os.close(fd)
time.sleep(0.3)
ls = run("list")["sessions"]
assert [s["id"] for s in ls] == ["tab-1"] and ls[0]["attached"] == 0, ls
ok("session survives a dropped client")

# 4. reattach: replay shows earlier output, and shell state is the same process
pid, fd = attach("tab-1", prompt=False)
read_until(fd, b"hello-one")
os.write(fd, b"echo mark=$MARK\n")
read_until(fd, b"mark=kept")
ok("reattach replays and keeps the same shell")

# 5. exit ends the session and the client exits with the shell's status
os.write(fd, b"exit 3\n")
_, status = os.waitpid(pid, 0)
assert os.WEXITSTATUS(status) == 3, status
assert run("list")["sessions"] == []
ok("exit ends the session with its status")

# 6. kill ends a detached session
pid, fd = attach("tab-2")
os.write(fd, b"echo two\n"); read_until(fd, b"two")
os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0); os.close(fd)
assert run("kill", "tab-2")["found"] is True
time.sleep(0.5)
assert run("list")["sessions"] == [], run("list")
ok("kill ends a detached session")

# 7. exit 255 is mapped (255 means link drop to memterm)
pid, fd = attach("tab-3")
os.write(fd, b"exit 255\n")
_, status = os.waitpid(pid, 0)
assert os.WEXITSTATUS(status) == 1, status
ok("exit 255 maps to 1")

# 8. a full-screen program: reattach replays from its alternate screen entry
pid, fd = attach("tab-4")
os.write(fd, b"printf 'before\\n'; printf '\\033[?1049hTUI-SCREEN'; sleep 30\n")
read_until(fd, b"TUI-SCREEN")
os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0); os.close(fd)
pid, fd = attach("tab-4", prompt=False)
out = read_until(fd, b"TUI-SCREEN")
assert b"\x1b[?1049h" in out, out
ok("alternate screen replay")
os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0)
run("kill", "tab-4")

# 10. revive (Codex review 2026-12-13): a gone session's recorded resume
# command runs in a NEW session in its recorded folder; nothing is typed into
# a session that is still there; a missing folder runs nothing.
bindir = tempfile.mkdtemp(prefix="mthb")
with open(os.path.join(bindir, "hermes"), "w") as f:
    f.write("#!/bin/sh\necho HERMES-RAN-IN-$(pwd) \"$@\"\n[ -f .wait ] && exec sleep 60\nexit 0\n")
os.chmod(os.path.join(bindir, "hermes"), 0o755)
env["PATH"] = bindir + ":" + env.get("PATH", "/usr/bin:/bin")
work = os.path.realpath(tempfile.mkdtemp(prefix="mthw"))
d2 = keeper_dir()
env["MEMTERM_HOLDER_DIR"] = d2  # a fresh keeper loads these records at start
records = {"rv-1": {"kind": "hermes", "resume": "hermes --continue", "cwd": work, "at": 1},
           "rv-2": {"kind": "hermes", "resume": "hermes --continue", "cwd": "/nonexistent-mth", "at": 1},
           "rv-bad": {"kind": "codex", "resume": "codex resume --last", "cwd": work, "at": 1}}
with open(os.path.join(d2, "agents.json"), "w") as f:
    json.dump(records, f)
r = run("revive", "rv-1")
assert r["ok"] and r["state"] == "started", r
pid, fd = attach("rv-1", prompt=False)
read_until(fd, ("HERMES-RAN-IN-" + work + " --continue").encode())
ok("revive runs the recorded command in a new session, in its folder")
r = run("revive", "rv-1")
assert r["ok"] and r["state"] in ("shell", "running"), r
ok("revive never types into a session that is still there")
os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0); os.close(fd)
r = run("revive", "rv-2")
assert not r["ok"] and r["error"] == "folder missing", r
assert "rv-2" not in [s["id"] for s in run("list")["sessions"]]
ok("a missing folder runs nothing")
r = run("revive", "rv-bad")
assert not r["ok"], r
ok("a guessed resume (--last) is never run")

# 11. with no keeper running, a kill whose save fails is not reported done,
# and the record stays (the Mac keeps its close note and tries again).
d3 = keeper_dir()
env["MEMTERM_HOLDER_DIR"] = d3
with open(os.path.join(d3, "agents.json"), "w") as f:
    json.dump({"k-1": records["rv-1"]}, f)
rec_path = os.path.join(d3, "agents.json")
if hasattr(os, "chflags"):
    import stat as st
    os.chflags(rec_path, st.UF_IMMUTABLE)  # the save can't replace it
    try:
        r = run("kill", "k-1")
    finally:
        os.chflags(rec_path, 0)
    assert r["ok"] is False, r
    assert "k-1" in json.load(open(rec_path))
    r = run("kill", "k-1")
    assert r["ok"] is True and "k-1" not in json.load(open(rec_path)), r
    ok("an offline kill is ok only once its record is really gone")
env["MEMTERM_HOLDER_DIR"] = d

# 12. after a restart, opening a saved agent's tab holds the session: it stays
# restorable (listed as gone), Restore starts the agent in that same session
# exactly once, and a key press instead gives a plain shell.
d4 = keeper_dir()
env["MEMTERM_HOLDER_DIR"] = d4
with open(os.path.join(d4, "agents.json"), "w") as f:
    json.dump({"h-1": dict(records["rv-1"], name="g2 hermes"), "h-2": records["rv-1"]}, f)
pid, fd = attach("h-1", cwd=work, prompt=False)
read_until(fd, b"Restore Sessions")
lst = run("list")
assert [g["id"] for g in lst["gone"]] == ["h-1", "h-2"] and lst["sessions"] == [], lst
r = run("revive", "h-1")
assert r["ok"] and r["state"] == "started", r
read_until(fd, ("HERMES-RAN-IN-" + work).encode())
r = run("revive", "h-1")
assert r["ok"] and r["state"] in ("shell", "running"), r
ok("a held tab stays restorable and Restore starts it there once")
p2, f2 = attach("h-2", cwd=work, prompt=False)
read_until(f2, b"plain shell")
os.write(f2, b"x")
read_until(f2, b"$ ")
os.write(f2, b"echo shell-$((6*7))\n")
read_until(f2, b"shell-42")
ok("a key press in a held tab gives a plain shell")
for p_, f_ in ((pid, fd), (p2, f2)):
    os.kill(p_, signal.SIGKILL); os.waitpid(p_, 0); os.close(f_)

# 13. an inventory that can't be read never acknowledges a close.
d5 = keeper_dir()
env["MEMTERM_HOLDER_DIR"] = d5
os.mkdir(os.path.join(d5, "agents.json"))
r = run("kill", "k-9")
assert r["ok"] is False, r
r = run("list")
assert r["inventory"] is False and r["gone"] == [], r
ok("an unreadable inventory never acknowledges a close, and says it can't be read")
env["MEMTERM_HOLDER_DIR"] = d

# 14. close cleanup targets (Codex review 2026-12-13): only groups whose live
# processes are still in the closed session; a session number now led by a
# different process (reused) gets nothing; never group 0/1 or negative.
keeper = {"__name__": "keeper-under-test"}
exec(compile(SRC, "keeper", "exec"), keeper)
ct = keeper["close_targets"]
table = [(500, 500, 500, 10), (501, 501, 500, 11), (502, 501, 500, 12), (600, 600, 600, 13), (1, 1, 1, 0), (700, 0, 500, 14)]
assert ct(500, 10, {501}, table) == {500, 501}, ct(500, 10, {501}, table)
# the shell (500) is gone; its job that ignored the hangup is still found
assert ct(500, 10, set(), [r for r in table if r[0] != 500]) == {501}
# 500 is now a different process (another start time): nothing at all
assert ct(500, 10, {501}, [(500, 500, 500, 99), (501, 501, 500, 11)]) == set()
# a group that vanished (and whose number another session now uses): skipped
assert ct(500, 10, {600}, [(500, 500, 500, 10), (600, 600, 600, 13)]) == {500}
# Later (the 3 s escalation), identity must be proven: same numbers but no
# /proc, or no start time recorded at close, signal nothing.
assert ct(500, 10, {500, 501}, None, delayed=True) == set()
assert ct(500, None, {501}, table, delayed=True) == set()
assert ct(500, 10, {501}, table, delayed=True) == {500, 501}
assert ct(500, 10, {501}, [(500, 500, 500, 99), (501, 501, 500, 11)], delayed=True) == set()
ok("close cleanup signals only what is still in the closed session")

# 15. a new tab opened from another tab starts in that tab's current folder
# (the folder the person cd'd to, not where the tab began); an unknown source
# or a vanished folder falls back to the folder asked for.
here = os.path.realpath(tempfile.mkdtemp(prefix="mthn"))
ps, fs = attach("src-1")
os.write(fs, ("cd " + here + "; echo moved-$((2*3))\n").encode())
read_until(fs, b"moved-6")
time.sleep(0.2)
pn, fn = attach("new-1", cwd="~", like="src-1")
os.write(fn, b"echo at-$(pwd)\n")
read_until(fn, ("at-" + here).encode())
ok("a new tab starts where its source tab is")
fallback = os.path.realpath(tempfile.mkdtemp(prefix="mthf"))
pu, fu = attach("new-2", cwd=fallback, like="no-such-tab")
os.write(fu, b"echo at-$(pwd)-end\n")
read_until(fu, ("at-" + fallback + "-end").encode())
ok("an unknown source tab falls back to the folder asked for")
gone = os.path.realpath(tempfile.mkdtemp(prefix="mthg"))
os.write(fs, ("cd " + gone + "; echo in-gone\n").encode())
read_until(fs, b"in-gone")
os.rmdir(gone)
time.sleep(0.2)
pg, fg = attach("new-3", cwd=fallback, like="src-1")
os.write(fg, b"echo at-$(pwd)-end\n")
read_until(fg, ("at-" + fallback + "-end").encode())
ok("a source folder that vanished falls back to the folder asked for")
for p_, f_ in ((ps, fs), (pn, fn), (pu, fu), (pg, fg)):
    os.kill(p_, signal.SIGKILL); os.waitpid(p_, 0); os.close(f_)
for k in ("src-1", "new-1", "new-2", "new-3"):
    run("kill", k)

# 9. bad id refused
r = subprocess.run([sys.executable, "-c", SRC, "attach", "../x", "/tmp"], env=env, capture_output=True)
assert r.returncode != 0
ok("bad id refused")
print("ALL PASS")
