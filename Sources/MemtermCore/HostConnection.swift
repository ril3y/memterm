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
        directory + "/" + String(HostRecord.digest(of: Data(enrollmentId.utf8)).suffix(12))
    }

    public var destination: String { enrollment.sshAlias ?? enrollment.hostname }

    /// Shared by every use: the socket, and no forwarding or local commands.
    private var common: [String] {
        var args = ["-o", "ControlPath=\(controlPath)", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
                    "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no"]
        guard enrollment.sshAlias == nil else { return args }
        if !enrollment.user.isEmpty { args += ["-l", enrollment.user] }
        if enrollment.port > 0 { args += ["-p", String(enrollment.port)] }
        return args
    }

    /// An interactive pane: opens the connection if there is none (and keeps
    /// it ten minutes after the last pane closes), otherwise joins it.
    public func paneArguments() -> [String] {
        common + ["-o", "ControlMaster=auto", "-o", "ControlPersist=600", "--", destination]
    }

    /// What a Hosts pane runs: `sh` looping around `ssh` (Codex review
    /// 2026-12-07). A dropped link (ssh's own exit 255) keeps the pane and
    /// waits for Enter before reconnecting; any other exit ends it as a
    /// shell exit would. `waitFirst` (a pane restored at launch) waits for
    /// Enter before the first connection too. Nothing reconnects unasked.
    public func paneWrapperArguments(waitFirst: Bool, sshPath: String = "/usr/bin/ssh") -> [String] {
        let ssh = ([sshPath] + paneArguments()).map(Self.quote).joined(separator: " ")
        let label = Self.quote(enrollment.label)
        var script = ""
        if waitFirst {
            script += "printf '\\r\\n[memterm] Hosts tab for %s. Press Enter to connect, or close the tab.\\r\\n' \(label); "
            script += "read _ || exit 0; "
        }
        script += "while :; do \(ssh); s=$?; [ \"$s\" -ne 255 ] && exit \"$s\"; "
        script += "printf '\\r\\n[memterm] Disconnected from %s. Press Enter to reconnect, or close the tab.\\r\\n' \(label); "
        script += "read _ || exit 0; done"
        return ["-c", script]
    }

    /// Whether the shared connection is up (exit 0).
    public func checkArguments() -> [String] {
        common + ["-O", "check", "--", destination]
    }

    /// Opens the shared connection in the background without any prompt
    /// (works with keys; fails, rather than asks, for a password or an
    /// unknown host key).
    public func quietMasterArguments() -> [String] {
        common + ["-o", "ControlMaster=yes", "-o", "ControlPersist=600", "-o", "BatchMode=yes",
                  "-f", "-N", "--", destination]
    }

    /// Removes files this Mac just published (a multi-file paste that failed
    /// part-way leaves nothing behind). Only ever given paths the host
    /// itself returned for this paste.
    public static func cleanupScript(paths: [String]) -> String {
        "rm -f -- " + paths.map(quote).joined(separator: " ")
    }

    public func cleanupArguments(paths: [String]) -> [String] {
        common + ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=/usr/bin/false",
                  "-T", "--", destination, "sh -c " + Self.quote(Self.cleanupScript(paths: paths))]
    }

    /// Copies stdin to the host's store and prints the file's path there.
    /// Only ever rides an existing connection: never prompts, never dials.
    public func uploadArguments(fileName: String) -> [String] {
        common + ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=/usr/bin/false",
                  "-T", "--", destination,
                  Self.uploadCommand(storeRoot: enrollment.storeRoot, fileName: fileName)]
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
    public static func uploadCommand(storeRoot: String, fileName: String) -> String {
        "sh -c " + quote(uploadScript(storeRoot: storeRoot, fileName: fileName))
    }

    /// Writes stdin into `<store root>/pasted/<fileName>` (Codex reviews
    /// 2026-12-07). Only the store root and its `pasted` folder are ever
    /// created (one level each, never parents), and each must be a real
    /// directory owned by this account. The final name must not exist in
    /// any form. Bytes go to a staging file created exclusively; only a
    /// staging file this run created is ever removed. Publication is a hard
    /// link (never replaces), confirmed by inode. Prints the published path.
    public static func uploadScript(storeRoot: String, fileName: String) -> String {
        let root: String
        if storeRoot == "~" {
            root = #""$HOME""#
        } else if storeRoot.hasPrefix("~/") {
            root = #""$HOME"/"# + quote(String(storeRoot.dropFirst(2)))
        } else {
            root = quote(storeRoot)
        }
        let name = quote(fileName)
        let inode = #"ls -di "$1" 2>/dev/null | awk '{print $1}'"#
        return [
            "umask 077",
            "r=\(root); d=\"$r\"/pasted; f=\"$d\"/\(name); t=\"$d\"/.\(name).staging; u=$(id -u)",
            #"for p in "$r" "$d"; do [ -L "$p" ] && exit 3; [ -e "$p" ] || mkdir "$p" || exit 3; [ -d "$p" ] && [ ! -L "$p" ] || exit 3; [ "$(ls -ldn "$p" | awk '{print $3}')" = "$u" ] || exit 3; done"#,
            #"chmod 700 "$d" || exit 3"#,
            #"if [ -e "$f" ] || [ -L "$f" ]; then exit 6; fi"#,
            "ino() { \(inode); }",
            #"set -C; ( : > "$t" ) 2>/dev/null || exit 4"#,
            #"cat >> "$t" || { rm -f "$t"; exit 4; }"#,
            #"ln "$t" "$f" 2>/dev/null || { rm -f "$t"; exit 5; }"#,
            #"if [ -f "$f" ] && [ ! -L "$f" ] && [ "$(ino "$f")" = "$(ino "$t")" ]; then rm -f "$t"; printf '%s\n' "$f"; exit 0; fi"#,
            #"if [ -d "$f" ] && [ "$(ino "$f/${t##*/}")" = "$(ino "$t")" ]; then rm -f "$f/${t##*/}"; fi; rm -f "$t"; exit 5"#,
        ].joined(separator: "; ")
    }
}
