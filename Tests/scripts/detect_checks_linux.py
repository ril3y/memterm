# Linux only (reads /proc). Run on a Linux host:
#   python3 detect_checks_linux.py <keeper source extracted from HostHolder.source>
# Verified on zeus 2026-12-13.
# Linux-only agent detection checks for the Hosts keeper (Codex review
# 2026-12-13). Runs in a throwaway folder: fake claude/codex, own keeper dir,
# own CODEX_HOME / CLAUDE_CONFIG_DIR. Usage: python3 detect_checks.py holder.py
import json, os, pty, select, subprocess, sys, tempfile, time, signal

SRC = open(sys.argv[1]).read()
root = tempfile.mkdtemp(prefix="mtdet")
hold = os.path.join(root, "h"); os.makedirs(hold)
bindir = os.path.join(root, "bin"); os.makedirs(bindir)
codex_home = os.path.join(root, "codex"); os.makedirs(codex_home)
claude_dir = os.path.join(root, "claude")
os.makedirs(os.path.join(claude_dir, "sessions"))
work = os.path.join(root, "proj"); os.makedirs(work)
U1 = "11111111-1111-4111-8111-111111111111"
U2 = "22222222-2222-4222-8222-222222222222"
U3 = "33333333-3333-4333-8333-333333333333"

open(os.path.join(bindir, "codex"), "w").write("""#!/usr/bin/env python3
import os, sys, time
sid = os.environ.get("FAKE_ID") or sys.argv[2]  # codex resume <id>
d = os.path.join(os.environ["CODEX_HOME"], "sessions", "2026", "12", "13")
os.makedirs(d, exist_ok=True)
f = open(os.path.join(d, "rollout-2026-12-13T10-00-00-%s.jsonl" % sid), "a")
f.write('{"payload": {"id": "%s", "cwd": "%s"}}\\n' % (sid, os.getcwd())); f.flush()
print("CODEX-UP", sid, flush=True)
while True:
    time.sleep(1)
""")
open(os.path.join(bindir, "claude"), "w").write("""#!/usr/bin/env python3
import json, os, time
pid = os.getpid()
ticks = open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[19]
json.dump({"pid": pid, "sessionId": os.environ["FAKE_ID"], "procStart": ticks},
          open(os.path.join(os.environ["CLAUDE_CONFIG_DIR"], "sessions", "%d.json" % pid), "w"))
print("CLAUDE-UP", flush=True)
while True:
    time.sleep(1)
""")
open(os.path.join(bindir, "stubborn"), "w").write("#!/bin/sh\ntrap '' HUP\necho STUBBORN-UP\nwhile :; do sleep 1; done\n")
for n in ("codex", "claude", "stubborn"):
    os.chmod(os.path.join(bindir, n), 0o755)

env = dict(os.environ, MEMTERM_HOLDER_DIR=hold, SHELL="/bin/sh", TERM="xterm-256color", PS1="$ ",
           PATH=bindir + ":" + os.environ["PATH"], CODEX_HOME=codex_home, CLAUDE_CONFIG_DIR=claude_dir, ENV="")


def read_until(fd, needle, timeout=8):
    buf = b""; end = time.time() + timeout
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
    raise AssertionError("did not see %r in %r" % (needle, buf[-400:]))


def attach(key, e_=None):
    pid, fd = pty.fork()
    if pid == 0:
        os.execve(sys.executable, [sys.executable, "-c", SRC, "attach", key, work, "0"], e_ or env)
    read_until(fd, b"$ ")
    return pid, fd


def run(*args):
    return json.loads(subprocess.check_output([sys.executable, "-c", SRC] + list(args), env=env))


def agents_after_scan():
    time.sleep(6)  # one scan
    return {s["id"]: (s.get("agent") or {}).get("resume") for s in run("list")["sessions"]}


ok = lambda m: print("PASS", m, flush=True)

# Two Codexes in one folder, the OLDER one writing last: each keeps its own.
a_pid, a = attach("cx-a")
os.write(a, ("FAKE_ID=%s %s/codex\n" % (U1, bindir)).encode()); read_until(a, b"CODEX-UP")
time.sleep(1.2)
b_pid, b = attach("cx-b")
os.write(b, ("FAKE_ID=%s %s/codex\n" % (U2, bindir)).encode()); read_until(b, b"CODEX-UP")
r = os.path.join(codex_home, "sessions", "2026", "12", "13", "rollout-2026-12-13T10-00-00-%s.jsonl" % U1)
os.utime(r, None)  # the older conversation is now the most recently written
got = agents_after_scan()
assert got.get("cx-a") == "codex resume " + U1 and got.get("cx-b") == "codex resume " + U2, got
ok("same-folder Codexes each keep their own conversation")

# Claude: the registry entry must be this exact process.
c_pid, c = attach("cl-a")
os.write(c, ("FAKE_ID=%s %s/claude\n" % (U3, bindir)).encode()); read_until(c, b"CLAUDE-UP")
got = agents_after_scan()
assert got.get("cl-a") == "claude --resume " + U3, got
ok("Claude is matched by pid and process start")

