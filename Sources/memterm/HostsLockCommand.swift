import Darwin

/// `memterm --hosts-lock <file> <command> [args…]`: an exclusive flock on
/// `file` taken without waiting, then exec of the command with that
/// descriptor still open (it is not close-on-exec), so whatever the command
/// becomes holds the lock until it and anything it hands the descriptor to
/// exit. Exit 75 if the lock is held elsewhere, 73 if the file can't be
/// opened, 64 for bad usage, 71 if the command can't be started. The same
/// contract as lockf(1), without a parent that could die holding it.
enum HostsLockCommand {
    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count >= 2 else { return 64 }
        let fd = open(arguments[0], O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return 73 }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return errno == EWOULDBLOCK ? 75 : 71
        }
        let command = Array(arguments.dropFirst())
        let argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        execv(command[0], argv)
        return 71
    }
}
