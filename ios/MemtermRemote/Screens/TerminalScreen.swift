import SwiftUI
import PhotosUI
import MemtermRemoteApp

struct TerminalScreen: View {
    @ObservedObject var session: HostSession
    let paneId: String
    let title: String
    /// Told apart from a person pressing Back: the Mac closed this pane out
    /// from under the viewer. `TreeView` uses it to show a brief notice
    /// rather than silently landing back where Back would also have landed.
    var onPaneClosedByHost: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    /// Set by the two ways the PERSON leaves this screen — the Back button and
    /// the swipe-back gesture — both of which detach and therefore land on
    /// `.ready`, exactly like the Mac closing the pane. Without it, whether
    /// `TreeView` showed "That pane was closed" after pressing Back depended
    /// on SwiftUI's update batching racing `dismiss()`, so the notice meant to
    /// distinguish those two cases appeared intermittently in the one case it
    /// exists to rule out.
    @State private var isLeavingOnPurpose = false
    /// The line being written. A real text field, so the person sees what
    /// they type and the keyboard's dictation button works.
    @State private var draft = ""
    /// Raw keystrokes instead of a line, for prompts that react to one key.
    @State private var rawKeys = false
    @State private var followRequest = 0
    /// Newer output is waiting below; the view holds still while reading.
    @State private var newOutput = false
    /// Every byte the person sends goes through one ordered queue, so a
    /// line's delayed Enter can never land after the next line or key.
    @StateObject private var inputQueue = TerminalInputQueue()
    @FocusState private var fieldFocused: Bool
    /// A photo chosen to paste into the pane (as a path, on the Mac).
    @State private var photoItem: PhotosPickerItem?

