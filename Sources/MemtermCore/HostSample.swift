import Foundation

/// FR-68/70 (Hosts spec, "Sampling" and "Agent attribution belongs to
/// Adapters"): one helper `sample` of a bound remote shell — bounded,
/// same-account process facts. Transient: arguments, environment values and
/// registry bytes are used for attribution and then dropped; only the
/// attribution result is journaled.
public struct HostSampleMember: Equatable, Sendable {
    public var pid: String
    public var start: String
    /// Process start in seconds since 1970, when the host could compute it.
    public var startEpoch: Int64?
    public var comm: String
    public var exe: String?
    public var cwd: String?
    /// A recognized agent entry point ("codex" / "claude"), decided on the
    /// host from the executable or node's own entry script; no argv text.
    public var entry: String?
    /// CODEX_HOME / CLAUDE_CONFIG_DIR of this process, when absolute.
    public var codexHome: String?
    public var claudeConfigDir: String?
    /// Open files that look like agent session files.
    public var files: [String]
    /// More session-shaped files were open than the helper reports.
    public var filesIncomplete: Bool
    /// Claude Code's per-pid registry as parsed ON THE HOST by a real JSON
    /// parser (only these fields cross the wire), and the file's mtime.
    public var registryPid: String?
    public var registrySession: String?
    public var registryMtime: Int64?

    public init(pid: String, start: String, startEpoch: Int64? = nil, comm: String, exe: String? = nil,
                cwd: String? = nil, entry: String? = nil, codexHome: String? = nil, claudeConfigDir: String? = nil,
                files: [String] = [], filesIncomplete: Bool = false, registryPid: String? = nil,
                registrySession: String? = nil, registryMtime: Int64? = nil) {
        self.pid = pid
        self.start = start
        self.startEpoch = startEpoch
        self.comm = comm
        self.exe = exe
        self.cwd = cwd
        self.entry = entry
        self.codexHome = codexHome
        self.claudeConfigDir = claudeConfigDir
        self.files = files
        self.filesIncomplete = filesIncomplete
        self.registryPid = registryPid
        self.registrySession = registrySession
        self.registryMtime = registryMtime
    }
}

public struct HostSample: Equatable, Sendable {
    public static let maxMembers = 32
    public static let maxFiles = 16

    public var shellTty: String?
    public var shellCwd: String?
    public var foregroundGroup: String?
    /// The shell's own group holds the terminal (observed idle prompt).
    public var idle: Bool
    /// The helper stopped at its member limit: no exact claim may be made.
    public var incomplete: Bool
    public var members: [HostSampleMember]

    public init(shellTty: String? = nil, shellCwd: String?, foregroundGroup: String?, idle: Bool = false,
                incomplete: Bool = false, members: [HostSampleMember]) {
        self.shellTty = shellTty
        self.shellCwd = shellCwd
        self.foregroundGroup = foregroundGroup
        self.idle = idle
        self.incomplete = incomplete
        self.members = members
    }

    /// Timestamps outside this range are refused (no year-2100+ claims,
    /// nothing negative), which also keeps all comparisons overflow-free.
    public static let maxEpoch: Int64 = 4_102_444_800

    private static let memberKeys: Set<String> = [
        "m_start", "m_epoch", "m_comm", "m_exe", "m_cwd", "m_entry", "m_codex_home", "m_claude_dir",
        "m_file", "m_incomplete", "m_reg_pid", "m_reg_session", "m_reg_mtime",
    ]
    private static let repeatableMemberKeys: Set<String> = ["m_file"]
    private static let singletonKeys: Set<String> = ["shell_tty", "shell_cwd", "fg_pgid", "idle", "incomplete"]

