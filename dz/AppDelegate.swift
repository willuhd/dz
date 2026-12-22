import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var popVC: PopoverVC!

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("menubar-mcp")
        NSApp.setActivationPolicy(.accessory)
        // load menubar icon: MenuIcon.png is the template (Finder icon is the
        // Icon Composer AppIcon.icon, separate). Fall back to an arrow if missing.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let path = Bundle.main.path(forResource: "MenuIcon", ofType: "png"),
           let img = NSImage(contentsOfFile: path) {
            let sized = NSImage(size: NSSize(width: 18, height: 18))
            sized.lockFocus()
            NSGraphicsContext.current?.imageInterpolation = .high
            img.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            sized.unlockFocus()
            sized.isTemplate = true
            statusItem.button?.image = sized
        } else {
            statusItem.button?.title = "➤"
        }
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        installMenus()
        popVC = PopoverVC()
        popover = NSPopover()
        popover.contentViewController = popVC
        popover.behavior = .transient
        popover.animates = true
        // Build the web view now; every show takes its size from the
        // controller's preferredContentSize, which keeps it across appearances.
        _ = popVC.view

        // Permissions are prompted from the popover's grant button, never on launch.
        let refreshUI = { [weak self] in
            DispatchQueue.main.async { self?.popVC.refresh(force: false) }
        }
        MCPServer.shared.onStateChange = refreshUI
        ForegroundCoordinator.shared.onChange = refreshUI
        // Starting or stopping a session changes what the popover shows, and
        // nothing was pushing that.
        SessionController.shared.onChange = refreshUI
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.popVC.refresh(force: false) }
        MCPServer.bindAll = MCPServer.expose
        MCPServer.shared.start(port: MCPServer.shared.port)
        SessionController.shared.updateShare()
        installHighDynamicRangePolicyObservers()
        clog("launched, MCP on 127.0.0.1:\(MCPServer.shared.port)")
    }

    /// macOS 26 asks applications to suppress HDR content while system UI
    /// overlays a fullscreen presentation, then tells them when that ends.
    /// dz's stream is SDR-only: answer both requests by re-stating SDR and
    /// drawing a fresh frame, never by restoring an extended-range state.
    private func installHighDynamicRangePolicyObservers() {
        guard #available(macOS 26.0, *) else { return }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(systemShouldBeginSuppressingHDR(_:)),
                           name: NSApplication.ShouldBeginSuppressingHighDynamicRangeContent.name,
                           object: nil)
        center.addObserver(self, selector: #selector(systemShouldEndSuppressingHDR(_:)),
                           name: NSApplication.ShouldEndSuppressingHighDynamicRangeContent.name,
                           object: nil)
    }

    @objc private func systemShouldBeginSuppressingHDR(_ notification: Notification) {
        DispatchQueue.main.async {
            SessionController.shared.streamView?.enforceSDRPresentation()
        }
    }

    @objc private func systemShouldEndSuppressingHDR(_ notification: Notification) {
        DispatchQueue.main.async {
            SessionController.shared.streamView?.enforceSDRPresentation()
        }
    }

    /// The main menu exists so key equivalents work, and so the client window
    /// can be a regular app: a native fullscreen Space reveals the menu bar of
    /// the active app at the top edge, and an accessory app has none to reveal.
    private func installMenus() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let about = NSMenuItem(title: "About dz", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        about.target = NSApp
        appMenu.addItem(about)
        appMenu.addItem(.separator())
        let hide = NSMenuItem(title: "Hide dz", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hide.target = NSApp
        appMenu.addItem(hide)
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        hideOthers.target = NSApp
        appMenu.addItem(hideOthers)
        let showAll = NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        showAll.target = NSApp
        appMenu.addItem(showAll)
        appMenu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit dz", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        main.addItem(appItem)

        let edit = NSMenu(title: "Edit")
        let items: [(String, Selector, String)] = [
            ("Undo", Selector(("undo:")), "z"),
            ("Redo", Selector(("redo:")), "Z"),
            ("Cut", #selector(NSText.cut(_:)), "x"),
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]
        for (title, action, key) in items {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = nil
            edit.addItem(item)
        }
        let editItem = NSMenuItem()
        editItem.submenu = edit
        main.addItem(editItem)

        let view = NSMenu(title: "View")
        let full = NSMenuItem(title: "Enter Full Screen", action: #selector(toggleFullScreenFromMenu),
                              keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.control, .command]
        full.target = self
        view.addItem(full)
        let lock = NSMenuItem(title: "Lock Pointer", action: #selector(togglePointerLockFromMenu),
                              keyEquivalent: "l")
        lock.keyEquivalentModifierMask = [.control, .option]
        lock.target = self
        view.addItem(lock)
        let viewItem = NSMenuItem()
        viewItem.submenu = view
        main.addItem(viewItem)

        NSApp.mainMenu = main
    }

    @objc private func toggleFullScreenFromMenu() {
        SessionController.shared.toggleFullScreen()
    }

    @objc private func togglePointerLockFromMenu() {
        SessionController.shared.togglePointerLock()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleFullScreenFromMenu) {
            menuItem.title = SessionController.shared.isFullScreen ? "Exit Full Screen" : "Enter Full Screen"
            return SessionController.shared.window != nil
        }
        if menuItem.action == #selector(togglePointerLockFromMenu) {
            let locked = SessionController.shared.streamView?.pointerCapture == .locked
            menuItem.title = locked ? "Release Pointer" : "Lock Pointer"
            return SessionController.shared.window != nil
        }
        return true
    }

    /// Left click opens the lease popover; right click opens session control.
    /// As a client it also brings the session window forward when that window
    /// is on the Space the user is looking at - the menubar icon is the only
    /// piece of dz they can see when the window is behind something else.
    @objc func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showSessionMenu()
        } else {
            SessionController.shared.focusClientWindowIfOnCurrentSpace()
            togglePopover()
        }
    }

    // MARK: - session control

    private func showSessionMenu() {
        let menu = NSMenu()
        let controller = SessionController.shared

        if controller.isRunning {
            let status = NSMenuItem(title: controller.status, action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            menu.addItem(.separator())
            menu.addItem(withTitle: "Stop Session", action: #selector(stopSession), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: "Share This Mac", action: #selector(startHosting), keyEquivalent: "")
            menu.addItem(withTitle: "Connect to Host\u{2026}", action: #selector(connectToHost), keyEquivalent: "")
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit dz", action: #selector(quit), keyEquivalent: "q")
        for item in menu.items { item.target = self }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        // Detach again so the next left click opens the popover, not the menu.
        statusItem.menu = nil
    }

    @objc private func startHosting() {
        SessionController.shared.startHosting(settings: StreamProfile.load())
    }

    @objc private func connectToHost() {
        let alert = NSAlert()
        alert.messageText = "Connect to a Mac running dz"
        alert.informativeText = "Host name or address. The other machine needs dz sharing this Mac."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = "127.0.0.1"
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let address = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        SessionController.shared.connect(to: address, settings: StreamProfile.load())
    }

    @objc private func stopSession() {
        SessionController.shared.stop()
    }

    @objc private func quit() {
        SessionController.shared.stop()
        NSApp.terminate(nil)
    }

    @objc func togglePopover() {
        guard let btn = statusItem.button else { return }
        if popover.isShown { popover.close() }
        else {
            popVC.refresh(force: true)
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        }
    }
    /// The window is a session, not the app. Closing it leaves dz running in
    /// the menubar, which is the only way to reconnect.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Leaving through the app menu or the Dock takes the same teardown path
        // as the panel's Quit: stop the session, release capture/audio, then
        // close shells and the server.
        SessionController.shared.stop()
        // Shells outlive the app otherwise, holding a pty and a thread with no
        // one left to read it.
        TerminalStore.shared.closeAll()
        ForegroundCoordinator.shared.stop()
        MCPServer.shared.stop()
    }
}

