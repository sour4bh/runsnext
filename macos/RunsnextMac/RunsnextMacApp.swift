import AppKit
import RunsnextClient
import SwiftUI
import UserNotifications

@main
struct RunsnextMacApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = MacApplication()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class MacApplication: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let store = MacStore()
    private let notifications = MacNotifications()
    private var menu: MenuPanelController?
    private var item: NSStatusItem?
    private var workspaceWindow: NSWindow?
    private var popoverOpen = false
    private var wakeObserver: NSObjectProtocol?
    private var wakeSyncTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        CrashReporting.start()
        UNUserNotificationCenter.current().delegate = self
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "bolt.horizontal.circle",
                                           accessibilityDescription: "runsnext")
        statusItem.button?.toolTip = "runsnext"
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))
        item = statusItem
        menu = MenuPanelController(item: statusItem, content: { [weak self] _ in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(MenuContentView(
                store: store,
                openWorkspace: { [weak self] in self?.openWorkspace() },
                openSettings: { [weak self] in self?.showSettings() },
                showDetails: { [weak self] id in self?.openWorkspace(buildID: id) },
                closePanel: { [weak self] in self?.menu?.close() }
            ))
        }, openChanged: { [weak self] open in
            self?.popoverOpen = open
            self?.syncVisibility()
        })
        installMenus()
        store.accountDidLoad = { [weak self] in
            guard let self else { return }
            Task { await self.notifications.inspect(store: self.store) }
        }
        store.presentationDidChange = { [weak self] presentation in
            self?.updateStatusItem(for: presentation)
        }
        store.menuBarIconStyleDidChange = { [weak self] in
            guard let self else { return }
            self.updateStatusItem(for: self.store.presentation)
        }
        store.restoreSession()
        updateStatusItem(for: store.presentation)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleWakeSync()
            }
        }
        #if DEBUG
        if MacStore.demoScenario != nil, let appearance = MacStore.launchValue(after: "--appearance") {
            NSApp.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
        }
        if MacStore.demoScenario != nil, ProcessInfo.processInfo.arguments.contains("--open-settings") { showSettings() }
        // `--open-workspace` with `--workspace-section activity`, `--workspace-project <id>` or
        // `--workspace-build <id>` opens a given workspace screen for demo screenshots.
        if MacStore.demoScenario != nil, ProcessInfo.processInfo.arguments.contains("--open-workspace") {
            if MacStore.launchValue(after: "--workspace-section") == "activity" { store.section = .activity }
            openWorkspace(buildID: MacStore.launchValue(after: "--workspace-build"))
            // `--snapshot-workspace <path>` draws the window into a PNG and quits, so a screenshot
            // does not depend on where the window server shows the window.
            if let path = MacStore.launchValue(after: "--snapshot-workspace") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    self?.snapshotWorkspace(to: path)
                    NSApp.terminate(nil)
                }
            }
        }
        if MacStore.demoScenario != nil, ProcessInfo.processInfo.arguments.contains("--open-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.menu?.open() }
        }
        #endif
    }

    private func updateStatusItem(for presentation: WorkspacePresentation) {
        guard let item else { return }
        MenuBarIconRenderer.apply(store.menuBarIconStyle, status: MenuBarStatus(presentation), to: item)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWorkspace()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let buildID = urls.compactMap(SafeLink.buildID).first { openWorkspace(buildID: buildID) }
    }

    func applicationDidHide(_ notification: Notification) {
        syncVisibility()
    }

    func applicationDidUnhide(_ notification: Notification) {
        syncVisibility()
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        menu?.toggle()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { syncVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { syncVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { syncVisibility() }

    func windowWillClose(_ notification: Notification) {
        workspaceWindow = nil
        NSApp.setActivationPolicy(.accessory)
        syncVisibility()
    }

    private func openWorkspace(buildID: String? = nil) {
        if let buildID { store.openBuild(buildID) }
        NSApp.setActivationPolicy(.regular)
        if let workspaceWindow {
            if workspaceWindow.isMiniaturized { workspaceWindow.deminiaturize(nil) }
            workspaceWindow.makeKeyAndOrderFront(nil)
        } else {
            let view = MacWorkspaceView(store: store, notifications: notifications)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "runsnext"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.minSize = NSSize(width: 660, height: 480)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 860, height: 620))
            window.setFrameAutosaveName("runsnext-workspace")
            window.delegate = self
            workspaceWindow = window
            window.makeKeyAndOrderFront(nil)
        }
        menu?.close()
        NSApp.activate()
        syncVisibility()
    }

    @objc private func showWorkspace() { openWorkspace() }

    #if DEBUG
    private func snapshotWorkspace(to path: String) {
        guard let window = workspaceWindow else { return }
        let windows = [window] + (window.attachedSheet.map { [$0] } ?? [])
        for (index, window) in windows.enumerated() {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let target = index == 0 ? path : path.replacingOccurrences(of: ".png", with: "-sheet.png")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: target))
        }
    }
    #endif

    @objc private func checkForUpdates() {
        Task { await MacAppUpdate.checkAndReport(store.updates) }
    }

    @objc private func showSettings() {
        store.section = .settings
        openWorkspace()
    }

    private func installMenus() {
        let mainMenu = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu(title: "runsnext")
        let open = applicationMenu.addItem(withTitle: "Open Workspace", action: #selector(showWorkspace), keyEquivalent: "o")
        open.target = self
        let settings = applicationMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        let updateCheck = applicationMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateCheck.target = self
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "Hide runsnext", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        applicationMenu.addItem(withTitle: "Quit runsnext", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        applicationItem.submenu = applicationMenu
        mainMenu.addItem(applicationItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = mainMenu
    }

    private func syncVisibility() {
        var windowVisible = workspaceWindow.map {
            $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
        } ?? false
        #if DEBUG
        // A snapshot draws the window whether or not the window server shows it.
        if workspaceWindow != nil, MacStore.launchValue(after: "--snapshot-workspace") != nil { windowVisible = true }
        #endif
        store.updateVisibility(windowVisible: windowVisible, popoverVisible: popoverOpen)
    }

    private func scheduleWakeSync() {
        wakeSyncTask?.cancel()
        wakeSyncTask = Task { @MainActor [weak self] in
            // Wait briefly for network interfaces to re-associate after wake before checking ETag.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.store.syncForMenuBar()
        }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await notifications.receivedToken(deviceToken, store: store) }
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        notifications.registrationFailed()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        store.receivedPush(for: userInfo["buildId"] as? String)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await store.receivedPush(for: notification.request.content.userInfo["buildId"] as? String)
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let id = response.notification.request.content.userInfo["buildId"] as? String else { return }
        await openWorkspace(buildID: id)
    }
}