    var body: some View {
        TerminalViewHost(session: session, paneId: paneId, followRequest: followRequest,
                         onWaitingOutput: { newOutput = $0 },
                         canScrollApp: { inputQueue.isIdle })
            .overlay(alignment: .bottomTrailing) {
                if newOutput {
                    Button { followRequest += 1 } label: {
                        Label("New output", systemImage: "arrow.down")
                            .font(.callout.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .padding(12)
                    .accessibilityHint("Shows the latest output and follows it again")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { AppearanceMenu() } }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach([("Esc", "\u{1b}"), ("Ctrl-C", "\u{3}"), ("Tab", "\t"),
                                     ("↑", "\u{1b}[A"), ("↓", "\u{1b}[B"), ("⏎", "\r"), ("⌫", "\u{7f}")], id: \.0) { key in
                                Button(key.0) { send(Data(key.1.utf8)) }.buttonStyle(.bordered)
                            }
                            PhotosPicker(selection: $photoItem, matching: .images) {
                                Image(systemName: "photo")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Paste a photo")
                            Button(action: pasteCopiedImage) { Image(systemName: "doc.on.clipboard") }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Paste a copied image")
                            Toggle(isOn: $rawKeys) { Text("Keys") }
                                .toggleStyle(.button)
                                .accessibilityHint("Sends each key as you press it, for prompts that react to a single key")
                        }
                    }
                    if rawKeys {
                        Text("Each key is sent as you press it.")
                            .font(.footnote).foregroundStyle(.secondary)
                        TerminalKeyboard { bytes in send(bytes) }
                            .frame(height: 1)
                    } else {
                        HStack {
                            TextField("Type, or tap the mic to dictate", text: $draft)
                                .textFieldStyle(.roundedBorder)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($fieldFocused)
                                .onSubmit(sendDraft)
                            // The one Send control (the keyboard key stays a
                            // plain Return, which also sends): two arrows read
                            // as two different actions.
                            Button(action: sendDraft) {
                                Image(systemName: "arrow.up.circle.fill").font(.title2)
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .disabled(draft.isEmpty)
                            .accessibilityLabel("Send")
                        }
                        .onAppear { fieldFocused = true }
                    }
                }
                .padding(8).background(.bar)
                .disabled(session.phase != .attached(paneId: paneId))
            }
            .safeAreaInset(edge: .top) { statusBanner }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                photoItem = nil
                // The attachment this photo was chosen for; a reattach while
                // it loads (even to this pane) drops it.
                let attachment = session.attachmentGeneration
                Task { @MainActor in
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        pasteImage(image, attachment: attachment)
                    }
                }
            }
            .onAppear {
                inputQueue.deliver = { [weak session] bytes in session?.input(bytes) }
            }
            .onChange(of: session.phase) { _, phase in
                // Nothing typed for this attachment may reach a later one.
                if phase != .attached(paneId: paneId) { inputQueue.cancel() }
                // The Mac closed this pane (it left the tree, or the session
                // simply returned to `.ready`): there is nothing left here to
                // show, so leave on its own rather than freezing on a dead
                // screen waiting for the person to notice and press Back.
                if case .ready = phase {
                    if !isLeavingOnPurpose { onPaneClosedByHost() }
                    dismiss()
                }
            }
            .onDisappear {
                inputQueue.cancel()
                // Covers the interactive swipe-back gesture, which bypasses
                // the Back button (and therefore `back()`) entirely. Guarded
                // on `.attached` so this never sends a second, redundant
                // detach after `back()` or the Mac-closed-it path above has
                // already moved the phase off `.attached`. The flag is set
                // BEFORE detaching, so the `.ready` that detach produces can
                // never be read as the Mac having closed the pane.
                if case .attached = session.phase {
                    isLeavingOnPurpose = true
                    session.detach()
                }
            }
    }

    /// The Mac saves the image and types its path into the pane (copied to
    /// the host first on a Hosts tab); Claude Code and Codex attach it.
    private func pasteImage(_ image: UIImage, attachment: Int) {
        guard session.phase == .attached(paneId: paneId), let data = PhoneImage.prepare(image) else { return }
        session.pasteImage(data, attachment: attachment)
        followRequest += 1
    }

    private func pasteCopiedImage() {
        if let image = UIPasteboard.general.image { pasteImage(image, attachment: session.attachmentGeneration) }
    }

    private func send(_ bytes: Data) {
        guard session.phase == .attached(paneId: paneId) else { return }
        inputQueue.enqueue([bytes])
        followRequest += 1
    }

    /// The line, then Enter on its own a moment later: agents such as Claude
    /// Code and Codex treat a burst ending in a newline as pasted text and
    /// would keep the newline instead of submitting. The gap is a heuristic
    /// (the network can still merge the two); the ⏎ key stays available.
    private func sendDraft() {
        // An empty line would send a bare Enter; the ⏎ key is there for that.
        guard session.phase == .attached(paneId: paneId), !draft.isEmpty else { return }
        let line = draft
        inputQueue.enqueue(TerminalComposer.chunks(for: line), gap: TerminalComposer.enterDelay)
        draft = ""
        // Cleared again once the field has finished its own end of editing:
        // with a plain Return key the field commits its text back to the
        // binding after onSubmit, which put the sent line back in the box.
        // Only if it still holds that line, so nothing typed since is lost.
        DispatchQueue.main.async {
            if draft == line { draft = "" }
            fieldFocused = true
        }
        followRequest += 1
    }

    @ViewBuilder
    private var statusBanner: some View {
        switch session.phase {
        case .offline(let since):
            StatusBanner(text: since.map {
                "This Mac has been offline since \($0.formatted(date: .omitted, time: .shortened))."
            } ?? "This Mac is offline.")
        case .unreachable:
            // The transport's own description is not shown: the person needs a
            // fact they can act on, and the kit is already retrying.
            StatusBanner(text: "Can't reach the relay. Still trying…")
        case .failed(let reason):
            StatusBanner(text: reason)
        case .idle, .connecting, .handshaking, .ready, .attached:
            EmptyView()
        }
    }


}

