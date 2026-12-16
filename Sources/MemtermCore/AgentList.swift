import Foundation

/// One agent pane as the Agents list shows it (founder ask 2026-11-29,
/// herdr-style: every agent across workspaces, its state, click to jump).
public struct AgentListEntry: Equatable, Sendable {
    public let paneId: String
    public let kind: AgentKind
    public let badge: AgentBadge
    public let label: String
    public let workspaceName: String
    public let workspaceOrder: Int
    public let tabOrder: Int
    /// The host the agent runs on (a Hosts tab's label or an ssh tab's
    /// destination); nil on this Mac.
    public let host: String?

    public init(paneId: String, kind: AgentKind, badge: AgentBadge, label: String,
                workspaceName: String, workspaceOrder: Int, tabOrder: Int, host: String? = nil) {
        self.paneId = paneId
        self.kind = kind
        self.badge = badge
        self.label = label
        self.workspaceName = workspaceName
        self.workspaceOrder = workspaceOrder
        self.tabOrder = tabOrder
        self.host = host
    }
}

public enum AgentList {
    /// What was last shown: the entries and whether agent status was on (the
    /// empty menu's text depends on it), so a toggle with no agents still
    /// republishes.
    public struct Published: Equatable, Sendable {
        public let entries: [AgentListEntry]
        public let statusOn: Bool
        /// FR-66: the menu's Pause / New Tab items depend on it.
        public let messagingOn: Bool
        public init(entries: [AgentListEntry], statusOn: Bool, messagingOn: Bool = false) {
            self.entries = entries
            self.statusOn = statusOn
            self.messagingOn = messagingOn
        }
    }

    public static func emptyMenuTitle(statusOn: Bool) -> String {
        statusOn ? "No agents running" : "Agent status is off (Settings)"
    }

    /// Needs you (blocked), then finished, then working, then idle; within a
    /// state, workspace order then tab order.
    public static func ordered(_ entries: [AgentListEntry]) -> [AgentListEntry] {
        entries.sorted { a, b in
            if a.badge != b.badge { return a.badge > b.badge }
            if a.workspaceOrder != b.workspaceOrder { return a.workspaceOrder < b.workspaceOrder }
            if a.tabOrder != b.tabOrder { return a.tabOrder < b.tabOrder }
            return a.paneId < b.paneId
        }
    }

    public static func stateLabel(_ badge: AgentBadge) -> String {
        switch badge {
        case .blocked: return "needs you"
        case .done: return "done"
        case .working: return "working"
        case .none: return "idle"
        }
    }

    /// Founder report 2026-12-16 ("memterm is lagging"): the list's label
    /// for a tab title. Claude Code ("✳ topic" idle, a braille or ◐◑◒◓
    /// spinner while working) and Codex (a braille spinner word) animate
    /// their titles, which made the list change, and be rebuilt, every
    /// second. Standalone spinner and status glyphs are dropped; the state
    /// dot already shows what they say.
    public static func listLabel(_ title: String) -> String {
        func isGlyph(_ word: Substring) -> Bool {
            guard word.unicodeScalars.count == 1, let scalar = word.unicodeScalars.first else { return false }
            return (0x2800...0x28FF).contains(scalar.value) || (0x25D0...0x25D3).contains(scalar.value)
                || scalar.value == 0x2733
        }
        let words = title.split(separator: " ", omittingEmptySubsequences: false)
        guard words.contains(where: isGlyph) else { return title }
        return words.filter { !isGlyph($0) }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Window ▸ Agents item title.
    public static func menuTitle(_ entry: AgentListEntry) -> String {
        "\(entry.kind.rawValue) — \(entry.label) (\(entry.workspaceName)) · \(stateLabel(entry.badge))"
    }
}

/// Spec 2026-12-14 (agents by host): what the sidebar list shows. Shared by
/// every window and saved in the state database.
public struct AgentListViewState: Equatable, Codable, Sendable {
    public enum Mode: String, Codable, Sendable { case hosts, all }
    /// The key `openHosts` uses for this Mac (whose host is nil).
    public static let thisMacKey = ""
    public var sectionOpen: Bool
    public var mode: Mode
    public var openHosts: Set<String>
    public init(sectionOpen: Bool = false, mode: Mode = .hosts, openHosts: Set<String> = []) {
        self.sectionOpen = sectionOpen
        self.mode = mode
        self.openHosts = openHosts
    }
    public static func key(_ host: String?) -> String { host ?? thisMacKey }
    /// Saved form (sorted keys and hosts: an unchanged state saves the same string).
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let saved = Saved(sectionOpen: sectionOpen, mode: mode, openHosts: openHosts.sorted())
        return (try? encoder.encode(saved)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
    /// Anything unreadable is the default: folded, Hosts, nothing open.
    public init(json: String?) {
        guard let json, let data = json.data(using: .utf8),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { self.init(); return }
        self.init(sectionOpen: saved.sectionOpen, mode: saved.mode, openHosts: Set(saved.openHosts))
    }
    private struct Saved: Codable {
        var sectionOpen: Bool
        var mode: Mode
        var openHosts: [String]
    }
}

public enum AgentListRow: Equatable, Sendable {
    case header(open: Bool, count: Int, needsYou: Int)
    case modeSwitch(AgentListViewState.Mode)
    /// `name` nil is this Mac.
    case host(name: String?, open: Bool, count: Int, needsYou: Int)
    /// `showHost`: the All mode names each agent's host at the right.
    case agent(AgentListEntry, showHost: Bool)
}

extension AgentList {
    public static func hostTitle(_ host: String?) -> String { host ?? "This Mac" }

