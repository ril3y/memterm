import AppKit
import MemtermCore

/// FR-67: a tab group's label in the strip — a pill in the group's color
/// with its name, plus "▸ N" while collapsed. Clicking it collapses or
/// expands the group.
final class TabGroupLabelView: NSView {
    let groupId: String
    private unowned let app: MemtermAppDelegate
    private let label = NSTextField(labelWithString: "")
    /// FR-61 on a collapsed group: its members' strongest agent state.
    private let indicator = TabActivityIndicatorView()
    private var labelLeading: NSLayoutConstraint!
    private var labelAfterIndicator: NSLayoutConstraint!
    private var pressed = false
    private(set) var group: TabGroup?
    private(set) var badge: AgentBadge = .none
    /// Blocked pulse: 0…1 drives the orange ring's alpha. A probe can pin it.
    private(set) var pulsePhase: Double = 1
    private var pulseTimer: Timer?
    private var pulsePinned = false
    private var windowObserver: NSObjectProtocol?
    private var orderingObserver: NSObjectProtocol?
    private var displayOptionsObserver: NSObjectProtocol?
    /// MEMTERM_UI_PROBE: stands in for the system Reduce Motion setting.
    static var probeReduceMotionOverride: Bool?

    init(app: MemtermAppDelegate, groupId: String) {
        self.app = app
        self.groupId = groupId
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        label.lineBreakMode = .byTruncatingMiddle
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        indicator.translatesAutoresizingMaskIntoConstraints = false
        indicator.isHidden = true
        addSubview(indicator)
        labelLeading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        labelAfterIndicator = label.leadingAnchor.constraint(equalTo: indicator.trailingAnchor, constant: 2)
        NSLayoutConstraint.activate([
            indicator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            indicator.centerYAnchor.constraint(equalTo: centerYAnchor),
            indicator.widthAnchor.constraint(equalToConstant: 14),
            indicator.heightAnchor.constraint(equalToConstant: 14),
            labelLeading,
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        pulseTimer?.invalidate()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        if let orderingObserver { NotificationCenter.default.removeObserver(orderingObserver) }
        if let displayOptionsObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver) }
    }

    /// The pulse runs only while the label is in a visible window, and is
    /// re-evaluated when that window is ordered out / back (occlusion) or
    /// the accessibility display options (Reduce Motion) change.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        if let orderingObserver { NotificationCenter.default.removeObserver(orderingObserver) }
        windowObserver = nil
        orderingObserver = nil
        if let window {
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in self?.updatePulse() }
            orderingObserver = NotificationCenter.default.addObserver(
                forName: HostWindow.orderingChanged, object: window, queue: .main
            ) { [weak self] _ in self?.updatePulse() }
        }
        if displayOptionsObserver == nil {
            displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.updatePulse() }
        }
        updatePulse()
    }

    private var reduceMotion: Bool {
        Self.probeReduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func configure(group: TabGroup, memberCount: Int, badge memberBadge: AgentBadge = .none) {
        self.group = group
        // Expanded, the member tabs show their own states.
        badge = group.collapsed ? memberBadge : .none
        let showsIndicator = badge != .none
        indicator.isHidden = !showsIndicator
        indicator.apply(state: .idle, agent: badge)
        labelLeading.isActive = !showsIndicator
        labelAfterIndicator.isActive = showsIndicator
        updatePulse()
        let text = group.collapsed ? "\(group.name) ▸ \(memberCount)" : group.name
        label.stringValue = text
        let fill = MemtermAppDelegate.nsColor(hex: group.color)
        let srgb = fill.usingColorSpace(.sRGB) ?? fill
        layer?.backgroundColor = srgb.cgColor
        label.textColor = TabTint.useDarkText(red: Double(srgb.redComponent), green: Double(srgb.greenComponent),
                                              blue: Double(srgb.blueComponent)) ? .black : .white
        setAccessibilityLabel("Tab group \(group.name)\(group.collapsed ? ", collapsed, \(memberCount) tabs" : "")")
    }

    /// The width the label would like (clamped by the layout).
    var fittingWidth: CGFloat {
        label.intrinsicContentSize.width + 16 + (indicator.isHidden ? 0 : 16)
    }

    /// A blocked agent in a collapsed group: the pill pulses an orange ring
    /// (a steady ring under Reduce Motion).
    private func updatePulse() {
        let blocked = badge == .blocked
        let shown = window?.isVisible == true && !isHiddenOrHasHiddenAncestor
        if blocked, shown, !pulsePinned, !reduceMotion {
            if pulseTimer == nil {
                let start = Date()
                let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                    let t = Date().timeIntervalSince(start)
                    self?.pulsePhase = 0.5 + 0.5 * sin(2 * .pi * t)
                    self?.applyRing()
                }
                RunLoop.main.add(timer, forMode: .common)
                pulseTimer = timer
            }
        } else {
            pulseTimer?.invalidate()
            pulseTimer = nil
            if !pulsePinned { pulsePhase = 1 }
        }
        applyRing()
    }

    private func applyRing() {
        guard badge == .blocked else {
            layer?.borderWidth = 0
            return
        }
        layer?.borderWidth = 2
        layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.25 + 0.75 * pulsePhase).cgColor
    }

    /// MEMTERM_UI_PROBE: freezes the pulse at `phase` for a pixel check.
    func probePinPulse(_ phase: Double) {
        pulsePinned = true
        pulsePhase = phase
        updatePulse()
    }

    var probePulseRunning: Bool { pulseTimer != nil }

    var text: String { label.stringValue }

    override var mouseDownCanMoveWindow: Bool { false }

    /// The whole pill (text and padding) owns its clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(local) ? self : nil
    }

    /// Like a tab body: the first click on an inactive window acts.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    weak var strip: TabStripView?

    override func mouseDown(with event: NSEvent) {
        pressed = true
        strip?.labelPressed(self, event: event)
    }

    override func mouseDragged(with event: NSEvent) {
        strip?.labelDraggedTo(self, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        // A drag moves the whole group (keeping its id); a click toggles.
        if strip?.labelReleased(self) == true { return }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        toggle()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        strip?.labelMenu(self)
    }

    override func accessibilityPerformPress() -> Bool {
        toggle()
        return true
    }

    private func toggle() {
        app.setGroupCollapsed(groupId, !(group?.collapsed ?? false))
    }
}
