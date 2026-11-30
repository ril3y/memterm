import AppKit
import MemtermCore

/// FR-67: a tab group's label in the strip — a pill in the group's color
/// with its name, plus "▸ N" while collapsed. Clicking it collapses or
/// expands the group.
final class TabGroupLabelView: NSView {
    let groupId: String
    private unowned let app: MemtermAppDelegate
    private let label = NSTextField(labelWithString: "")
    private var pressed = false
    private(set) var group: TabGroup?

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
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(group: TabGroup, memberCount: Int) {
        self.group = group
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
    var fittingWidth: CGFloat { label.intrinsicContentSize.width + 16 }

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
