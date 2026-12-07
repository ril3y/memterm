import Foundation

/// Where the pairing QR sends a phone — the browser page's URL, with the
/// pairing payload in its FRAGMENT.
///
/// Pure string/URL work, kept here rather than in the app target so it is
/// reachable from `swift test`: it decides what a scanned code actually
/// opens, and the security review's C1 answer (serve the page from
/// somewhere that is not the relay) rests entirely on it.
///
/// Whoever serves this page chooses the JavaScript that does the encrypting
/// for a browser device, so it can read every pane and type into the Mac.
/// The default is GitHub Pages, built by this repository's CI from this
/// repository's source — which moves that trust off the relay and onto
/// GitHub plus the commit history, where it is at least auditable. The
/// relay is then only a forwarder of bytes. `[remote] web_url` points the
/// code at any other origin: a self-hoster's own relay, or their own static
/// host.
public enum RemotePairingPage {

    /// Mirrors the account site's apple-app-site-association rule. Scanning
    /// inside the app remains available for self-hosted pairing pages.
    public static func isUniversalPairingLink(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "ril3y.github.io",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              parts.percentEncodedPath == "/memterm/", let fragment = parts.fragment else { return false }
        return fragment.hasPrefix("pair=") && fragment.count > 5
    }

    /// Whether a configured `web_url` may be used.
    public enum Verdict: Equatable {
        /// Usable as written. Blank is accepted and means the self-hosted
        /// case: the relay serves the page as well.
        case accepted
        /// Ignore it and fall back to the default Pages origin. The string
        /// says why, for a log line the user can act on.
        case rejected(String)
    }

    /// Validates `[remote] web_url` (security re-review N1).
    ///
    /// This key decides which origin a scanned QR code opens, and that page
    /// receives the pairing secret in its own fragment — so a process
    /// running as the user that writes `web_url = "http://evil.example/"`
    /// would point the next phone at attacker-controlled JavaScript, which
    /// pairs legitimately and holds a shell. That is the same local
    /// escalation the device-list seal closes, arriving through a different
    /// door.
    ///
    /// Validation cannot decide whether an origin is trustworthy — only the
    /// user can, and the effective value is shown in Settings for exactly
    /// that reason. What it can do is refuse the shapes that are never a
    /// deliberate choice: a plaintext origin whose page (and therefore the
    /// pairing secret) is readable and rewritable by anything on the path,
    /// and a URL carrying credentials, which exists mainly to make the
    /// displayed origin read as somewhere it is not.
    ///
    /// `http` is allowed for loopback alone, where there is no network to
    /// intercept, because that is how a self-hosted relay is developed
    /// against.
    public static func check(webURL raw: String) -> Verdict {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        // Blank is a configuration choice, not a mistake: it selects the
        // relay's own copy of the page.
        if trimmed.isEmpty { return .accepted }
        guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return .rejected("not a URL with a host")
        }
        guard url.user == nil, url.password == nil else {
            return .rejected("must not carry credentials")
        }
        switch url.scheme?.lowercased() {
        case "https":
            return .accepted
        case "http":
            guard loopbackHosts.contains(host.lowercased()) else {
                return .rejected("must be https (http is allowed only for \(loopbackHosts.joined(separator: " and ")))")
            }
            return .accepted
        case let scheme?:
            return .rejected("scheme \(scheme): must be https")
        case nil:
            return .rejected("has no scheme: must be https")
        }
    }

    /// Where an http page is as safe as an https one, because the bytes
    /// never touch a network.
    static let loopbackHosts = ["127.0.0.1", "localhost"]

    /// The origin a QR code would open right now, for display in Settings.
    /// Nil when neither `web_url` nor the relay yields a usable page URL —
    /// which is also exactly when "Pair a device…" mints no code.
    public static func displayOrigin(relay: String, webBase: String) -> String? {
        components(relay: relay, webBase: webBase)?.url?.absoluteString
    }

    /// The page URL for a pairing code.
    ///
    /// - Parameters:
    ///   - relay: the payload's `relay` (a `ws:`/`wss:` URL). Used as the
    ///     page origin only when `webBase` is blank, which is the
    ///     self-hosted "the relay serves the page too" case.
    ///   - webBase: `[remote] web_url`. Blank falls back to `relay`.
    ///   - fragment: the fragment to attach, without the leading `#`.
    /// - Returns: nil when neither input yields a URL with a host, so a
    ///   mistyped `web_url` fails loudly instead of silently falling back
    ///   to the relay and undoing the one thing setting it was for.
    public static func url(relay: String, webBase: String, fragment: String) -> URL? {
        guard var parts = components(relay: relay, webBase: webBase) else { return nil }
        parts.fragment = fragment
        return parts.url
    }

    static func components(relay: String, webBase: String) -> URLComponents? {
        let trimmed = webBase.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            // Fails closed on anything `check` would reject (N1). Config
            // substitutes the default long before a value reaches here, so
            // in practice this never fires — but a QR code is the one place
            // a bad origin becomes a phone opening it, and no code at all
            // is the right answer if it ever does.
            guard case .accepted = check(webURL: trimmed) else { return nil }
            guard let url = URL(string: trimmed), url.host != nil,
                  var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { return nil }
            parts.path = directoryPath(parts.path)
            parts.query = nil
            parts.fragment = nil
            return parts
        }
        guard let url = URL(string: relay),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        parts.scheme = url.scheme == "ws" ? "http" : "https"
        parts.path = "/"
        parts.query = nil
        parts.fragment = nil
        return parts
    }

    /// A page path normalized to exactly one trailing slash.
    ///
    /// `web_url` names a directory a page is served from — a Pages project
    /// site is `https://user.github.io/repo/` — and the fragment has to
    /// land after that path, not at the origin's root. Ending it in exactly
    /// one slash means `…/memterm`, `…/memterm/` and `…/memterm//` all mint
    /// the same code, and the phone never eats a redirect on its way to the
    /// page it is meant to open.
    static func directoryPath(_ path: String) -> String {
        var trimmed = path
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed + "/"
    }
}
