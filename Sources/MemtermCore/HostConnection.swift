import Foundation

/// What a person types into Add Host: `user@host`, `user@host:port`, a whole
/// `ssh user@host` command, or an SSH config alias.
public struct HostEndpoint: Equatable, Sendable {
    public var user: String
    public var hostname: String
    /// 0 when not given: ssh and the person's SSH config decide.
    public var port: Int
    /// Set when the input was a bare alias, resolved by the user's SSH config.
    public var alias: String?

    public init(user: String, hostname: String, port: Int, alias: String?) {
        self.user = user
        self.hostname = hostname
        self.port = port
        self.alias = alias
    }

    private static let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    private static func isName(_ text: Substring) -> Bool {
        !text.isEmpty && !text.hasPrefix("-") && text.allSatisfy(allowed.contains)
    }

    public static func parse(_ input: String) -> HostEndpoint? {
        var text = Substring(input.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("ssh ") { text = text.dropFirst(4).drop(while: { $0 == " " }) }
        var user: Substring = ""
        if let at = text.firstIndex(of: "@") {
            user = text[..<at]
            text = text[text.index(after: at)...]
            guard isName(user) else { return nil }
        }
        var port = 0
        var hasPort = false
        if let colon = text.lastIndex(of: ":") {
            guard let value = Int(text[text.index(after: colon)...]), (1...65_535).contains(value) else { return nil }
            port = value
            hasPort = true
            text = text[..<colon]
        }
        guard isName(text) else { return nil }
        let isAlias = user.isEmpty && !hasPort
        return HostEndpoint(user: String(user), hostname: String(text), port: port,
                            alias: isAlias ? String(text) : nil)
    }
}

extension HostEndpoint {
    /// The destination of a plain interactive `ssh [-p port] [-l user]
    /// [user@]host`, read from its argv; nil for anything else (other
    /// options, a remote command, forwarding), which offers no Hosts tab.
    public static func fromSSHArgv(_ argv: [String]) -> HostEndpoint? {
        guard let first = argv.first, (first as NSString).lastPathComponent == "ssh" else { return nil }
        var port: Int?
        var user: String?
        var destination: String?
        var index = 1
        func value(_ flag: String) -> String? {
            let arg = argv[index]
            if arg == flag {
                index += 1
                return index < argv.count ? argv[index] : nil
            }
            return String(arg.dropFirst(flag.count))
        }
        while index < argv.count {
            let arg = argv[index]
            if arg.hasPrefix("-p") {
                guard port == nil, let text = value("-p"), let number = Int(text), (1...65_535).contains(number) else { return nil }
                port = number
            } else if arg.hasPrefix("-l") {
                guard user == nil, let text = value("-l"), !text.isEmpty else { return nil }
                user = text
            } else if arg.hasPrefix("-") || destination != nil {
                return nil
            } else {
                destination = arg
            }
            index += 1
        }
        guard let destination, !destination.contains(":"),
              var endpoint = parse(destination) else { return nil }
        if let user {
            guard endpoint.user.isEmpty, parse("\(user)@x") != nil else { return nil }
            endpoint.user = user
        }
        if let port { endpoint.port = port }
        if user != nil || port != nil { endpoint.alias = nil }
        return endpoint
    }
}

extension HostEndpoint {
    /// What the sidebar calls this host (matches Add Host's naming).
    public var label: String {
        alias ?? (user.isEmpty ? hostname : "\(user)@\(hostname)") + (port == 0 ? "" : ":\(port)")
    }

    /// Whether a saved host is this one. Host names and aliases compare
    /// without case (ssh lowercases them); user names compare exactly.
    public func isSameHost(user: String, hostname: String, port: Int, alias: String?) -> Bool {
        self.user == user && self.hostname.lowercased() == hostname.lowercased() && self.port == port
            && self.alias?.lowercased() == alias?.lowercased()
    }

