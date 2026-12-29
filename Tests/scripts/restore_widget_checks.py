# Restore All's in-shell widget (ShellIntegration, Codex review 2026-12-13),
# against a real interactive zsh on a pty. Run by ShellIntegrationZshTests
# with the installed integration folder as argv[1].
# The widget must run memterm's resume command only on an EMPTY line, and
# leave a prefilled or partly typed line untouched.
import faulthandler, os, pty, select, stat, sys, tempfile, time

# A stuck check prints where it is stuck and exits, instead of hanging the
# test run (the Swift side gives up at 90 s).
faulthandler.dump_traceback_later(60, exit=True)

integration = sys.argv[1]
root = tempfile.mkdtemp(prefix="mtrw")
home = os.path.join(root, "home"); hist = os.path.join(root, "hist"); bindir = os.path.join(home, "bin")
for d in (home, hist, bindir):
    os.makedirs(d)
with open(os.path.join(bindir, "claude"), "w") as f:
    f.write("#!/bin/sh\necho FAKE-CLAUDE-RAN \"$@\"\n")
os.chmod(os.path.join(bindir, "claude"), 0o755)
PANE = "PANE-RW"
PIPE = os.path.join(hist, PANE + ".restore")
RESUME = "claude --resume 11111111-2222-3333-4444-555555555555"


def spawn(zshrc):
    with open(os.path.join(home, ".zshrc"), "w") as f:
        f.write("path=($HOME/bin $path)\nPS1='%% '\n" + zshrc)
    env = {"HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color",
           "SHELL": "/bin/zsh", "LANG": "en_US.UTF-8", "ZDOTDIR": integration,
           "MEMTERM_PANE_ID": PANE, "MEMTERM_HIST_DIR": hist, "MEMTERM_USER_ZDOTDIR": home}
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(home)
        os.execve("/bin/zsh", ["-zsh", "-l", "-i"], env)
    FD[0] = fd
    return pid, fd


def read_until(fd, needle, timeout=10):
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
    raise AssertionError("did not see %r in %r" % (needle, buf[-600:]))


def drain(fd, seconds):
    buf = b""
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                buf += os.read(fd, 65536)
            except OSError:
                break
    return buf


MARK = b"\x1d"
HID = "4C1D3A5E-0000-4000-8000-000000000001"


def hand_off(cmd, folder=None, answer=True):
    # What memterm does: one write of "<folder>\n<command>\n" into the
    # shell's own pipe; when the shell reports "armed", the marker key.
    p_ = os.open(PIPE, os.O_WRONLY | os.O_NONBLOCK)
    os.write(p_, (HID + "\n" + (folder or os.path.realpath(home)) + "\n" + cmd + "\n").encode())
    os.close(p_)
    if not answer:
        return b""
    out = b""
    end = time.time() + 5
    while time.time() < end and b"restore=armed;id=" + HID.encode() not in out and b"restore=skipped;id=" + HID.encode() not in out:
        out += drain(FD[0], 0.1)
    if b"restore=armed;id=" + HID.encode() in out:
        os.write(FD[0], MARK)
    return out


FD = [None]


def stop(pid, fd):
    try:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
    except OSError:
        pass
    os.close(fd)


ok = lambda m: print("PASS", m, flush=True)

# 1. Empty line: the widget runs the command.
pid, fd = spawn("")
read_until(fd, b"\x1b]7502;restore-widget=1\x07")
read_until(fd, b"% ")
time.sleep(0.3)
hand_off(RESUME)
out = read_until(fd, b"FAKE-CLAUDE-RAN --resume 11111111-2222-3333-4444-555555555555")
assert b"restore=ran;id=" + HID.encode() in out, out
stop(pid, fd)
ok("an empty line runs the resume command")

# 2. A line prefilled by the person's own zle-line-init: nothing runs, the
# line survives untouched.
pid, fd = spawn("zle-line-init() { BUFFER='echo PREFILLED-$((40+2))'; CURSOR=$#BUFFER }\nzle -N zle-line-init\n")
read_until(fd, b"restore-widget=1")
read_until(fd, b"PREFILLED")
time.sleep(0.3)
out = hand_off(RESUME)
assert b"restore=skipped;id=" + HID.encode() in out, out
out += drain(fd, 1.0)
assert b"FAKE-CLAUDE-RAN" not in out and b"PREFILLED-42" not in out, out
os.write(fd, b"\r")  # the person's own Enter runs their own line
read_until(fd, b"PREFILLED-42")
stop(pid, fd)
ok("a prefilled line is left as it was and nothing runs")

