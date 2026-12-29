import Foundation
import MemtermCore
import MemtermRemoteKit

// Remote attach (decision doc 2026-09-19), Task 8: the object that turns ONE
// live pane into a stream a remote viewer can follow, and turns a remote
// viewer's keystrokes back into pty input. Task 9's host owns one of these per
// attached pane and does the framing/transport; this type knows only about
// `PaneView` and `RemoteMessage`.
//
// What a viewer sees is exactly what the pty printed: `addViewer` sends the
// current screen once, then every output chunk as it arrives. What a viewer
// types goes down `PaneView.remoteInput`, which is the same `send(data:)` path
// the local keyboard uses — a remote client can do nothing a local one can't.
//
// THREADING: main-thread only, all of it. PaneView's taps fire on the main
// thread (LocalProcess delivers pty data there) and SwiftTerm's `send(data:)`
// asserts the main thread in DEBUG, so a host reading a socket on its own
// queue must hop to main before calling `input` or `resize`.
final class RemotePaneStream {

    /// One attached client. A class so the tap's fan-out can mutate the
    /// backlog in place without copying it back into the dictionary.
    private final class Viewer {
        let send: (RemoteMessage, @escaping () -> Void) -> Void
        var styled = false
        var palette: [UInt32]?
        var historyGrid: (cols: Int, rows: Int)?
        let backlog: OutputBacklog
        /// It understands `scrollMode`; the last one it was sent.
        var appScroll = false
        var sentScrollMode: Bool?

        init(send: @escaping (RemoteMessage, @escaping () -> Void) -> Void,
             backlogLimit: Int, inFlightThreshold: Int) {
            self.send = send
            self.backlog = OutputBacklog(limit: backlogLimit, inFlightThreshold: inFlightThreshold)
        }
    }

    private let pane: PaneView
    private let backlogLimit: Int
    /// FR-60's other half: the socket send this class hands each viewer's
    /// coalesced backlog to is asynchronous and its own internal queue is
    /// invisible, so this is the most this class can ever have "in the
    /// pipe" for one viewer before it starts holding new bytes back in the
    /// (bounded, oldest-dropped) backlog instead. 64 KiB is generous enough
    /// that a healthy viewer never notices it and small enough that a
    /// stalled one can't grow the Mac's memory through it.
    private let inFlightThreshold: Int
    private var viewers: [String: Viewer] = [:]
    /// The pane tap token, held only while at least one viewer is attached.
    private var tapId: UUID?

    init(pane: PaneView, backlogLimit: Int = 262_144, inFlightThreshold: Int = 65_536) {
        self.pane = pane
        self.backlogLimit = backlogLimit
        self.inFlightThreshold = inFlightThreshold
    }

    deinit {
        guard let tapId else { return }
        // The pane outlives the stream, so a tap left behind would keep firing
        // into a dead weak reference forever. Removing it is main-thread work;
        // deinit can land anywhere.
        let pane = self.pane
        if Thread.isMainThread {
            pane.removeOutputTap(tapId)
        } else {
            DispatchQueue.main.async { pane.removeOutputTap(tapId) }
        }
    }

    // MARK: - Viewers

    var viewerCount: Int { viewers.count }

    /// Attaches a viewer: it is sent the current screen immediately, then every
    /// subsequent pty chunk as `.output`.
    ///
    /// The screen goes out BEFORE the tap is installed, which on the main
    /// thread means no chunk can slip between the snapshot and the first
    /// forwarded byte — the viewer's first frame is the local pane's frame.
    ///
    /// `send`'s completion closure MUST be called exactly once, on any
    /// thread, once the transport's send for that message has finished (or
    /// failed) — it is the pump's only signal that a viewer's in-flight
    /// bytes have cleared and the backlog may drain further.
    func addViewer(_ id: String, includeHistory: Bool = false, styled: Bool = false, palette: [UInt32]? = nil,
                   appScroll: Bool = false, send: @escaping (RemoteMessage, @escaping () -> Void) -> Void) {
        viewers[id] = Viewer(send: send, backlogLimit: backlogLimit, inFlightThreshold: inFlightThreshold)
        viewers[id]?.styled = styled
        viewers[id]?.palette = palette
        viewers[id]?.appScroll = appScroll
        let screen = pane.visibleScreenBytes(live: includeHistory, styled: styled)
        viewers[id]?.historyGrid = includeHistory ? gridSize : nil
        let plain = includeHistory && !styled ? pane.remoteScrollback() : nil
        // The initial screen bypasses the backlog/pump entirely: it is a
        // one-off full frame sent once at attach time, not a stream of
        // incremental chunks a slow reader could fall behind on.
        send(.screen(cols: screen.cols, rows: screen.rows, bytes: screen.bytes, history: plain?.text,
                     palette: styled ? palette : nil,
                     historyStart: includeHistory ? (plain.map { $0.start } ?? screen.historyStart) : nil)) {}
        if let viewer = viewers[id] { reportScrollMode(to: viewer) }
        installTapIfNeeded()
    }

