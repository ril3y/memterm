# Behavior checks for the Hosts session keeper (HostHolder.source), run by
# HostHolderTests with MEMTERM_HOLDER_SOURCE pointing at the embedded source.
import json, os, pty, select, subprocess, sys, time, tempfile, signal

HOLDER = os.environ["MEMTERM_HOLDER_SOURCE"]
SRC = open(HOLDER).read()
d = tempfile.mkdtemp(prefix="mth")
env = dict(os.environ, MEMTERM_HOLDER_DIR=d, SHELL="/bin/sh", TERM="xterm-256color", PS1="$ ")


def attach(key, cwd="/tmp", replay=65536, prompt=True):
    pid, fd = pty.fork()
    if pid == 0:
        os.execve(sys.executable, [sys.executable, "-c", SRC, "attach", key, cwd, str(replay)], env)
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

# 9. bad id refused
r = subprocess.run([sys.executable, "-c", SRC, "attach", "../x", "/tmp"], env=env, capture_output=True)
assert r.returncode != 0
ok("bad id refused")
print("ALL PASS")
