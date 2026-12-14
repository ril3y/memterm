import AppKit
import MemtermCore

/// FR-67: tab group gestures — the tab and label menus, New Group, Collapse /
/// Expand All, and closing several tabs behind one confirm.

/// A menu item's target set: the tabs it acts on, plus a group or value.
final class TabGroupMenuRequest: NSObject {
    let tabs: [TerminalWindowController]
    let groupId: String?
    let value: String?

    init(tabs: [TerminalWindowController], groupId: String? = nil, value: String? = nil) {
        self.tabs = tabs
        self.groupId = groupId
        self.value = value
    }
}

extension MemtermAppDelegate {
    // MARK: - Tab menu (one tab or a multi-selection)

    /// The tab context menu. `targets` is the right-clicked tab, or the whole
    /// selection when the click landed inside it (Finder's rule). Items that
    /// are inherently single-tab are disabled for several targets.
    func makeTabContextMenu(for targets: [TerminalWindowController]) -> NSMenu {
        let menu = NSMenu(title: "Tab")
        guard let first = targets.first else { return menu }
        let single = targets.count == 1
        let header = NSMenuItem(title: single ? "Tab “\(first.displayTitle)”" : "\(targets.count) Tabs",
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        func singleItem(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: single ? action : nil, keyEquivalent: "")
            item.target = self
            item.isEnabled = single
            item.representedObject = MoveTabRequest(controller: first, workspaceId: nil)
            menu.addItem(item)
        }
        func groupItem(_ title: String, _ action: Selector, groupId: String? = nil, value: String? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = TabGroupMenuRequest(tabs: targets, groupId: groupId, value: value)
            return item
        }

        singleItem("Rename Tab…", #selector(ctxTabRenameTarget(_:)))
        let moveItem = NSMenuItem(title: "Move to Workspace", action: nil, keyEquivalent: "")
        if single {
            moveItem.submenu = makeMoveTabSubmenu(for: first)
        } else {
            let moveMenu = NSMenu(title: "Move Tabs to Workspace")
            for workspace in memory?.store.listWorkspaces() ?? [] {
                let allThere = targets.allSatisfy { $0.workspaceId == workspace.id }
                let item = groupItem(workspace.isParked ? "\(workspace.name) — parked" : workspace.name,
                                     #selector(ctxMoveTabsToWorkspace(_:)), value: workspace.id)
                if allThere { item.action = nil; item.state = .on }
                item.image = Self.chipImage(hex: workspace.color)
                moveMenu.addItem(item)
            }
            moveItem.submenu = moveMenu
        }
        menu.addItem(moveItem)
        singleItem("New Workspace from Tab…", #selector(newWorkspaceFromTabItem(_:)))

        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        let colorMenu = NSMenu(title: "Color")
        for preset in Self.workspaceColorPresets {
            let item = groupItem(preset.name, #selector(ctxSetTabsColor(_:)), value: preset.hex)
            item.image = Self.chipImage(hex: preset.hex)
            item.state = targets.allSatisfy { $0.tabColor == preset.hex } ? .on : .off
            colorMenu.addItem(item)
        }
        colorMenu.addItem(.separator())
        let none = groupItem("None", #selector(ctxSetTabsColor(_:)), value: "")
        none.state = targets.allSatisfy { $0.tabColor == nil } ? .on : .off
        colorMenu.addItem(none)
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)
        menu.addItem(.separator())

        // FR-67: Add to Group ▸ New Group… / the window's groups.
        let addItem = NSMenuItem(title: "Add to Group", action: nil, keyEquivalent: "")
        let addMenu = NSMenu(title: "Add to Group")
        addMenu.addItem(groupItem("New Group…", #selector(ctxAddToNewGroup(_:))))
        let groups = groupsInStripOrder(first.host)
        if !groups.isEmpty { addMenu.addItem(.separator()) }
        for group in groups {
            let item = groupItem(group.name, #selector(ctxAddToGroup(_:)), groupId: group.id)
            item.image = Self.chipImage(hex: group.color)
            if targets.allSatisfy({ $0.tabGroupId == group.id }) { item.action = nil; item.state = .on }
            addMenu.addItem(item)
        }
        addItem.submenu = addMenu
        menu.addItem(addItem)
        if targets.contains(where: { $0.tabGroupId != nil }) {
            menu.addItem(groupItem("Remove from Group", #selector(ctxRemoveFromGroup(_:))))
        }
        menu.addItem(.separator())
        singleItem("Forget Tab Memory", #selector(ctxTabForgetTarget(_:)))
        // ExtensionKit items act on one tab: offered only for a single target.
        if single { extensionRuntime?.appendTabMenuItems(to: menu) }
        menu.addItem(.separator())
        menu.addItem(groupItem(single ? "Close Tab" : "Close \(targets.count) Tabs", #selector(ctxCloseTabs(_:))))
        return menu
    }

    /// The groups present in a window, in strip order.
    func groupsInStripOrder(_ host: WindowHostController?) -> [TabGroup] {
        var seen = Set<String>()
        return (host?.tabs ?? []).compactMap { tab in
            guard let g = tab.tabGroupId, seen.insert(g).inserted else { return nil }
            return tabGroups[g]
        }
    }

    @objc func ctxTabRenameTarget(_ sender: NSMenuItem) {
        (sender.representedObject as? MoveTabRequest)?.controller?.promptRenameTab()
    }

    @objc func ctxTabForgetTarget(_ sender: NSMenuItem) {
        guard let controller = (sender.representedObject as? MoveTabRequest)?.controller else { return }
        memory?.forgetTab(tabId: controller.tabId, paneIds: controller.allPanes().map { $0.paneId })
    }

    @objc func ctxMoveTabsToWorkspace(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest,
              let workspaceId = request.value else { return }
        for tab in request.tabs { moveTab(tab, toWorkspace: workspaceId) }
    }

    @objc func ctxSetTabsColor(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest else { return }
        let hex = request.value ?? ""
        for tab in request.tabs { tab.tabColor = hex.isEmpty ? nil : hex }
    }

    @objc func ctxAddToNewGroup(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest else { return }
        promptNewGroup(for: request.tabs)
    }

    @objc func ctxAddToGroup(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest,
              let id = request.groupId else { return }
        addTabs(request.tabs, toGroup: id)
    }

    @objc func ctxRemoveFromGroup(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest else { return }
        removeTabsFromGroups(request.tabs)
    }

    @objc func ctxCloseTabs(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest else { return }
        closeTabs(request.tabs)
    }

    // MARK: - Group operations

    /// Graphite is never a new group's default: a gray box and pill read as a
    /// system segmented control, not a group (2026-12-14). Still pickable.
    static let groupDefaultAvoid: Set<String> = ["#8e8e93"]

    /// New Group…: a sheet asks for the name ("Group N" by default; an empty
    /// name falls back to it). The color is the first preset (other than
    /// Graphite) no group in the workspace uses yet; it can be changed from
    /// the label's menu.
    func promptNewGroup(for tabs: [TerminalWindowController]) {
        guard let first = tabs.first, first.host != nil else { return }
        let inWorkspace = tabGroups.values.filter { $0.workspaceId == first.workspaceId }
        let name = TabGroupOrder.defaultName(existing: inWorkspace.map(\.name))
        let color = TabGroupOrder.nextColor(presets: Self.workspaceColorPresets.map(\.hex),
                                            used: Set(inWorkspace.map(\.color)),
                                            avoid: Self.groupDefaultAvoid)
        promptGroupSheet(title: "New Tab Group", name: name, color: color, verb: "Create") { [weak self] chosen, hex in
            self?.createGroup(named: chosen, color: hex, from: tabs)
        }
    }

    /// The group sheet: a name field (an empty name keeps `name`) and the
    /// color presets, defaulting to `color`.
    func promptGroupSheet(title: String, name: String, color: String, verb: String,
                          then: @escaping (String, String) -> Void) {
        guard let window = keyHost()?.window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Name and color:"
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 240, height: 24))
        field.stringValue = name
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26), pullsDown: false)
        for preset in Self.workspaceColorPresets {
            popup.addItem(withTitle: preset.name)
            popup.lastItem?.image = Self.chipImage(hex: preset.hex)
            popup.lastItem?.representedObject = preset.hex
        }
        if let index = Self.workspaceColorPresets.firstIndex(where: { $0.hex == color }) {
            popup.selectItem(at: index)
        }
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 54))
        box.addSubview(field)
        box.addSubview(popup)
        alert.accessoryView = box
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
            let hex = popup.selectedItem?.representedObject as? String ?? color
            then(typed.isEmpty ? name : String(typed.prefix(TabGroup.nameLimit)), hex)
        }
        alert.window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    @discardableResult
    func createGroup(named name: String, color: String? = nil, from tabs: [TerminalWindowController]) -> String? {
        guard let first = tabs.first, first.host != nil else { return nil }
        let inWorkspace = tabGroups.values.filter { $0.workspaceId == first.workspaceId }
        let color = color ?? TabGroupOrder.nextColor(presets: Self.workspaceColorPresets.map(\.hex),
                                                     used: Set(inWorkspace.map(\.color)),
                                                     avoid: Self.groupDefaultAvoid)
        let id = UUID().uuidString
        tabGroups[id] = TabGroup(id: id, workspaceId: first.workspaceId, name: name, color: color)
        addTabs(tabs, toGroup: id)
        return id
    }

    func addTabs(_ tabs: [TerminalWindowController], toGroup id: String) {
        guard let host = tabs.first?.host, tabGroups[id] != nil else { return }
        let ids = tabs.filter { $0.host === host }.map(\.tabId)
        host.applyGroupOrder(TabGroupOrder.adding(ids, to: id, in: host.entries()))
        host.tabStrip.clearSelection()
        tabGroupsChanged(in: host)
    }

    func removeTabsFromGroups(_ tabs: [TerminalWindowController]) {
        guard let host = tabs.first?.host else { return }
        host.applyGroupOrder(TabGroupOrder.removing(tabs.map(\.tabId), in: host.entries()))
        host.tabStrip.clearSelection()
        tabGroupsChanged(in: host)
    }

    func setAllGroupsCollapsed(_ collapsed: Bool, in host: WindowHostController) {
        let groups = groupsInStripOrder(host)
        for group in groups where group.collapsed != collapsed {
            tabGroups[group.id]?.collapsed = collapsed
        }
        if collapsed { host.tabStrip.clearSelection(ifItIncludesGroups: Set(groups.map(\.id))) }
        host.tabStrip.reload()
        memory?.scheduleTopologySave()
    }

    @objc func collapseAllTabGroups(_ sender: Any?) {
        guard let host = keyHost() else { return }
        setAllGroupsCollapsed(true, in: host)
    }

    @objc func expandAllTabGroups(_ sender: Any?) {
        guard let host = keyHost() else { return }
        setAllGroupsCollapsed(false, in: host)
    }

    /// Closes several tabs behind ONE confirm (confirm_close_tab), or one
    /// tab through its own close path.
    func closeTabs(_ tabs: [TerminalWindowController]) {
        guard tabs.count > 1 else {
            tabs.first?.requestUserClose()
            return
        }
        guard config.confirmCloseTab, let window = tabs.first?.host?.window else {
            for tab in tabs { tab.close() }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Close \(tabs.count) tabs?"
        alert.informativeText = "Their shells will be terminated. The scrollback is filed in the timeline archive."
        alert.addButton(withTitle: "Close Tabs")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask me again"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            if alert.suppressionButton?.state == .on { self.setConfirmCloseTab(false) }
            // Deferred past the sheet's own teardown (as requestUserClose).
            DispatchQueue.main.async { for tab in tabs { tab.close() } }
        }
    }

    // MARK: - Label menu

    func makeGroupLabelMenu(groupId: String) -> NSMenu {
        let menu = NSMenu(title: "Tab Group")
        guard let group = tabGroups[groupId] else { return menu }
        let members = controllers.filter { $0.tabGroupId == groupId }
        let header = NSMenuItem(title: "Group “\(group.name)”", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        func item(_ title: String, _ action: Selector, value: String? = nil) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.representedObject = TabGroupMenuRequest(tabs: members, groupId: groupId, value: value)
            return entry
        }
        menu.addItem(item("Rename Group…", #selector(ctxRenameGroup(_:))))
        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        let colorMenu = NSMenu(title: "Color")
        for preset in Self.workspaceColorPresets {
            let entry = item(preset.name, #selector(ctxSetGroupColor(_:)), value: preset.hex)
            entry.image = Self.chipImage(hex: preset.hex)
            entry.state = group.color == preset.hex ? .on : .off
            colorMenu.addItem(entry)
        }
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)
        menu.addItem(item("Ungroup", #selector(ctxUngroup(_:))))
        menu.addItem(item("Close Group", #selector(ctxCloseGroup(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Collapse All Groups", #selector(ctxCollapseAllGroups(_:))))
        menu.addItem(item("Expand All Groups", #selector(ctxExpandAllGroups(_:))))
        return menu
    }

    @objc func ctxRenameGroup(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? TabGroupMenuRequest)?.groupId,
              let group = tabGroups[id] else { return }
        promptGroupSheet(title: "Edit Tab Group", name: group.name, color: group.color,
                         verb: "Save") { [weak self] name, hex in
            guard let self, var edited = self.tabGroups[id] else { return }
            edited.name = name
            edited.color = hex
            self.tabGroups[id] = edited
            self.pruneTabGroups()
        }
    }

    @objc func ctxSetGroupColor(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest,
              let id = request.groupId, let hex = request.value else { return }
        tabGroups[id]?.color = hex
        pruneTabGroups()
    }

    @objc func ctxUngroup(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest else { return }
        removeTabsFromGroups(request.tabs)
    }

    @objc func ctxCloseGroup(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? TabGroupMenuRequest else { return }
        closeTabs(request.tabs)
    }

    @objc func ctxCollapseAllGroups(_ sender: NSMenuItem) {
        guard let host = (sender.representedObject as? TabGroupMenuRequest)?.tabs.first?.host else { return }
        setAllGroupsCollapsed(true, in: host)
    }

    @objc func ctxExpandAllGroups(_ sender: NSMenuItem) {
        guard let host = (sender.representedObject as? TabGroupMenuRequest)?.tabs.first?.host else { return }
        setAllGroupsCollapsed(false, in: host)
    }
}