# A harmless program whose argument is named codex is not an agent.
d_pid, d = attach("cat")
open(os.path.join(work, "codex"), "w").close()
os.write(d, b"cat codex -\n")
got = agents_after_scan()
assert got.get("cat") is None, got
ok("cat codex is not an agent")

# Ctrl-Z: the agent is stopped, the shell is in front: the record stays.
os.write(c, b"\x1a"); read_until(c, b"$ ")
got = agents_after_scan()
assert got.get("cl-a") == "claude --resume " + U3, got
ok("a stopped (Ctrl-Z) agent is not forgotten")
# Back to the foreground and quit: now it is forgotten.
os.write(c, b"fg\n"); time.sleep(0.5); os.write(c, b"\x03"); read_until(c, b"$ ")
got = agents_after_scan()
assert got.get("cl-a") is None, got
ok("an agent that exited is forgotten")

# Restore: a revived Codex is the program in front of its session (so the
# Mac can confirm it started) and runs with the data folder it had.
U4 = "44444444-4444-4444-8444-444444444444"
hold2 = os.path.join(root, "h2"); os.makedirs(hold2)
home2 = os.path.join(root, "codex2"); os.makedirs(home2)
json.dump({"rv-c": {"kind": "codex", "resume": "codex resume " + U4, "cwd": work, "home": home2, "at": 1}},
          open(os.path.join(hold2, "agents.json"), "w"))
# The revive runs under a login shell, and /etc/profile resets PATH on
# Debian-style hosts: a throwaway HOME whose .profile puts the fakes first
# (as a real ~/.profile puts ~/.local/bin first). Never the real agents.
with open(os.path.join(root, ".profile"), "w") as f_:
    f_.write("PATH=%s:$PATH; export PATH\n" % bindir)
env2 = dict(env, MEMTERM_HOLDER_DIR=hold2, HOME=root)
r2 = json.loads(subprocess.check_output([sys.executable, "-c", SRC, "revive", "rv-c"], env=env2))
assert r2["ok"] and r2["state"] == "started", r2
front = None
end = time.time() + 8
while time.time() < end:
    lst = json.loads(subprocess.check_output([sys.executable, "-c", SRC, "list"], env=env2))
    front = [s_["cmd"] for s_ in lst["sessions"] if s_["id"] == "rv-c"]
    if front and any(a_ == os.path.join(bindir, "codex") for a_ in front[0][:3]):
        break
    time.sleep(0.3)
assert front and any(a_ == os.path.join(bindir, "codex") for a_ in front[0][:3]), front
rollouts = [f_ for _, _, fs in os.walk(os.path.join(home2, "sessions")) for f_ in fs]
assert any(U4 in f_ for f_ in rollouts), rollouts
subprocess.check_output([sys.executable, "-c", SRC, "kill", "rv-c"], env=env2)
ok("a revived agent is in front of its session, with its own data folder")


def fakes_left(mark=None, timeout=6):
    end = time.time() + timeout
    while True:
        left = []
        for p_ in os.listdir("/proc"):
            if p_.isdigit():
                try:
                    cmd_ = open("/proc/%s/cmdline" % p_, "rb").read()
                    if bindir.encode() in cmd_ and (mark is None or mark.encode() in cmd_):
                        left.append(int(p_))
                except OSError:
                    pass
        if not left or time.time() > end:
            return left
        time.sleep(0.3)


assert not fakes_left(U4), "closing a revived session left its agent running"
ok("closing a revived session ends its agent")

# A job that ignores the hangup, in a shell that exits on it at once (bash
# does; dash waits for its job): the close still ends the job, though the
# shell's session entry is gone by the time the 3 s cleanup runs.
# Its own keeper, so its sessions start bash.
hold3 = os.path.join(root, "h3"); os.makedirs(hold3)
env3 = dict(env, SHELL="/bin/bash", HOME=root, MEMTERM_HOLDER_DIR=hold3)
e_pid, e = attach("stub", env3)
os.write(e, ("%s/stubborn\n" % bindir).encode()); read_until(e, b"STUBBORN-UP")
os.kill(e_pid, signal.SIGKILL); os.waitpid(e_pid, 0)
subprocess.check_output([sys.executable, "-c", SRC, "kill", "stub"], env=env3)
assert not fakes_left("stubborn"), "a job that ignores the hangup outlived its closed session"
ok("closing a session ends a job that ignores the hangup")

for p in (a_pid, b_pid, c_pid, d_pid):
    os.kill(p, signal.SIGKILL)
for k in ("cx-a", "cx-b", "cl-a", "cat"):
    run("kill", k)
left = fakes_left()
assert not left, "closing sessions left agents running: %r" % left
ok("closing a session ends the agent running in it")
print("ALL PASS")
