import Foundation

/// One refresh's worth of Claude session scans (Codex review 2026-12-27 §3).
///
/// The badge refresh (every 10 s and on each ~/.claude change) and the
/// sessions browser both ask for projects' sessions one project at a time,
/// and every ask listed and parsed the whole live-session registry again:
/// 32 registry files × ~48 projects ≈ 1,536 file reads on the main thread
/// per change. A batch reads the registry once, on first use, and scans
/// each project once; every ask inside the same refresh shares the answer.
/// It is short-lived by design: the next refresh makes a new batch, so
/// liveness is never staler than the refresh that asked. Main-thread use
/// only (it is the app's refresh funnel's scratchpad, not a shared cache).
public final class ClaudeScanBatch {
    private let projectsDir: URL
    private let sessionsDir: URL
    private let readRegistry: (URL) -> Adapters.ClaudeLiveRegistry
    private var registry: Adapters.ClaudeLiveRegistry?
    private var scansBySlug: [String: [Adapters.ClaudeSessionScan]] = [:]
    private let now = Date()

    public convenience init(projectsDir: URL = Adapters.defaultClaudeProjectsDir,
                            sessionsDir: URL = Adapters.defaultClaudeSessionsDir) {
        self.init(projectsDir: projectsDir, sessionsDir: sessionsDir,
                  readRegistry: Adapters.claudeLiveRegistry(sessionsDir:))
    }

    /// `readRegistry` is the test seam (a read counter in the tests).
    init(projectsDir: URL, sessionsDir: URL,
         readRegistry: @escaping (URL) -> Adapters.ClaudeLiveRegistry) {
        self.projectsDir = projectsDir
        self.sessionsDir = sessionsDir
        self.readRegistry = readRegistry
    }

    /// The project's sessions as Adapters.claudeSessionScans returns them,
    /// against this batch's one registry read.
    public func sessions(projectSlug: String,
                         tailCache: ClaudeTailCache? = .shared) -> [Adapters.ClaudeSessionScan] {
        if let scans = scansBySlug[projectSlug] { return scans }
        let live: Adapters.ClaudeLiveRegistry
        if let registry {
            live = registry
        } else {
            live = readRegistry(sessionsDir)
            registry = live
        }
        let scans = Adapters.claudeSessionScans(
            projectSlug: projectSlug, projectsDir: projectsDir, live: live, now: now,
            attentionIdleThreshold: Adapters.claudeAttentionIdleThreshold, tailCache: tailCache)
        scansBySlug[projectSlug] = scans
        return scans
    }
}