    /// The distinct hosts a set of saved plain-ssh argvs point at, in first
    /// seen order; argvs that aren't a plain interactive ssh are skipped.
    public static func uniqueSSHDestinations(_ argvs: [[String]]) -> [HostEndpoint] {
        var result: [HostEndpoint] = []
        for argv in argvs {
            guard let endpoint = fromSSHArgv(argv),
                  !result.contains(where: { endpoint.isSameHost(user: $0.user, hostname: $0.hostname, port: $0.port, alias: $0.alias) })
            else { continue }
            result.append(endpoint)
        }
        return result
    }
}

/// One enrolled host's memterm-owned SSH connection (Hosts spec
/// 2026-12-04, "Connection and pane identity"): an OpenSSH control socket in
/// a private local folder that every pane on the host and every helper job
/// shares. The first pane authenticates in its own terminal, so passwords
/// and second factors work; later panes and jobs reuse that login.
public struct HostConnection: Equatable, Sendable {
    public let enrollment: HostEnrollmentRow
    public let controlPath: String

    public init(enrollment: HostEnrollmentRow, controlPath: String) {
        self.enrollment = enrollment
        self.controlPath = controlPath
    }

    /// Short and per host: a Unix socket path must fit in 104 bytes.
    public static func controlPath(directory: String, enrollmentId: String) -> String {
        directory + "/" + String(HostRecord.digest(of: Data(enrollmentId.utf8)).suffix(10))
    }

    public var destination: String { enrollment.sshAlias ?? enrollment.hostname }

    /// One actual master connection (Codex helper review): a fresh socket
    /// path per login, `<controlPath>-<id>`, published with its id in the
    /// selector file. Helper jobs, uploads and checks take one generation
    /// and use exactly that socket for their whole life, never a newer one.
    public struct Generation: Equatable, Sendable {
        public let id: String
        public let path: String
    }

    public var selectorPath: String { controlPath + ".sel" }

