import Foundation

/// What a person types into Add Host: `user@host`, `user@host:port`, a whole
/// `ssh user@host` command, or an SSH config alias.
public struct HostEndpoint: Equatable, Sendable {
    public var user: String
    public var hostname: String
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
        var port = 22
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
        args += ["-p", String(enrollment.port)]
        return args
    }

    /// An interactive pane: opens the connection if there is none (and keeps
    /// it ten minutes after the last pane closes), otherwise joins it.
    public func paneArguments() -> [String] {
        common + ["-o", "ControlMaster=auto", "-o", "ControlPersist=600", "--", destination]
    }

    /// Copies stdin to the host's store and prints the file's path there.
    /// Only ever rides an existing connection: never prompts, never dials.
    public func uploadArguments(fileName: String) -> [String] {
        common + ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=/usr/bin/false",
                  "-T", "--", destination,
                  Self.uploadCommand(storeRoot: enrollment.storeRoot, fileName: fileName)]
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Run through `sh` whatever the login shell is (fish, csh). The file is
    /// private to the account and lands in `<store root>/pasted/`.
    public static func uploadCommand(storeRoot: String, fileName: String) -> String {
        let folder: String
        if storeRoot == "~" {
            folder = #""$HOME"/"# + quote("pasted")
        } else if storeRoot.hasPrefix("~/") {
            folder = #""$HOME"/"# + quote(String(storeRoot.dropFirst(2)) + "/pasted")
        } else {
            folder = quote(storeRoot + "/pasted")
        }
        let file = #""$d"/"# + quote(fileName)
        let script = "umask 077; d=\(folder); mkdir -p \"$d\" && cat > \(file) && printf \"%s\\n\" \(file)"
        return "sh -c " + quote(script)
    }
}