# 3. A partly typed line: nothing runs.
pid, fd = spawn("")
read_until(fd, b"restore-widget=1")
read_until(fd, b"% ")
os.write(fd, b"echo TYPED-")
read_until(fd, b"TYPED-")
out = hand_off(RESUME)
assert b"restore=skipped;id=" + HID.encode() in out, out
out += drain(fd, 1.0)
assert b"FAKE-CLAUDE-RAN" not in out, out
os.write(fd, b"$((6*7))\r")
read_until(fd, b"TYPED-42")
stop(pid, fd)
ok("a partly typed line is left as it was")

# 4. Anything but a plain agent resume is refused even on an empty line.
pid, fd = spawn("")
read_until(fd, b"restore-widget=1")
read_until(fd, b"% ")
time.sleep(0.3)
out = hand_off("claude --resume x; touch " + os.path.join(root, "pwned"))
assert b"restore=skipped;id=" + HID.encode() in out, out
drain(fd, 0.5)
assert not os.path.exists(os.path.join(root, "pwned"))
stop(pid, fd)
ok("only a plain agent resume command is accepted")

# 5. A startup hook moved the shell to another folder: nothing runs.
other = os.path.realpath(tempfile.mkdtemp(prefix="mtrwo"))
pid, fd = spawn("cd %s\n" % other)
read_until(fd, b"restore-widget=1")
read_until(fd, b"% ")
time.sleep(0.3)
out = hand_off(RESUME)
assert b"restore=skipped;id=" + HID.encode() in out, out
out += drain(fd, 1.0)
assert b"FAKE-CLAUDE-RAN" not in out, out
hand_off(RESUME, folder=other)  # the folder it really is in: runs
read_until(fd, b"FAKE-CLAUDE-RAN")
stop(pid, fd)
ok("a shell in another folder than the offer's runs nothing")

# 6. The person's own binding on the marker byte (in the active keymap) never
# runs: the marker only arrives while a break is pending.
pid, fd = spawn("u() { BUFFER='echo USER-SHORTCUT-RAN'; zle accept-line }\nzle -N u\nbindkey '^]' u\nbindkey -M viins '^]' u\nbindkey -M vicmd '^]' u\n")
read_until(fd, b"restore-widget=1")
read_until(fd, b"% ")
time.sleep(0.3)
hand_off(RESUME)
out = read_until(fd, b"FAKE-CLAUDE-RAN")
assert b"USER-SHORTCUT-RAN" not in out, out
stop(pid, fd)
ok("a person's own key binding is never triggered")

# 8. The person's key arrives instead of the marker (they typed at that
# instant): it is kept as typed, and nothing runs.
pid, fd = spawn("")
read_until(fd, b"restore-widget=1")
read_until(fd, b"% ")
time.sleep(0.3)
out = hand_off(RESUME, answer=False)
out += read_until(fd, b"restore=armed;id=" + HID.encode())
os.write(fd, b"echo TYPED-$((6*7))\r")
out += read_until(fd, b"TYPED-42")
out += drain(fd, 1.0)
assert b"restore=skipped;id=" + HID.encode() in out and b"FAKE-CLAUDE-RAN" not in out, out
stop(pid, fd)
ok("keys typed before the marker cancel the restore and are kept")

# 7. A nested zsh in the pane leaves the pipe to the pane's own shell.
pid, fd = spawn("")
read_until(fd, b"restore-widget=1")
read_until(fd, b"% ")
os.write(fd, b"zsh -i\r")
time.sleep(1.5)
out = drain(fd, 0.5)
assert b"restore-widget=1" not in out, out
assert stat.S_ISFIFO(os.stat(PIPE).st_mode)
os.write(fd, b"exit\r")
read_until(fd, b"% ")
time.sleep(0.3)
hand_off(RESUME)
read_until(fd, b"FAKE-CLAUDE-RAN")
stop(pid, fd)
ok("a nested zsh doesn't take over the pipe")
print("ALL PASS")