    /// A generation id: exactly 16 lowercase hex digits (8 random bytes).
    public static func isGenerationId(_ id: String) -> Bool {
        id.count == 16 && id.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    /// The socket path for a generation id.
    public func generation(_ id: String) -> Generation? {
        Self.isGenerationId(id) ? Generation(id: id, path: controlPath + "-" + id) : nil
    }

    /// The generation the selector names now: its one line is the id
    /// (the path is always derived, so the format never depends on it).
    public func currentGeneration() -> Generation? {
        // A regular file (not a symlink) of exactly 17 bytes: the id and its
        // line break, read with a bound (the shell checks the same).
        var info = stat()
        guard lstat(selectorPath, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == 17 else { return nil }
        let fd = open(selectorPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 18)
        guard read(fd, &bytes, 18) == 17, bytes[16] == UInt8(ascii: "\n") else { return nil }
        return generation(String(decoding: bytes[0..<16], as: UTF8.self))
    }

    /// The shell side of generations (the wrapper and its tests use it):
    /// the same selector grammar as `currentGeneration`.
    public static func generationShellFunctions(controlPath: String) -> String {
        [
            "b=\(quote(controlPath)); sel=\"$b.sel\"",
            #"isgen() { case "$1" in ????????????????) ;; *) return 1;; esac; case "$1" in *[!0-9a-f]*) return 1;; esac; }"#,
            #"curgen() { g=; p=; [ -f "$sel" ] && [ ! -L "$sel" ] && [ "$(wc -c < "$sel" | tr -d ' ')" = 17 ] && IFS= read -r g < "$sel" || g=; isgen "$g" && p="$b-$g" || g=; }"#,
            #"newgen() { g=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n'); isgen "$g" || return 1; p="$b-$g"; [ -e "$p" ] && return 1; { [ -d "$sel" ] || [ -L "$sel" ]; } && return 1; printf '%s\n' "$g" > "$sel.$$" && mv -f "$sel.$$" "$sel" || { rm -f "$sel.$$"; return 1; }; }"#,
        ].joined(separator: "; ")
    }

    /// The longest socket name OpenSSH may use for a generation: the path,
    /// plus the temporary name it binds first (".XXXXXXXXXXXXXXXX").
    public var longestSocketPath: Int { controlPath.utf8.count + 1 + 16 + 17 }

    /// Shared by every use: no forwarding or local commands (the socket is
    /// added per generation).
    private var base: [String] {
        var args = ["-o", "ForwardAgent=no", "-o", "ForwardX11=no",
                    "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no"]
        guard enrollment.sshAlias == nil else { return args }
        if !enrollment.user.isEmpty { args += ["-l", enrollment.user] }
        if enrollment.port > 0 { args += ["-p", String(enrollment.port)] }
        return args
    }

    private func common(_ generation: Generation) -> [String] {
        ["-o", "ControlPath=\(generation.path)"] + base
    }

    /// An interactive pane on one generation: opens it if there is no
    /// master there (kept ten minutes after the last pane), else joins it.
    public func paneArguments(_ generation: Generation) -> [String] {
        common(generation) + ["-o", "ControlMaster=auto", "-o", "ControlPersist=600", "--", destination]
    }

    /// A joining pane's ssh: rides that generation only. It never prompts and
    /// never dials a connection of its own.
    public func followerArguments(_ generation: Generation) -> [String] {
        common(generation) + ["-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false", "--", destination]
    }

    public enum WakeMode: String { case leader, follower }

    /// What a Hosts pane runs: local `sh` looping around `ssh` (Codex reviews
    /// 2026-12-07). A dropped link (ssh's own exit 255) waits instead of
    /// closing; any other exit ends the pane. `waitFirst` (a pane restored
    /// at launch) waits before the first connection too. While waiting it
    /// publishes a fresh attempt id in `wakeDirectory/attempt` and connects on
    /// the person's Return (as the one who logs in) or on a one-use wake
    /// request for exactly that attempt (`requestWake`), which says whether
    /// it logs in or joins. Nothing is ever typed into the terminal to wake it.
    /// `remoteCommand` (the session keeper's attach, HostHolder): what the
    /// pane runs on the host instead of a bare login shell, on a terminal
    /// (`-t`). The connection check never carries it.
    public func paneWrapperArguments(waitFirst: Bool, wakeDirectory: String,
                                     sshPath: String = "/usr/bin/ssh", lockCommand: [String],
                                     remoteCommand: String? = nil) -> [String] {
        // The socket is chosen per attempt: "$p" is the generation in use.
        let ssh = ([sshPath] + base).map(Self.quote).joined(separator: " ") + #" -o "ControlPath=$p""#
        let dest = "-- " + Self.quote(destination)
        let check = "\(ssh) -O check \(dest) >/dev/null 2>&1"
        let session = remoteCommand.map { "-t " + dest + " " + Self.quote($0) } ?? dest
        // Only a freshly made generation ever dials (ControlMaster=yes on a
        // path nothing has used); joining is always mux-only.
        let leader = "\(ssh) -o ControlMaster=yes -o ControlPersist=600 \(session)"
        let follower = "\(ssh) -o ControlMaster=no -o ProxyCommand=/usr/bin/false \(session)"
        let electedBody = [
            // Nothing happens before the supervisor's "go" on descriptor 3
            // (sent only once this attempt is recorded); end of file: stop.
            #"IFS= read -r go <&3 && [ "$go" = go ] || exit 70; exec 3<&-"#,
            Self.generationShellFunctions(controlPath: controlPath),
            "answers() { [ -n \"$p\" ] && \(check); }",
            // "join <id>": the exact generation that answered.
            #"curgen; if answers; then echo "join $g" > "$M"; exit 0; fi"#,
            #"if ! newgen; then echo fail > "$M"; exit 0; fi"#,
            // The supervisor (memterm --hosts-lock) holds the lock until this
            // login exits; ssh needn't keep any descriptor.
            #"echo dial > "$M"; exec \#(leader)"#,
        ].joined(separator: "; ")
        let connect = #"'\r\n[memterm] Hosts tab for %s. Press Enter to connect, or close the tab.\r\n'"#
        let reconnect = #"'\r\n[memterm] Disconnected from %s. Press Enter to reconnect, or close the tab.\r\n'"#
        let script = [
            "d=\(Self.quote(wakeDirectory)); label=\(Self.quote(enrollment.label)); mode=leader",
            // Generations: the selector's one line is a 16-hex-digit id; the
            // socket is "$b-<id>". A new one is reserved (its path unused)
            // and published atomically, or the attempt is abandoned.
            Self.generationShellFunctions(controlPath: controlPath),
            "lk=\"$b.lock\"; answers() { [ -n \"$p\" ] && \(check); }",
            // One login at a time per host, across every pane: `lockCommand`
            // (memterm --hosts-lock) supervises the elected attempt, holding a
            // kernel flock until it exits and recording it so a successor
            // never dials beside a login whose supervisor died. The elected body
            // says what it did in a marker before any ssh runs: "join" (a
            // generation answered), "fail" (couldn't publish one) or "dial".
            "elect=\(Self.quote(electedBody))",
            #"leaderturn() { w=; while :; do M="$b.elect.$$"; rm -f "$M"; "#
                + #"M="$M" \#(lockCommand.map(Self.quote).joined(separator: " ")) "$lk" /bin/sh -c "$elect"; r=$?; m=; [ -f "$M" ] && m=$(cat "$M"); rm -f "$M"; "#
                // 75: another login holds the lock; 76: an earlier login is
                // still running without its supervisor. Either way: wait or join.
                + #"if [ -z "$m" ] && { [ "$r" -eq 75 ] || [ "$r" -eq 76 ]; }; then curgen; if answers; then m="join $g"; else "#
                // While waiting (HostLoginWait): mark this pane blocked, show
                // the line memterm writes about who holds the login (control
                // bytes dropped), turn Enter into a "goto" request for
                // memterm, and stop if the tab closes (end of input returns
                // within the same second; a timeout never does).
                + #"[ -n "$w" ] || { w=1; hv=; { : > "$d/blocked"; } 2>/dev/null; printf '\r\n[memterm] Waiting for the %s login in another tab...\r\n' "$label"; }; "#
                + #"h=; [ -f "$d/holder" ] && [ ! -L "$d/holder" ] && h=$(head -c 300 "$d/holder" | tr -d '\000-\037\177'); "#
                + #"if [ -n "$h" ] && [ "$h" != "$hv" ]; then hv=$h; printf '[memterm] Waiting for the %s login %s\r\n' "$label" "$h"; fi; "#
                + #"t=$SECONDS; if read -t 1 _; then { : > "$d/goto"; } 2>/dev/null; elif [ "$SECONDS" -eq "$t" ]; then rm -f "$d/blocked" "$d/holder" "$d/goto"; exit 0; fi; continue; fi; fi; "#
                + #"[ -n "$w" ] && rm -f "$d/blocked" "$d/holder" "$d/goto"; w=; "#
                // Join exactly the generation that answered (re-derived from
                // its id, never whatever the caller had in p).
                + #"case "$m" in "join "*) g=${m#join }; if isgen "$g"; then p="$b-$g"; \#(follower); s=$?; else s=255; fi;; fail) s=255;; dial) s=$r;; "#
                + #"*) printf '\r\n[memterm] Could not take the login lock for %s.\r\n' "$label"; s=255;; esac; return; done; }"#,
            #"waitturn() { rm -f "$d"/wake.* 2>/dev/null; a=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n'); "#
                + #"printf '%s\n' "$a" > "$d/.attempt" && mv -f "$d/.attempt" "$d/attempt"; printf "$1" "$label"; mode=; "#
                // Only a complete request naming one of the two roles counts;
                // anything else is removed and the wait goes on.
                + #"while [ -z "$mode" ]; do if [ -f "$d/wake.$a" ]; then r=$(cat "$d/wake.$a"); rm -f "$d/wake.$a"; case "$r" in leader|follower) mode=$r; break;; esac; fi; "#
                // read -t returns 1 for both a timeout and end of input here;
                // only end of input returns within the same second.
                + #"t=$SECONDS; read -t 1 _; s=$?; if [ $s -eq 0 ]; then mode=leader; elif [ "$SECONDS" -eq "$t" ]; then rm -f "$d/attempt"; exit 0; fi; done; "#
                + #"rm -f "$d/attempt"; }"#,
            waitFirst ? "waitturn \(connect)" : ":",
            // A leader joins the current generation if its master still
            // answers (a new tab never forces a second login), otherwise
            // starts a new one. A follower only ever joins the current one.
            // A follower joins the current generation (none: back to waiting).
            // A leader takes the lock: if a generation answers by then it
            // joins it; otherwise it makes a new one and logs in (a failed
            // publication abandons the attempt).
            "while :; do if [ \"$mode\" = follower ]; then curgen; if [ -n \"$p\" ]; then \(follower); s=$?; else s=255; fi; "
                + "else leaderturn; fi; "
                + "[ \"$s\" -ne 255 ] && exit \"$s\"; waitturn \(reconnect); done",
        ].joined(separator: "; ")
        return ["-c", script]
    }

    /// Wakes a waiting Hosts pane: creates `wake.<attempt>` exclusively.
    /// Returns false if that request already exists (one use). A request for
    /// any attempt but the one the pane is waiting on does nothing there.
    public static func requestWake(directory: String, attempt: String, mode: WakeMode) -> Bool {
        guard !attempt.isEmpty, attempt.count <= 64,
              attempt.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "-" || $0.isLetter) }) else { return false }
        // Written in full under a private name, then linked into place in
        // one step (link never replaces): the wrapper never sees half of it.
        let path = directory + "/wake." + attempt
        let staging = directory + "/.wake." + attempt + "." + UUID().uuidString
        let fd = open(staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let bytes = Array(mode.rawValue.utf8)
        let wrote = write(fd, bytes, bytes.count) == bytes.count && fsync(fd) == 0
        close(fd)
        defer { unlink(staging) }
        return wrote && link(staging, path) == 0
    }