/// So a dead or offline Mac is visibly dead, not just a terminal that has
/// stopped updating — a phone's connection to the Mac failing mid-session
/// must never look the same as the Mac simply being quiet (task 4
/// self-review).
private struct StatusBanner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(8)
            .background(.orange.opacity(0.9), in: Rectangle())
            .foregroundStyle(.white)
    }
}

/// What the composer sends for one line.
enum TerminalComposer {
    static let enterDelay: TimeInterval = 0.15

    /// One line, then Enter. Newlines inside a pasted or dictated draft
    /// become spaces: a line is one submission, never several commands run
    /// one after another by a shell.
    static func chunks(for draft: String) -> [Data] {
        let text = draft.components(separatedBy: .newlines).joined(separator: " ")
        return (text.isEmpty ? [] : [Data(text.utf8)]) + [Data("\r".utf8)]
    }
}

/// Sends input strictly in order. A group's parts are separated by `gap`;
/// anything enqueued meanwhile waits behind it. `cancel()` drops whatever has
/// not been sent (leaving the pane, a lost connection).
@MainActor
final class TerminalInputQueue: ObservableObject {
    var deliver: (Data) -> Void = { _ in }
    /// Injected by tests; runs `work` after `delay` on the main queue.
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private var pending: [(bytes: Data, wait: TimeInterval)] = []
    /// Nothing typed is still waiting to go (a line's delayed Enter included).
    /// A swipe that scrolls the program is dropped otherwise: an arrow key
    /// landing between a line and its Enter would change what is submitted.
    var isIdle: Bool { pending.isEmpty && !waiting }
    private var waiting = false
    private var epoch = 0

    func enqueue(_ parts: [Data], gap: TimeInterval = 0) {
        for (i, part) in parts.enumerated() { pending.append((part, i == 0 ? 0 : gap)) }
        drain()
    }

    func cancel() {
        pending.removeAll()
        waiting = false
        epoch += 1
    }

    private func drain() {
        while !waiting, let next = pending.first {
            if next.wait > 0 {
                waiting = true
                let mine = epoch
                schedule(next.wait) { [weak self] in
                    guard let self, self.epoch == mine else { return }
                    self.waiting = false
                    self.pending[0].wait = 0
                    self.drain()
                }
                return
            }
            pending.removeFirst()
            deliver(next.bytes)
        }
    }
}

/// Keyboard input comes only from an explicitly opened iOS keyboard. Terminal
/// queries, touch scrolling and text selection have no route to this sink.
struct TerminalKeyboard: UIViewRepresentable {
    let send: (Data) -> Void

    final class InputView: UIView, UIKeyInput {
        var send: ((Data) -> Void)?
        var hasText: Bool { true }
        override var canBecomeFirstResponder: Bool { true }
        var autocorrectionType: UITextAutocorrectionType = .no
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var smartDashesType: UITextSmartDashesType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
        var spellCheckingType: UITextSpellCheckingType = .no
        func insertText(_ text: String) {
            send?(Data((text == "\n" ? "\r" : text).utf8))
        }
        func deleteBackward() { send?(Data([0x7f])) }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { becomeFirstResponder() }
        }
    }

    func makeUIView(context: Context) -> InputView {
        let view = InputView()
        view.send = send
        return view
    }
    func updateUIView(_ view: InputView, context: Context) { view.send = send }
    static func dismantleUIView(_ view: InputView, coordinator: ()) { view.resignFirstResponder() }
}

/// Readies an image for pasting into a Mac pane: at most 2048 px on its long
/// side, JPEG, so a typical photo crosses the relay in one or two chunks.
enum PhoneImage {
    static func prepare(_ image: UIImage, maxSide: CGFloat = 2048, quality: CGFloat = 0.85) -> Data? {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard pixels.width > 0, pixels.height > 0 else { return nil }
        let factor = min(1, maxSide / max(pixels.width, pixels.height))
        let size = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.jpegData(compressionQuality: quality)
    }
}