    static func positiveId(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 10 && s.first != "0" && s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    static func epoch(_ s: String) -> Int64? {
        guard !s.isEmpty, s.count <= 11, s.allSatisfy({ $0.isASCII && $0.isNumber }),
              let v = Int64(s), (0...maxEpoch).contains(v) else { return nil }
        return v
    }

    /// Strict: exactly one `verified` frame and it is the last; required
    /// identities present and well-formed (shell terminal, foreground group,
    /// member pid and start); singletons not repeated; documented values
    /// only; member/file/field bounds enforced here as well as on the host;
    /// unknown keys refused; idle and members are exclusive.
    public static func from(_ response: HostHelperResponse) throws -> HostSample {
        func bad(_ why: String) -> HostHelperError { .malformedResponse("sample: \(why)") }
        guard response.frames.filter({ $0.key == "verified" }).count == 1,
              response.frames.last?.key == "verified", response.frames.last?.text == "yes" else { throw bad("verified") }
        var sample = HostSample(shellCwd: nil, foregroundGroup: nil, members: [])
        var seenMembers = Set<String>()
        var seenSingletons = Set<String>()
        var seenMemberKeys = Set<String>()
        func finishMember() throws {
            guard let m = sample.members.last else { return }
            guard !m.start.isEmpty else { throw bad("member start") }
        }
        for frame in response.frames.dropLast() {
            guard frame.value.count <= HostRecord.maxPathBytes, let text = frame.text,
                  !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
                throw bad("field")
            }
            if singletonKeys.contains(frame.key) {
                guard seenSingletons.insert(frame.key).inserted else { throw bad("repeated \(frame.key)") }
            }
            switch frame.key {
            case "shell_tty":
                guard !text.isEmpty, text.count <= 32 else { throw bad("tty") }
                sample.shellTty = text
            case "shell_cwd":
                guard text.hasPrefix("/") else { throw bad("cwd") }
                sample.shellCwd = text
            case "fg_pgid":
                guard positiveId(text) else { throw bad("group") }
                sample.foregroundGroup = text
            case "idle":
                guard text == "yes" else { throw bad("idle") }
                sample.idle = true
            case "incomplete":
                guard text == "members" else { throw bad("incomplete") }
                sample.incomplete = true
            case "member":
                try finishMember()
                guard positiveId(text), seenMembers.insert(text).inserted, sample.members.count < maxMembers else {
                    throw bad("members")
                }
                sample.members.append(HostSampleMember(pid: text, start: "", comm: ""))
                seenMemberKeys = []
            default:
                guard memberKeys.contains(frame.key) else { throw bad("unknown key \(frame.key)") }
                guard !sample.members.isEmpty else { throw bad("orphan fact") }
                if !repeatableMemberKeys.contains(frame.key) {
                    guard seenMemberKeys.insert(frame.key).inserted else { throw bad("repeated \(frame.key)") }
                }
                let i = sample.members.count - 1
                switch frame.key {
                case "m_start":
                    guard !text.isEmpty, text.count <= 64 else { throw bad("start") }
                    sample.members[i].start = text
                case "m_epoch":
                    guard let v = epoch(text) else { throw bad("epoch") }
                    sample.members[i].startEpoch = v
                case "m_comm": sample.members[i].comm = text
                case "m_exe": sample.members[i].exe = text
                case "m_cwd":
                    guard text.hasPrefix("/") else { throw bad("cwd") }
                    sample.members[i].cwd = text
                case "m_entry":
                    guard text == "codex" || text == "claude" else { throw bad("entry") }
                    sample.members[i].entry = text
                case "m_codex_home":
                    guard text.hasPrefix("/") else { throw bad("codex home") }
                    sample.members[i].codexHome = text
                case "m_claude_dir":
                    guard text.hasPrefix("/") else { throw bad("claude dir") }
                    sample.members[i].claudeConfigDir = text
                case "m_file":
                    guard text.hasPrefix("/"), sample.members[i].files.count < maxFiles else { throw bad("files") }
                    sample.members[i].files.append(text)
                case "m_incomplete":
                    guard text == "files" else { throw bad("m_incomplete") }
                    sample.members[i].filesIncomplete = true
                case "m_reg_pid":
                    guard positiveId(text) else { throw bad("registry pid") }
                    sample.members[i].registryPid = text
                case "m_reg_session":
                    guard HostRecord.isUUID(text) else { throw bad("registry session") }
                    sample.members[i].registrySession = text
                case "m_reg_mtime":
                    guard let v = epoch(text) else { throw bad("registry mtime") }
                    sample.members[i].registryMtime = v
                default: break
                }
            }
        }
        try finishMember()
        guard sample.shellTty != nil, sample.foregroundGroup != nil else { throw bad("shell identity") }
        guard !(sample.idle && !sample.members.isEmpty) else { throw bad("idle with members") }
        guard sample.idle || !sample.members.isEmpty else { throw bad("no foreground") }
        return sample
    }
}

/// What a sample says about one remote pane, ready for a HostPaneSlot.
public struct RemoteAttribution: Equatable, Sendable {
    public var cwd: String?
    public var programName: String?
    public var agent: HostAgentRef?
    public var evidence: HostEvidence

    public init(cwd: String?, programName: String?, agent: HostAgentRef?, evidence: HostEvidence) {
        self.cwd = cwd
        self.programName = programName
        self.agent = agent
        self.evidence = evidence
    }
}
