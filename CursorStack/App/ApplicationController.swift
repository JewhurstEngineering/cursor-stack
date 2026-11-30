import AppKit
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ApplicationController: NSObject, ObservableObject {
    let permissionManager = AccessibilityPermissionManager()
    let discovery = CursorDiscoveryService()
    let accessibility = AccessibilityService()
    let settingsStore = AppSettingsStore()
    let groupStore = GroupStore()
    let launchAtLogin = LaunchAtLoginManager()
    let notifications = NotificationCoordinator()
    let attention = AttentionCoordinator()
    let observer = AXObserverManager()

    override init() {
        super.init()
    }

    lazy var groupManager: GroupManager = {
        GroupManager(accessibility: accessibility, discovery: discovery)
    }()

    private var hotKeys: HotKeyManager?
    private var tabPanels: [UUID: GroupTabPanelController] = [:]
    private var reconcileTimer: Timer?
    private var attentionTimer: Timer?
    private var permissionTimer: Timer?
    private var settingsWindow: NSWindow?
    private var pickerWindow: NSWindow?
    private var groupOrganizerWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var inspectorWindow: NSWindow?
    private var labWindow: NSWindow?
    private var menuBar: MenuBarController?
    private var newWindowPrompted = Set<UUID>()
    private var keepChromeVisibleUntil = Date.distantPast
    private var sessionSuspended = false
    private var wakeRecoveryTask: Task<Void, Never>?

    @Published var permissionGranted = false
    /// Sparkle found a newer signed release. Cleared when a later check finds nothing.
    @Published var updateAvailable = false
    @Published var pickerTargetGroupID: UUID?
    @Published var draggedTabWindowID: UUID?
    @Published var targetedTabWindowID: UUID?
    var pendingReconnect: PersistedWindowReference?

    var tabBarPosition: TabBarPosition { settingsStore.settings.effectiveTabBarPosition }
    var tabBarThickness: CGFloat { settingsStore.settings.tabBarThickness }

    func start() {
        applyAppAppearance()
        applyActivationPolicy()
        groupManager.delegate = self
        attention.configure()
        attention.settings = settingsStore.settings
        attention.isWindowSelected = { [weak self] windowID in
            self?.groupManager.groups.contains { $0.activeWindowID == windowID } ?? false
        }
        attention.onNotify = { [weak self] window, _ in
            self?.notifyIfNeeded(window: window)
        }
        notifications.onActivate = { [weak self] groupID, windowID in
            self?.activate(windowID: windowID, in: groupID)
        }
        notifications.start()

        observer.onEvent = { [weak self] pid, element, notification in
            self?.handleAXEvent(pid: pid, element: element, notification: notification)
        }

        let hotKeys = HotKeyManager(settings: settingsStore.settings)
        hotKeys.onNextTab = { [weak self] in
            guard let self, let group = self.groupManager.preferredGroup() else { return }
            self.groupManager.cycle(in: group, delta: 1)
        }
        hotKeys.onPreviousTab = { [weak self] in
            guard let self, let group = self.groupManager.preferredGroup() else { return }
            self.groupManager.cycle(in: group, delta: -1)
        }
        hotKeys.onNumberedTab = { [weak self] number in
            self?.groupManager.activateNumberedTab(number)
        }
        hotKeys.start()
        self.hotKeys = hotKeys

        menuBar = MenuBarController(app: self)
        menuBar?.reload()
        observeSparkleUpdates()
        launchAtLogin.apply(enabled: settingsStore.settings.launchAtLogin)
        CSLog.debugEnabled = settingsStore.settings.debugLogging

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceWillSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(frontmostChanged),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(screenLocked),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(screenUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        _ = AppInstall.clearQuarantine()
        permissionGranted = permissionManager.isTrusted
        if permissionGranted {
            beginWindowManagement()
        } else {
            showOnboarding()
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.checkPermission()
                }
            }
        }

        NSApp.activate()
        NSLog("CursorStack: started (accessibility=%@)", permissionGranted ? "yes" : "no")

        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reconcile() }
        }
        attentionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.sessionSuspended else { return }
                self.attention.poll(selectedWindowID: self.groupManager.preferredGroup()?.activeWindowID)
            }
        }
    }

    func handleReopen() {
        if !permissionGranted {
            showOnboarding()
        } else if groupManager.groups.isEmpty {
            let persisted = groupStore.load()
            if persisted.isEmpty {
                showWindowPicker(addingTo: nil)
            } else {
                _ = groupManager.refreshFromAccessibility()
                groupManager.restore(persisted: persisted, live: groupManager.ungroupedWindows)
                realignPanels(refreshTabs: true)
                menuBar?.reload()
            }
        } else if let group = groupManager.preferredGroup() {
            groupManager.restoreGroup(group.id)
            realignPanels(refreshTabs: true)
            menuBar?.reload()
        }
    }

    func requestAccessibility() {
        permissionManager.promptIfNeeded()
        permissionManager.openSystemSettings()
    }

    func refreshAttention(windowID: UUID) {
        attention.refresh(
            windowID: windowID,
            selectedWindowID: groupManager.preferredGroup()?.activeWindowID
        )
    }

    func activate(windowID: UUID, in groupID: UUID) {
        keepChromeVisibleUntil = Date().addingTimeInterval(0.6)
        groupManager.activate(windowID: windowID, in: groupID)
        if let window = groupManager.group(containing: windowID)?.windows.first(where: { $0.id == windowID }) {
            attention.markViewedIfAppropriate(window)
        }
        realignPanels()
    }

    @discardableResult
    func rescanCursorWindows() -> WindowRefreshOutcome {
        let outcome = groupManager.refreshFromAccessibility()
        objectWillChange.send()
        return outcome
    }

    func showWindowPicker(addingTo groupID: UUID?) {
        pickerTargetGroupID = groupID
        _ = rescanCursorWindows()
        let view = WindowPickerView(app: self)
        present(window: &pickerWindow, title: "CursorStack", size: NSSize(width: 500, height: 560), view: AnyView(view))
    }

    func showSettings() {
        let view = SettingsView(app: self)
        present(window: &settingsWindow, title: "CursorStack Settings", size: NSSize(width: 760, height: 620), view: AnyView(view))
    }

    func showGroupOrganizer(groupID: UUID? = nil) {
        let view = GroupOrganizerView(app: self, selectedGroupID: groupID)
        present(
            window: &groupOrganizerWindow,
            title: "Manage CursorStack Groups",
            size: NSSize(width: 620, height: 520),
            view: AnyView(view)
        )
    }

    func showInspector() {
        let view = InspectorView(app: self)
        present(window: &inspectorWindow, title: "Cursor Accessibility Inspector", size: NSSize(width: 720, height: 560), view: AnyView(view))
    }

    func showWindowLab() {
        _ = rescanCursorWindows()
        let view = WindowLabView(app: self)
        present(window: &labWindow, title: "CursorStack Window Lab", size: NSSize(width: 480, height: 420), view: AnyView(view))
    }

    func createGroup(name: String, windowIDs: [UUID]) {
        let windows = (groupManager.ungroupedWindows + groupManager.groups.flatMap(\.windows))
            .filter { windowIDs.contains($0.id) }
        guard !windows.isEmpty else { return }
        groupManager.createGroup(name: name, windows: windows)
        pickerWindow?.close()
    }

    func addSelectedWindows(_ windowIDs: [UUID], to groupID: UUID) {
        let windows = groupManager.ungroupedWindows.filter { windowIDs.contains($0.id) }
        if let pending = pendingReconnect, let first = windows.first {
            groupManager.reconnect(persisted: pending, to: first, in: groupID)
            pendingReconnect = nil
        } else {
            groupManager.add(windows: windows, to: groupID)
        }
        pickerWindow?.close()
    }

    func promptRenameGroup(_ group: RuntimeWindowGroup) {
        let alert = NSAlert()
        alert.messageText = "Rename Group"
        alert.informativeText = group.name
        let field = NSTextField(string: group.name)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        if runForegroundModal(alert) == .alertFirstButtonReturn {
            groupManager.renameGroup(group.id, to: field.stringValue)
        }
    }

    func promptRenameTab(_ window: ManagedCursorWindow) {
        let alert = NSAlert()
        alert.messageText = "Rename Tab"
        alert.informativeText = window.title
        let field = NSTextField(string: window.alias ?? window.displayName)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        if runForegroundModal(alert) == .alertFirstButtonReturn {
            groupManager.renameTab(window.id, alias: field.stringValue)
        }
    }

    func handleTabDrop(providers: [NSItemProvider], onto targetID: UUID?, in groupID: UUID) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.text.identifier, options: nil) { item, _ in
            let raw: String?
            if let data = item as? Data {
                raw = String(data: data, encoding: .utf8)
            } else {
                raw = item as? String
            }
            guard let raw, let moved = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
            Task { @MainActor in
                guard let destGroup = self.groupManager.groups.first(where: { $0.id == groupID }) else { return }
                let dest = targetID.flatMap { id in destGroup.windows.firstIndex(where: { $0.id == id }) } ?? destGroup.windows.count
                if let source = self.groupManager.group(containing: moved), source.id != groupID {
                    self.groupManager.moveWindow(moved, from: source.id, to: groupID, at: dest)
                } else {
                    self.groupManager.reorder(in: groupID, moving: moved, to: dest)
                }
            }
        }
        return true
    }

    func openNewCursorWindow() {
        guard let pid = discovery.cursorEditorApplications().first?.pid else {
            discovery.openCursor()
            return
        }
        discovery.activateCursor(pid: pid)
        let source = CGEventSource(stateID: .hidSystemState)
        func post(key: CGKeyCode, down: Bool) {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = [.maskCommand, .maskShift]
            event?.post(tap: .cghidEventTap)
        }
        post(key: 45, down: true) // N
        post(key: 45, down: false)
    }

    func resetSavedGroups() {
        groupStore.reset()
        for group in groupManager.groups {
            groupManager.ungroupAll(group.id)
        }
    }

    func applySettingsSideEffects() {
        applyAppAppearance()
        attention.applySettings(settingsStore.settings)
        hotKeys?.update(settings: settingsStore.settings)
        applyActivationPolicy()
        launchAtLogin.apply(enabled: settingsStore.settings.launchAtLogin)
        CSLog.debugEnabled = settingsStore.settings.debugLogging
        menuBar?.reload()
        groupManager.ensureTabRoomForAllGroups()
        realignPanels()
        objectWillChange.send()
    }

    func setShortcutRecording(_ isRecording: Bool) {
        hotKeys?.isSuspended = isRecording
    }

    func dumpAXTree(for window: ManagedCursorWindow) -> String {
        AXTreeInspector.dump(element: window.element)
    }

    private func beginWindowManagement() {
        permissionGranted = true
        onboardingWindow?.close()
        attachObservers()
        _ = groupManager.refreshFromAccessibility()
        let persisted = groupStore.load()
        if !persisted.isEmpty {
            groupManager.restore(persisted: persisted, live: groupManager.ungroupedWindows)
        }
        if groupManager.groups.isEmpty, persisted.isEmpty {
            showWindowPicker(addingTo: nil)
        }
        startAttentionForAll()
        realignPanels()
        menuBar?.reload()
    }

    private func checkPermission() {
        let trusted = permissionManager.isTrusted
        NSLog("CursorStack: accessibility trusted=%@", trusted ? "yes" : "no")
        if trusted && !permissionGranted {
            permissionTimer?.invalidate()
            beginWindowManagement()
        }
        permissionGranted = trusted
        if trusted {
            menuBar?.reload()
        }
    }

    private func attachObservers() {
        observer.stopAll()
        for app in discovery.cursorApplications() {
            observer.observe(pid: app.pid, appElement: accessibility.applicationElement(pid: app.pid))
        }
    }

    private func reconcile() {
        guard permissionGranted, !sessionSuspended else { return }
        attachObservers()
        _ = groupManager.refreshFromAccessibility()
        startAttentionForAll()
        realignPanels()
        menuBar?.reload()
    }

    private func startAttentionForAll() {
        let grouped = groupManager.groups.flatMap(\.windows)
        let groupedIDs = Set(grouped.map(\.id))
        attention.prune(keeping: groupedIDs)
        for window in grouped {
            attention.start(window: window)
        }
    }

    private func realignPanels(refreshTabs: Bool = true) {
        let showChrome = shouldShowChrome
        for group in groupManager.groups {
            if tabPanels[group.id] == nil {
                guard showChrome, !group.isMinimized else { continue }
                tabPanels[group.id] = GroupTabPanelController(group: group, app: self)
            }
            if group.isMinimized || !showChrome {
                tabPanels[group.id]?.setHidden(true)
                continue
            }
            tabPanels[group.id]?.setHidden(false)
            let frame = group.activeWindow?.frame ?? group.synchronizedFrame
            tabPanels[group.id]?.align(
                to: frame,
                position: settingsStore.settings.effectiveTabBarPosition,
                thickness: settingsStore.settings.tabBarThickness
            )
            if refreshTabs {
                tabPanels[group.id]?.refreshContent()
            }
            tabPanels[group.id]?.followFrontmostApp(raise: true)
        }
        for id in tabPanels.keys where !groupManager.groups.contains(where: { $0.id == id }) {
            tabPanels[id]?.close()
            tabPanels[id] = nil
        }
    }

    private var shouldShowChrome: Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        if discovery.isCursor(front) {
            return true
        }
        guard front.processIdentifier == NSRunningApplication.current.processIdentifier else {
            return false
        }
        if Date() < keepChromeVisibleUntil {
            return true
        }
        return !hasVisibleAuxiliaryWindow
    }

    private var hasVisibleAuxiliaryWindow: Bool {
        [
            settingsWindow,
            pickerWindow,
            groupOrganizerWindow,
            onboardingWindow,
            inspectorWindow,
            labWindow,
        ].contains { $0?.isVisible == true }
    }

    private func handleAXEvent(pid: pid_t, element: AXUIElement, notification: String) {
        guard !sessionSuspended else { return }
        let moved = kAXMovedNotification as String
        let resized = kAXResizedNotification as String
        let created = kAXWindowCreatedNotification as String
        let destroyed = kAXUIElementDestroyedNotification as String
        let focused = kAXFocusedWindowChangedNotification as String
        let mainChanged = kAXMainWindowChangedNotification as String
        let titled = kAXTitleChangedNotification as String
        let miniaturized = kAXWindowMiniaturizedNotification as String
        let deminiaturized = kAXWindowDeminiaturizedNotification as String

        switch notification {
        case moved, resized:
            if tabPanels.values.contains(where: \.isUserMoving) {
                return
            }
            groupManager.handleFrameChange(pid: pid, element: element)
            realignPanels(refreshTabs: false)
            return
        case created:
            groupManager.refreshFromAccessibility()
        case destroyed:
            groupManager.handleWindowClosed(element: element)
        case focused, mainChanged:
            groupManager.handleFocusChange(pid: pid, element: element)
        case titled:
            groupManager.refreshFromAccessibility()
        case miniaturized:
            groupManager.handleMiniaturize(element: element, minimized: true)
        case deminiaturized:
            groupManager.handleMiniaturize(element: element, minimized: false)
        default:
            break
        }
        realignPanels(refreshTabs: true)
        menuBar?.reload()
    }

    private func notifyIfNeeded(window: ManagedCursorWindow) {
        guard settingsStore.settings.sendNotifications else { return }
        guard let group = groupManager.group(containing: window.id) else { return }
        let selected = group.activeWindowID == window.id
        if selected {
            guard settingsStore.settings.notifyForSelectedTab else { return }
            if NSApp.isActive, !settingsStore.settings.notifyWhenFrontmost { return }
        }
        notifications.notify(window: window, groupID: group.id, sound: settingsStore.settings.notificationSound)
    }

    private func promptForNewWindow(_ window: ManagedCursorWindow) {
        guard !newWindowPrompted.contains(window.id) else { return }
        newWindowPrompted.insert(window.id)
        if settingsStore.settings.autoAddNewWindows, let group = groupManager.preferredGroup() {
            groupManager.add(windows: [window], to: group.id)
            return
        }

        let alert = NSAlert()
        alert.messageText = "New window detected"
        alert.informativeText = window.displayName
        if let group = groupManager.preferredGroup() {
            alert.addButton(withTitle: "Add to \(group.name)")
        }
        alert.addButton(withTitle: "New Group")
        alert.addButton(withTitle: "Ignore")
        let response = runForegroundModal(alert)
        if response == .alertFirstButtonReturn, let group = groupManager.preferredGroup() {
            groupManager.add(windows: [window], to: group.id)
        } else if (groupManager.preferredGroup() == nil && response == .alertFirstButtonReturn) ||
                    (groupManager.preferredGroup() != nil && response == .alertSecondButtonReturn) {
            groupManager.createGroup(name: window.displayName, windows: [window])
        }
    }

    /// `runModal()` will sit behind Cursor unless this app is active first.
    @discardableResult
    private func runForegroundModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        let previousPolicy = NSApp.activationPolicy()
        if previousPolicy != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.window.collectionBehavior.insert(.moveToActiveSpace)
        alert.window.hidesOnDeactivate = false
        // Above Cursor and above the floating tab bar, which is what hid the rename field.
        alert.window.level = .modalPanel
        alert.window.orderFrontRegardless()
        let response = alert.runModal()
        if previousPolicy != .regular {
            NSApp.setActivationPolicy(previousPolicy)
        }
        return response
    }

    private func observeSparkleUpdates() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(sparkleDidFindUpdate),
            name: .SUUpdaterDidFindValidUpdate,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(sparkleDidNotFindUpdate),
            name: .SUUpdaterDidNotFindUpdate,
            object: nil
        )
    }

    @objc private func sparkleDidFindUpdate() {
        updateAvailable = true
    }

    @objc private func sparkleDidNotFindUpdate() {
        updateAvailable = false
    }

    private func applyActivationPolicy() {
        NSApp.setActivationPolicy(settingsStore.settings.showDockIcon ? .regular : .accessory)
        menuBar?.reload()
    }

    private func applyAppAppearance() {
        switch settingsStore.settings.effectiveAppAppearance {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func continueFromOnboarding() {
        recheckAccessibilityPermission()
        guard permissionGranted else {
            explainAccessibilityStillDenied()
            return
        }
    }

    func recheckAccessibilityPermission() {
        checkPermission()
    }

    private func explainAccessibilityStillDenied() {
        let path = Bundle.main.bundleURL.path
        let alert = NSAlert()
        alert.messageText = "macOS still hasn’t given this copy access"
        alert.informativeText = """
        macOS can show CursorStack as On while still blocking this copy. That happens when leftover Accessibility entries from older builds (Debug vs signed) are still in the list.

        Click Reset & Re-add, then in the Accessibility list click +, choose this app, turn the switch on, and quit CursorStack:

        \(path)
        """
        alert.addButton(withTitle: "Reset & Re-add")
        alert.addButton(withTitle: "OK")
        if alert.runModal() == .alertFirstButtonReturn {
            repairAccessibilityTrust()
        }
    }

    func repairAccessibilityTrust() {
        _ = AppInstall.clearQuarantine()
        _ = AppInstall.resetAccessibilityApproval()
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        permissionManager.openSystemSettings()
        let alert = NSAlert()
        alert.messageText = "Add this CursorStack copy"
        alert.informativeText = "CursorStack was removed from the Accessibility list. Click +, select the CursorStack.app highlighted in Finder, turn the switch on, then quit and reopen CursorStack."
        alert.addButton(withTitle: "Quit CursorStack")
        alert.addButton(withTitle: "OK")
        if alert.runModal() == .alertFirstButtonReturn {
            NSApp.terminate(nil)
        }
    }

    private func showOnboarding() {
        if let onboardingWindow, onboardingWindow.isVisible {
            onboardingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            recheckAccessibilityPermission()
            return
        }

        let hosted = NSHostingController(rootView: OnboardingView(app: self))
        hosted.sizingOptions = [.preferredContentSize]

        let openSettings = NSButton(
            title: "Open Accessibility Settings",
            target: self,
            action: #selector(openAccessibilityFromOnboarding)
        )
        openSettings.bezelStyle = .rounded
        openSettings.controlSize = .large
        openSettings.font = NSFont.systemFont(ofSize: 15, weight: .semibold)

        let recheck = NSButton(
            title: "I’ve granted it",
            target: self,
            action: #selector(recheckAccessibilityFromOnboarding)
        )
        recheck.bezelStyle = .rounded
        recheck.controlSize = .large
        recheck.keyEquivalent = "\r"
        recheck.font = NSFont.systemFont(ofSize: 15, weight: .semibold)

        let repair = NSButton(
            title: "Reset & Re-add",
            target: self,
            action: #selector(repairAccessibilityFromOnboarding)
        )
        repair.bezelStyle = .rounded
        repair.controlSize = .large
        repair.font = NSFont.systemFont(ofSize: 15, weight: .regular)

        let buttons = NSStackView(views: [openSettings, recheck, repair])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        buttons.alignment = .centerY

        let stack = NSStackView(views: [hosted.view, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 28, bottom: 24, right: 28)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            openSettings.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            recheck.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            repair.heightAnchor.constraint(greaterThanOrEqualToConstant: 32)
        ])

        container.layoutSubtreeIfNeeded()
        let fitted = stack.fittingSize
        let windowSize = NSSize(width: 560, height: max(fitted.height, 420))

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to CursorStack"
        window.contentView = container
        window.setContentSize(windowSize)
        window.contentMinSize = NSSize(width: 480, height: 360)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        onboardingWindow = window
        requestAccessibility()
    }

    @objc private func openAccessibilityFromOnboarding() {
        requestAccessibility()
    }

    @objc private func recheckAccessibilityFromOnboarding() {
        continueFromOnboarding()
    }

    @objc private func repairAccessibilityFromOnboarding() {
        repairAccessibilityTrust()
    }

    private func present(window: inout NSWindow?, title: String, size: NSSize, view: AnyView) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let hosted = NSHostingController(rootView: view)
        let newWindow = NSWindow(contentViewController: hosted)
        newWindow.title = title
        newWindow.setContentSize(size)
        newWindow.contentMinSize = NSSize(width: min(480, size.width), height: min(420, size.height))
        newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        newWindow.isReleasedWhenClosed = false
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window = newWindow
    }

    @objc private func workspaceWillSleep() {
        suspendSession()
    }

    @objc private func screenLocked() {
        suspendSession()
    }

    @objc private func screenUnlocked() {
        resumeSession()
    }

    @objc private func workspaceDidWake() {
        resumeSession()
    }

    private func suspendSession() {
        sessionSuspended = true
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        CSLog.general.info("Session suspended; pausing window reconcile")
    }

    private func resumeSession() {
        sessionSuspended = false
        startWakeRecovery()
    }

    private func startWakeRecovery() {
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let delays: [UInt64] = [
                400_000_000,
                800_000_000,
                1_500_000_000,
                2_500_000_000,
                4_000_000_000
            ]
            for delay in delays {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return }
                if self.sessionSuspended { return }
                switch self.groupManager.refreshFromAccessibility() {
                case .unavailable, .enumerated(0):
                    continue
                case .cursorMissing, .enumerated(_):
                    self.attachObservers()
                    self.startAttentionForAll()
                    self.realignPanels()
                    self.menuBar?.reload()
                    return
                }
            }
            if !self.sessionSuspended {
                self.reconcile()
            }
        }
    }

    @objc private func appLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              discovery.isCursor(app) else { return }
        reconcile()
    }

    @objc private func appTerminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              discovery.isCursor(app) else { return }
        reconcile()
    }

    @objc private func frontmostChanged() {
        guard !sessionSuspended else { return }
        if let front = NSWorkspace.shared.frontmostApplication,
           discovery.isCursor(front) {
            _ = groupManager.refreshFromAccessibility()
        }
        realignPanels()
    }

    func chromeDidMove(groupID: UUID, panelFrame: CGRect) {
        groupManager.moveGroup(groupID, matchingTabPanel: panelFrame)
    }

    func chromeMoveEnded() {
        realignPanels(refreshTabs: false)
        persistGroupsAfterPanelMove()
    }

    func persistGroupsAfterPanelMove() {
        groupStore.save(groupManager.persistableGroups(), allowingEmpty: groupManager.persistEmptyGroups)
    }

    func reconnectUnresolved(_ persisted: PersistedWindowReference, in groupID: UUID) {
        pickerTargetGroupID = groupID
        showWindowPicker(addingTo: groupID)
        pendingReconnect = persisted
    }

    func forgetUnresolved(_ persisted: PersistedWindowReference, in groupID: UUID) {
        if pendingReconnect?.id == persisted.id {
            pendingReconnect = nil
        }
        groupManager.forgetUnresolved(persisted.id, in: groupID)
    }

    func forgetAllUnresolved(in groupID: UUID) {
        pendingReconnect = nil
        groupManager.forgetAllUnresolved(in: groupID)
    }
}

extension ApplicationController: GroupManagerDelegate {
    func groupManager(_ manager: GroupManager, didCreate group: RuntimeWindowGroup) {
        realignPanels()
        startAttentionForAll()
        menuBar?.reload()
    }

    func groupManager(_ manager: GroupManager, didRemove groupID: UUID) {
        tabPanels[groupID]?.close()
        tabPanels[groupID] = nil
        menuBar?.reload()
    }

    func groupManagerNeedsPersistence(_ manager: GroupManager) {
        groupStore.save(manager.persistableGroups(), allowingEmpty: manager.persistEmptyGroups)
        realignPanels()
        menuBar?.reload()
        objectWillChange.send()
    }

    func groupManager(_ manager: GroupManager, didDetectNewWindow window: ManagedCursorWindow) {
        if manager.group(containing: window.id) == nil, !manager.groups.isEmpty {
            promptForNewWindow(window)
        }
        menuBar?.reload()
    }
}