    /// The attempt a waiting pane published (nil when it isn't waiting).
    public static func waitingAttempt(directory: String) -> String? {
        guard let text = try? String(contentsOfFile: directory + "/attempt", encoding: .utf8) else { return nil }
        let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    /// Whether that generation's master is up (exit 0).
    public func checkArguments(_ generation: Generation) -> [String] {
        common(generation) + ["-O", "check", "--", destination]
    }


    /// Runs the shipped helper in place on the host (read-only operations;
    /// nothing is installed): the login shell runs `sh -c <helper>`, and the
    /// request arrives on stdin.
    public static func inlineHelperCommand() -> String {
        "sh -c " + quote(HostHelperScript.source) + " memterm-helper"
    }

    public func inlineHelperArguments(_ generation: Generation) -> [String] {
        common(generation) + ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=/usr/bin/false",
                  "-T", "--", destination, Self.inlineHelperCommand()]
    }

    /// One session keeper request (HostHolder list/kill) on that
    /// generation: never prompts, never dials.
    public func holderArguments(_ generation: Generation, command: String) -> [String] {
        common(generation) + ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=/usr/bin/false",
                  "-T", "--", destination, command]
    }

    /// Copies stdin to the host's store and prints the file's path there.
    /// Only ever rides an existing connection: never prompts, never dials.
    public func uploadArguments(fileName: String, size: Int, generation: Generation) -> [String] {
        common(generation) + ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=/usr/bin/false",
                  "-T", "--", destination,
                  Self.uploadCommand(storeRoot: enrollment.storeRoot, fileName: fileName, size: size)]
    }

    /// The upload's reply: exactly one absolute, control-free path and its
    /// line break, or nil.
    public static func parseUploadReply(_ data: Data, expectedName: String? = nil) -> String? {
        guard data.count <= 4096, let text = String(data: data, encoding: .utf8), text.hasSuffix("\n") else { return nil }
        let path = String(text.dropLast())
        guard path.hasPrefix("/"), !path.contains("\n"), ImagePaste.isSafePath(path) else { return nil }
        if let expectedName, (path as NSString).lastPathComponent != expectedName || path.hasSuffix("/") { return nil }
        return path
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Run through `sh` whatever the login shell is (fish, csh).
    public static func uploadCommand(storeRoot: String, fileName: String, size: Int) -> String {
        "sh -c " + quote(uploadScript(storeRoot: storeRoot, fileName: fileName, size: size))
    }

    /// Writes stdin into `<store root>/pasted/<fileName>` (Codex reviews
    /// 2026-12-07). The store root must sit under the account's home
    /// (`~/…`); every folder from home down, and `pasted`, is created one
    /// level at a time and must be a real directory owned by this account
    /// (other roots are refused until the helper can check them). The final
    /// name must not exist in any form. Bytes go to a staging file created
    /// exclusively and are published only if exactly `size` bytes arrived;
    /// only a staging file this run created is ever removed. Publication is a
    /// hard link (never replaces), confirmed by inode. Prints the path.
    public static func uploadScript(storeRoot: String, fileName: String, size: Int) -> String {
        let components = storeRoot == "~" ? [] : storeRoot.hasPrefix("~/")
            ? storeRoot.dropFirst(2).split(separator: "/").map(String.init) : nil
        guard let components, !components.contains(where: { $0 == ".." || $0 == "." }) else { return "exit 3" }
        let name = quote(fileName)
        let inode = #"ls -di "$1" 2>/dev/null | awk '{print $1}'"#
        let folders = (components + ["pasted"]).map(quote).joined(separator: " ")
        return [
            "umask 077",
            "u=$(id -u); p=\"$HOME\"",
            "for c in \(folders); do p=\"$p/$c\"; [ -L \"$p\" ] && exit 3; [ -e \"$p\" ] || mkdir \"$p\" || exit 3; [ -d \"$p\" ] && [ ! -L \"$p\" ] || exit 3; [ \"$(ls -ldn \"$p\" | awk '{print $3}')\" = \"$u\" ] || exit 3; done",
            "d=\"$p\"; f=\"$d\"/\(name); t=\"$d\"/.\(name).staging",
            #"chmod 700 "$d" || exit 3"#,
            #"if [ -e "$f" ] || [ -L "$f" ]; then exit 6; fi"#,
            "ino() { \(inode); }",
            #"set -C; ( : > "$t" ) 2>/dev/null || exit 4"#,
            #"cat >> "$t" || { rm -f "$t"; exit 4; }"#,
            "[ \"$(wc -c < \"$t\" | tr -d ' ')\" = \"\(size)\" ] || { rm -f \"$t\"; exit 7; }",
            #"ln "$t" "$f" 2>/dev/null || { rm -f "$t"; exit 5; }"#,
            #"if [ -f "$f" ] && [ ! -L "$f" ] && [ "$(ino "$f")" = "$(ino "$t")" ]; then rm -f "$t"; printf '%s\n' "$f"; exit 0; fi"#,
            #"if [ -d "$f" ] && [ "$(ino "$f/${t##*/}")" = "$(ino "$t")" ]; then rm -f "$f/${t##*/}"; fi; rm -f "$t"; exit 5"#,
        ].joined(separator: "; ")
    }
}