    /// Entries per host: this Mac first, then hosts by name (case-insensitive),
    /// so rows keep their places as states change. Within a host, the order
    /// given (needs you first when the input is `ordered`).
    public static func byHost(_ entries: [AgentListEntry]) -> [(host: String?, entries: [AgentListEntry])] {
        var groups: [String: [AgentListEntry]] = [:]
        var names: [String: String] = [:]
        for entry in entries {
            let key = AgentListViewState.key(entry.host)
            groups[key, default: []].append(entry)
            if let host = entry.host { names[key] = host }
        }
        let keys = groups.keys.sorted { a, b in
            if a == AgentListViewState.thisMacKey { return b != AgentListViewState.thisMacKey }
            if b == AgentListViewState.thisMacKey { return false }
            let order = a.localizedCaseInsensitiveCompare(b)
            return order == .orderedSame ? a < b : order == .orderedAscending
        }
        return keys.map { (host: names[$0], entries: groups[$0] ?? []) }
    }

    /// The sidebar rows for `entries` (already `ordered`) in `state`.
    public static func rows(_ entries: [AgentListEntry], state: AgentListViewState) -> [AgentListRow] {
        guard !entries.isEmpty else { return [] }
        func needsYou(_ list: [AgentListEntry]) -> Int { list.filter { $0.badge == .blocked }.count }
        var rows: [AgentListRow] = [.header(open: state.sectionOpen, count: entries.count,
                                            needsYou: needsYou(entries))]
        guard state.sectionOpen else { return rows }
        rows.append(.modeSwitch(state.mode))
        switch state.mode {
        case .all:
            rows += entries.map { .agent($0, showHost: true) }
        case .hosts:
            for group in byHost(entries) {
                let open = state.openHosts.contains(AgentListViewState.key(group.host))
                rows.append(.host(name: group.host, open: open, count: group.entries.count,
                                  needsYou: needsYou(group.entries)))
                if open { rows += group.entries.map { .agent($0, showHost: false) } }
            }
        }
        return rows
    }
}

extension AgentList {
    /// The label for an ssh pane whose destination can't be read.
    public static let unknownRemoteHost = "Remote host"

    /// Which host a pane's agent is listed under: a Hosts tab's label, else
    /// an ssh foreground process's destination (`unknownRemoteHost` when
    /// unreadable), else nil (this Mac). Display only: unlike
    /// `HostEndpoint.fromSSHArgv` (which gates Reopen), any options pass.
    public static func agentHost(hostsLabel: String?, argv: [String]?) -> String? {
        if let hostsLabel { return hostsLabel }
        guard let argv, let first = argv.first, (first as NSString).lastPathComponent == "ssh" else { return nil }
        return sshDestinationHost(Array(argv.dropFirst())) ?? unknownRemoteHost
    }

    /// OpenSSH options that take a value (ssh(1)).
    private static let sshValueFlags = Set("BbcDEeFIiJLlmOoPpQRSWw")

    private static func sshDestinationHost(_ args: [String]) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            index += 1
            if arg == "--" { return index < args.count ? hostPart(args[index]) : nil }
            guard arg.hasPrefix("-"), arg.count > 1 else { return hostPart(arg) }
            // A cluster like -vAi: the first value flag takes the rest of
            // the cluster, or the next argument when nothing follows.
            let flags = Array(arg.dropFirst())
            if let at = flags.firstIndex(where: { sshValueFlags.contains($0) }), at == flags.count - 1 {
                index += 1
            }
        }
        return nil
    }

    /// `[user@]host` or `ssh://[user@]host[:port]` → host.
    private static func hostPart(_ destination: String) -> String? {
        var text = Substring(destination)
        let isURI = text.hasPrefix("ssh://")
        if isURI { text = text.dropFirst("ssh://".count) }
        if let at = text.lastIndex(of: "@") { text = text[text.index(after: at)...] }
        if isURI {
            if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                text = text[text.index(after: text.startIndex)..<close]
            } else if let colon = text.firstIndex(of: ":") {
                text = text[..<colon]
            }
        }
        return text.isEmpty ? nil : String(text)
    }
}