    /// Tells a viewer that asked whether a swipe should go to the program,
    /// whenever that changes (the snapshot cannot carry the mouse modes).
    private func reportScrollMode(to viewer: Viewer) {
        guard viewer.appScroll else { return }
        let app = pane.wantsAppScroll
        guard viewer.sentScrollMode != app else { return }
        viewer.sentScrollMode = app
        viewer.send(.scrollMode(app: app)) {}
    }

    /// A viewer's swipe: what the Mac's own wheel would do in this pane now.
    func scroll(lines: Int) {
        pane.remoteScroll(lines: lines)
    }

    /// Detaches a viewer, dropping its backlog. The pane tap is removed when
    /// the last viewer leaves, so an unattached pane pays nothing per chunk.
    func removeViewer(_ id: String) {
        viewers.removeValue(forKey: id)
        guard viewers.isEmpty, let tapId else { return }
        pane.removeOutputTap(tapId)
        self.tapId = nil
    }

    /// Bytes this viewer will never see, because a burst overran its backlog.
    /// Probe surface (Task 12) and a host-side health signal.
    func droppedBytes(for viewerId: String) -> Int {
        viewers[viewerId]?.backlog.droppedBytes ?? 0
    }

    private func installTapIfNeeded() {
        guard tapId == nil else { return }
        tapId = pane.addOutputTap { [weak self] chunk in
            self?.fanOut(chunk)
        }
    }

    /// FR-60 backpressure (final-review Important 2): every chunk is queued
    /// into the viewer's backlog first, then `pump(send:)` is asked to
    /// deliver — it only starts a new send while that viewer's in-flight
    /// bytes are under `inFlightThreshold`, so a viewer that stops reading
    /// (a backgrounded phone, a TCP zero-window) stops growing the outbound
    /// socket buffer and instead holds bytes here, where the 256 KiB cap and
    /// oldest-dropped eviction are real. A healthy viewer's completion fires
    /// fast enough that this reads as "send immediately" in practice.
    private func fanOut(_ chunk: Data) {
        // Snapshot the values: a `send` that detaches its own viewer mid-chunk
        // must not invalidate the walk.
        for viewer in Array(viewers.values) {
            reportScrollMode(to: viewer)
            if let previous = viewer.historyGrid, previous != gridSize {
                // The local user resized the Mac. The tap fires after parsing,
                // so this fresh screen already includes the current chunk.
                _ = viewer.backlog.drain()
                let screen = pane.visibleScreenBytes(live: true, styled: viewer.styled)
                viewer.historyGrid = gridSize
                let plain = viewer.styled ? nil : pane.remoteScrollback()
                viewer.send(.screen(cols: screen.cols, rows: screen.rows,
                                    bytes: screen.bytes, history: plain?.text,
                                    palette: viewer.palette,
                                    historyStart: plain.map { $0.start } ?? screen.historyStart)) {}
                continue
            }
            viewer.backlog.append(chunk)
            // A viewer that falls too far behind gets one fresh screen once it
            // catches up, instead of a stream with a hole in it: the skipped
            // output is in that screen and in the history it can page.
            viewer.backlog.pump(send: { [send = viewer.send] bytes, completion in
                send(.output(bytes), completion)
            }, resync: { [weak self, weak viewer] completion in
                guard let self, let viewer else { completion(); return }
                self.sendFreshScreen(to: viewer, completion: completion)
            })
        }
    }

    /// The current screen, as on attach (completion fires when it is sent).
    private func sendFreshScreen(to viewer: Viewer, completion: @escaping () -> Void) {
        let screen = pane.visibleScreenBytes(live: true, styled: viewer.styled)
        viewer.historyGrid = gridSize
        let plain = viewer.styled ? nil : pane.remoteScrollback()
        viewer.send(.screen(cols: screen.cols, rows: screen.rows,
                            bytes: screen.bytes, history: plain?.text,
                            palette: viewer.palette,
                            historyStart: plain.map { $0.start } ?? screen.historyStart), completion)
    }

    // MARK: - Remote → pane

    /// An image pasted from a viewer: saved, then pasted into the pane as a
    /// path (copied to the host first on a Hosts pane).
    func pasteImage(_ data: Data, fileExtension: String) {
        guard let path = PaneView.saveImageData(data, fileExtension: fileExtension) else { return }
        pane.pasteFiles([path])
    }

    /// A page of plain history older than Mac row `before`.
    func historyPage(before: Int) -> RemoteMessage {
        let page = pane.remoteHistoryPage(before: before)
        return .historyPage(before: before, start: page.start, text: page.text)
    }

    /// Remote keystrokes into the pty, via the pane's keyboard path.
    func input(_ bytes: Data) {
        pane.remoteInput(bytes)
    }

    var gridSize: (cols: Int, rows: Int) {
        let terminal = pane.getTerminal()
        return (terminal.cols, terminal.rows)
    }
}
