import Darwin

/// This process's own pty masters, live children and zombie children, read
/// from the kernel (Codex review 2026-12-27: the closed-pane leak showed as
/// more /dev/ptmx descriptors and shell children than live panes). The
/// pty-release probe leg compares these against a baseline.
public struct ProcessCensus: Equatable, Sendable, CustomStringConvertible {
    public var ptyMasters: Int
    public var liveChildren: Int
    public var zombieChildren: Int

    public var description: String {
        "pty_masters=\(ptyMasters) live_children=\(liveChildren) zombies=\(zombieChildren)"
    }

    public static func take() -> ProcessCensus {
        let pid = getpid()
        var live = 0, zombies = 0
        for child in children(of: pid) {
            if isZombie(child) { zombies += 1 } else { live += 1 }
        }
        return ProcessCensus(ptyMasters: ptyMasterCount(of: pid), liveChildren: live, zombieChildren: zombies)
    }

    /// The zombie children's pids, for diagnostics.
    public static func zombieChildPids() -> [pid_t] {
        children(of: getpid()).filter(isZombie).sorted()
    }

    /// Open descriptors whose vnode is /dev/ptmx (each pty master), as lsof shows them.
    static func ptyMasterCount(of pid: pid_t) -> Int {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return 0 }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 32)
        let got = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return 0 }
        var count = 0
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize) == infoSize else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            if path == "/dev/ptmx" { count += 1 }
        }
        return count
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var buf = [pid_t](repeating: 0, count: 1024)
        let n = proc_listchildpids(pid, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        return n > 0 ? Array(buf.prefix(Int(n))) : []
    }

    static func isZombie(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return false }
        return info.kp_proc.p_stat == SZOMB
    }
}
