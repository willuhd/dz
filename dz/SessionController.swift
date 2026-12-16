//
//  SessionController.swift
//  dz
//
//  Owns whichever session is running and the window the client draws into.
//
//  One session at a time, in either role. dz is the same app on both machines,
//  so "host" and "client" are modes of this process, not different builds.
//

import Cocoa

/// The client's session window.
///
/// Fullscreen is this window's own borderless frame on the display, not a
/// separate Space with a titlebar. The green button and the controller's
/// shortcut both go through `toggleFullScreen(_:)`, so intercepting it here is
/// what keeps one fullscreen behaviour however it was asked for; a real native
/// fullscreen that somehow started is still allowed to leave through `super`.
final class SessionWindow: NSWindow {
    var onToggleFullScreen: (() -> Void)?
    /// True while the window is the borderless full-display frame, which is
    /// allowed to cover the menu bar's strip of the screen.
    var coversDisplay = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func toggleFullScreen(_ sender: Any?) {
        if styleMask.contains(.fullScreen) {
            super.toggleFullScreen(sender)
            return
        }
        if let onToggleFullScreen { onToggleFullScreen() }
        else { super.toggleFullScreen(sender) }
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        coversDisplay ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

final class SessionController: NSObject {
    static let shared = SessionController()

    enum Role: String {
        case host, client
    }

    private(set) var role: Role?
    /// Why the last attempt failed, for the popover to show.
    private(set) var lastError: String?
    private var host: HostSession?
    private var client: ClientSession?
    /// The window the client draws into. Read-only outside this file: an
    /// instrument measures the real window rather than a copy of one.
    private(set) var window: NSWindow?
    private var windowIsClosing = false
    /// Held separately so closing never has to message a window that AppKit
    /// has already taken apart.
    private(set) var streamView: StreamView?
    private var statsTimer: DispatchSourceTimer?
    /// Borderless fullscreen, with what it replaced kept so leaving restores
    /// the window exactly where and how it was.
    private var customFullScreen = false
    private var savedWindowFrame: NSRect?
    private var savedWindowStyleMask: NSWindow.StyleMask?
    private var savedPresentationOptions: NSApplication.PresentationOptions?
    /// The last shape the stream reported or a frame carried, so leaving
    /// fullscreen can re-fit the restored window to the current picture.
    private var currentStreamSize = NSSize(width: 16, height: 16)
    private(set) var activeHostID: String?
    private(set) var activeProfileName: String?
    private(set) var hostState: HostSessionState?

    /// Called when a session starts or stops so the menubar can update.
    var onChange: (() -> Void)?

    var isRunning: Bool { role != nil }

    var availableDisplays: [HostDisplay] { HostSession.availableDisplays() }

    var sessionSettings: StreamSettings? {
        if let client { return client.currentSettings }
        if let host { return host.currentSettings }
        return nil
    }

    /// Everything the popover needs to render the Remote tab.
    var snapshot: [String: Any] {
        var out: [String: Any] = ["role": role?.rawValue ?? "idle", "status": status]
        if let lastError { out["error"] = lastError }
        if let sessionSettings { out["settings"] = StreamProfile.json(sessionSettings) }
        if let activeHostID { out["hostId"] = activeHostID }
        if let activeProfileName { out["profileName"] = activeProfileName }
        if let hostState {
            out["hostState"] = hostState.json
            out["configured"] = hostState.configured
        }
        switch role {
        case .host:
            out["frames"] = host?.framesSent ?? 0
            out["packets"] = host?.packetsSent ?? 0
            out["bytes"] = host?.bytesSent ?? 0
            out["fps"] = host?.measuredFps ?? 0
            out["skipped"] = host?.framesSkipped ?? 0
            out["mbps"] = host?.measuredMbps ?? 0
            out["skippedIdentical"] = host?.skippedIdenticalCount ?? 0
            out["skippedBusy"] = host?.skippedBusyCount ?? 0
            out["effectiveFec"] = host?.currentFEC ?? 0
            out["received"] = host?.packetsSent ?? 0
            out["skippedCadence"] = host?.skippedCadenceCount ?? 0
        case .client:
            // What was decoded, and what the display actually showed. The panel
            // paints "Received" from receivedFps, so the presented pair travels
            // beside it rather than replacing it: the two are different numbers
            // and the page owns its own labels.
            out["frames"] = client?.framesDecoded ?? 0
            out["decoded"] = client?.framesDecoded ?? 0
            out["presented"] = client?.framesPresented ?? 0
            out["coalesced"] = client?.framesCoalesced ?? 0
            out["presentedFps"] = client?.presentedFps ?? 0
            out["coalescedFps"] = client?.coalescedFps ?? 0
            out["received"] = client?.packetsReceived ?? 0
            // The measured round trip, not a one-way latency: the panel used to
            // be handed the difference between two machines' clocks here.
            out["rttMs"] = client?.rttMs ?? 0
            out["rttPeakMs"] = client?.rttPeakMs ?? 0
            out["rttSamples"] = client?.rttSamples ?? 0
            out["videoResets"] = client?.videoResets ?? 0
            out["receivedFps"] = client?.receivedFps ?? 0
            if let counters = client?.linkCounters {
                out["dropped"] = counters.dropped
                out["repaired"] = counters.recovered
                out["gated"] = counters.gated
                out["gaps"] = counters.gaps
            }
            // The audio path: the host says which socket it is sending on,
            // and the playout's own counters are the only place a repair, a
            // given-up frame or a late one is visible. Same shape as the video
            // numbers above, and here rather than in the page because the page
            // is a generated document: this is the data the panel is handed.
            out["audioUDP"] = client?.hostState?.audioUDP == true
            if let audio = client?.audioPath {
                out["audioReceived"] = audio.received
                out["audioDelivered"] = audio.delivered
                out["audioRecovered"] = audio.recovered
                out["audioUnderruns"] = audio.underruns
                out["audioLate"] = audio.late
                out["audioBuffered"] = audio.buffered
                out["audioBlocks"] = audio.blocks
            }
            if let stats = client?.hostStats {
                out["sent"] = stats.packetsSent
                out["mbps"] = stats.mbps
                out["fps"] = stats.fps
                out["skipped"] = stats.framesSkipped
                out["targetFps"] = stats.targetFps
                out["effectiveFec"] = stats.fecOverhead ?? 0
                out["received"] = client?.packetsReceived ?? 0
            }
        case .none:
            break
        }
        return out
    }

    var status: String {
        guard let role else { return "Idle" }
        switch role {
        case .host:
            let f = host?.framesSent ?? 0
            let p = host?.packetsSent ?? 0
            return "Hosting: \(f) frames, \(p) packets"
        case .client:
            // Named as what they are: frames that reached the display, frames a
            // newer one replaced before they did, and frames the decoder refused.
            let p = client?.framesPresented ?? 0
            let c = client?.framesCoalesced ?? 0
            let d = client?.framesDropped ?? 0
            return "Connected: \(p) presented, \(c) coalesced, \(d) dropped"
        }
    }

    // MARK: - Host

    func startHosting(settings: StreamSettings, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        guard role == nil else { return }
        lastError = nil
        hostState = nil
        do {
            let session = try HostSession(settings: settings, displayID: displayID)
            // The session owns this closure, so capturing it strongly made a
            // cycle: stop() cleared the property and nothing was ever released.
            session.onStateChange = { [weak self, weak session] in
                DispatchQueue.main.async {
                    guard let session else { return }
                    self?.hostState = session.state
                    self?.onChange?()
                }
            }
            host = session
            role = .host
            onChange?()
            Task { [weak self] in
                do {
                    try await session.start()
                } catch {
                    await MainActor.run {
                        self?.present(error, title: "Could not start sharing")
                        self?.stop()
                    }
                }
            }
        } catch {
            present(error, title: "Could not start sharing")
        }
    }

    // MARK: - Client

    func connect(to address: String, settings: StreamSettings,
                 hostID: String? = nil, profileName: String? = nil) {
        guard role == nil else { return }
        lastError = nil
        activeHostID = hostID
        activeProfileName = profileName
        hostState = nil
        if let hostID { HostStore.shared.touch(hostID) }
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else {
            lastError = "Enter the other Mac's address first"
            onChange?()
            return
        }
        let clean = (try? settings.validated()) ?? settings
        // The connect goes off the main thread: a name that resolves but never
        // answers would otherwise hold the menubar and the panel until the
        // kernel gave up. The session itself is built on main, because its view
        // is AppKit.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let channel = try ControlChannel(host: address, port: 47901)
                DispatchQueue.main.async {
                    guard let self else { channel.close(); return }
                    guard self.role == nil else { channel.close(); return }
                    self.finishConnect(channel: channel, settings: clean)
                }
            } catch {
                DispatchQueue.main.async { self?.present(error, title: "Could not connect") }
            }
        }
    }

    /// Builds the session around a connection that is already established.
    private func finishConnect(channel: ControlChannel, settings: StreamSettings) {
        do {
            let session = try ClientSession(settings: settings, channel: channel)
            session.onStateChange = { [weak self, weak session] in
                DispatchQueue.main.async {
                    guard let session else { return }
                    self?.hostState = session.hostState
                    self?.onChange?()
                }
            }
            // A display switch or a resolution change changes the shape of
            // the picture. The view sees the decoded frames themselves, so the
            // window follows the resolution that actually arrived rather than
            // only the size last announced on the control channel.
            session.view.onStreamSizeChange = { [weak self] size in
                self?.applyStreamSize(size) ?? false
            }
            client = session
            role = .client
            startStatsWatch()
            showWindow(for: session.view, size: NSSize(width: settings.width, height: settings.height))
            session.start()
            onChange?()
        } catch {
            channel.close()
            present(error, title: "Could not connect")
        }
    }

    /// Who may change which display is shared.
    ///
    /// Exactly one end: the host that is sharing. It was both ends - the
    /// client's picker posted the same endpoint and the request travelled the
    /// control channel to rebuild the other Mac's capture under it - which is
    /// one owner too many. A viewer shows which display it is looking at and
    /// cannot change it. Read as a function of the role so the rule can be
    /// checked without a live session.
    static func maySwitchSharedDisplay(as role: Role?) -> Bool {
        role == .host
    }

    /// Switches which display this Mac shares, at the host's own request.
    ///
    /// The only caller is the host's picker (through `POST /api/display`); a
    /// client session has no counterpart, and the host ignores a viewer's
    /// request if one arrives on the wire.
    func switchSharedDisplay(_ id: CGDirectDisplayID) {
        host?.switchDisplay(to: id)
    }

    /// Applies a profile on the client. The host acknowledges the effective
    /// settings through hostState; the selected saved host is updated here so
    /// the next connection starts with the same profile.
    func updateSettings(_ settings: StreamSettings) {
        guard role == .client, let client else { return }
        let clean = (try? settings.validated()) ?? settings
        client.requestSettings(clean)
        if let id = activeHostID, var saved = HostStore.shared.find(id) {
            saved.settings = clean
            if let name = activeProfileName { saved.profileName = name }
            _ = HostStore.shared.update(saved)
        }
        onChange?()
    }

    /// Fullscreen, whether it is the borderless frame this controller owns or a
    /// native fullscreen Space left over from an older build.
    var isFullScreen: Bool {
        customFullScreen || (window?.styleMask.contains(.fullScreen) ?? false)
    }

    func toggleFullScreen() {
        guard let window else { return }
        if customFullScreen {
            leaveCustomFullScreen()
            return
        }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
            return
        }
        enterCustomFullScreen(window)
    }

    /// Brings the client window forward when the menubar icon is clicked and
    /// the window is on the Space the user is looking at. A window on another
    /// Space is left there: clicking the icon must not change desktops.
    func focusClientWindowIfOnCurrentSpace() {
        guard role == .client, let window,
              window.isVisible, !window.isMiniaturized, window.isOnActiveSpace else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if let view = streamView { window.makeFirstResponder(view) }
    }

    private func enterCustomFullScreen(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        savedWindowFrame = window.frame
        savedWindowStyleMask = window.styleMask
        savedPresentationOptions = NSApp.presentationOptions
        customFullScreen = true
        window.styleMask = [.borderless]
        window.hasShadow = false
        window.isMovable = false
        (window as? SessionWindow)?.coversDisplay = true
        window.setFrame(screen.frame, display: true)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if let view = streamView { window.makeFirstResponder(view) }
        // The menu bar and Dock still belong to the user: they slide away so the
        // picture gets the whole display, and come back when the pointer reaches
        // the edge. There is no titlebar to reveal instead.
        NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
    }

    private func leaveCustomFullScreen() {
        guard customFullScreen, let window else { return }
        restoreCustomFullScreen(window, restoreFrame: true, refocus: true)
    }

    private func restoreCustomFullScreen(_ window: NSWindow, restoreFrame: Bool, refocus: Bool) {
        guard customFullScreen else { return }
        customFullScreen = false
        (window as? SessionWindow)?.coversDisplay = false
        if let mask = savedWindowStyleMask { window.styleMask = mask }
        window.hasShadow = true
        window.isMovable = true
        if let options = savedPresentationOptions { NSApp.presentationOptions = options }
        if restoreFrame, let frame = savedWindowFrame {
            window.setFrame(frame, display: true)
        }
        savedWindowFrame = nil
        savedWindowStyleMask = nil
        savedPresentationOptions = nil
        if refocus {
            _ = applyStreamSize(currentStreamSize)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            if let view = streamView { window.makeFirstResponder(view) }
        }
    }

    /// Releases whatever the pointer is doing and leaves fullscreen, for the
    /// case where the session has captured the pointer and the user needs out.
    func escapeSessionWindow() {
        guard let client else { return }
        if isFullScreen { toggleFullScreen() }
        client.releasePointer()
    }

    func setProfileName(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        activeProfileName = clean
        if let id = activeHostID, var saved = HostStore.shared.find(id) {
            saved.profileName = clean
            _ = HostStore.shared.update(saved)
        }
        onChange?()
    }

    /// The window opens at the stream's shape and within the screen it lands
    /// on: a 5K stream is 3024 points wide, which is not a window anybody
    /// wants on a 1440-point display.
    private func fitted(_ size: NSSize, on screen: NSScreen? = nil) -> NSSize {
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame.size else { return size }
        let room = NSSize(width: visible.width * 0.72, height: visible.height * 0.82)
        let scale = min(1, min(room.width / max(size.width, 1), room.height / max(size.height, 1)))
        return NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    /// Gives the window the shape of the stream that is arriving.
    ///
    /// Called when the host reports a change of geometry and again when a
    /// decoded frame actually carries a new resolution. The window's width is
    /// the viewer's choice - it is how large they wanted the picture - so it is
    /// kept and the height is derived from the new shape; only a shape that
    /// does not fit the screen is scaled down, and the window stays where it
    /// was centred. In fullscreen the window is the screen's shape already: the
    /// view letterboxes inside it and the aspect below is the whole job.
    ///
    /// Returns whether the window was resized, because a resize draws the
    /// current frame itself. The view's frame-size callback uses that to avoid
    /// presenting the same frame twice, and to draw once when only the aspect
    /// changed (fullscreen).
    @discardableResult
    func applyStreamSize(_ size: NSSize) -> Bool {
        guard size.width > 1, size.height > 1 else { return false }
        currentStreamSize = size
        guard let window else { return false }
        window.contentAspectRatio = size
        guard !isFullScreen else { return false }

        let content = window.contentLayoutRect.size
        guard content.width > 1, content.height > 1 else { return false }
        var target = NSSize(width: content.width,
                            height: (content.width * size.height / size.width).rounded())
        if let room = (window.screen ?? NSScreen.main)?.visibleFrame.size {
            let chrome = max(0, window.frame.height - content.height)
            let roomForContent = NSSize(width: room.width, height: max(120, room.height - chrome))
            let scale = min(1, min(roomForContent.width / max(target.width, 1),
                                    roomForContent.height / max(target.height, 1)))
            if scale < 1 {
                target.width = (target.width * scale).rounded()
                target.height = (target.height * scale).rounded()
            }
        }
        var frame = window.frame
        let centre = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = window.frameRect(forContentRect: NSRect(origin: .zero, size: target)).size
        frame.origin = NSPoint(x: (centre.x - frame.width / 2).rounded(),
                               y: (centre.y - frame.height / 2).rounded())
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = min(max(frame.origin.x, visible.minX),
                                 max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = min(max(frame.origin.y, visible.minY),
                                 max(visible.minY, visible.maxY - frame.height))
        }
        let old = window.frame
        guard abs(frame.width - old.width) > 0.5 || abs(frame.height - old.height) > 0.5 else {
            return false
        }
        window.setFrame(frame, display: true)
        return true
    }

    func showWindow(for view: StreamView, size streamSize: NSSize) {
        let size = fitted(streamSize)
        currentStreamSize = streamSize
        let window = SessionWindow(contentRect: NSRect(origin: .zero, size: size),
                                   styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                   backing: .buffered, defer: false)
        window.title = "dz"
        window.onToggleFullScreen = { [weak self] in self?.toggleFullScreen() }
        // A window created in code is released when closed by default, which
        // is a release on top of the one ARC owns. Releasing it again while the
        // close is being handled is what faulted inside objc_release.
        window.isReleasedWhenClosed = false
        // Resizing keeps the stream's shape; the renderer letterboxes if the
        // window is ever made a different shape, such as in fullscreen.
        window.contentAspectRatio = streamSize
        // The green button routes through toggleFullScreen(_:) too, which the
        // window subclass intercepts; fullscreen is dz's own borderless frame.
        window.collectionBehavior.insert(.fullScreenPrimary)
        // AppKit animates a close with a transform animation whose teardown is
        // what crashed: the window was freed while that animation was still
        // being released. There is nothing to animate here anyway.
        window.animationBehavior = .none
        window.contentView = view
        streamView = view
        // Control-Option-F toggles fullscreen, Control-Option-R releases the
        // pointer and leaves it. Both are handled here, so the host never sees
        // them and the user always has a way out of a captured session.
        // Escape is deliberately not one of these: Command-Option-Escape is
        // force quit and Escape itself belongs to whatever is running.
        view.onLocalShortcut = { [weak self] code in
            guard let self else { return false }
            switch code {
            case 3:  // F: toggle fullscreen
                self.toggleFullScreen()
                return true
            case 15:  // R: release the pointer and leave fullscreen
                self.escapeSessionWindow()
                return true
            default:
                return false
            }
        }
        // The view takes focus for input; the window must not eat key events.
        window.makeFirstResponder(view)
        window.center()
        // A menubar app is not frontmost, so a window created in code opens
        // behind whatever the user was doing. Take focus explicitly.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.delegate = self
        self.window = window
    }

    // MARK: - file share

    /// The folder this Mac offers to the other one's agents. Nothing is
    /// shared until a folder is picked.
    var shareStatus: [String: Any] {
        ["folder": MCPServer.shareFolder ?? ""]
    }

    func updateShare() {
        onChange?()
    }

    // MARK: - Stop

    /// Turns the client's cumulative counters into the once-a-second rates
    /// the panel reads. The window title is left as the app's own "dz": the
    /// profile name and rates it used to draw there were debug output, not a
    /// title, and rewriting it every second was work nobody needed.
    private func startStatsWatch() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dz.stats"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, let client = self.client else { return }
            client.noteSecond()
        }
        timer.resume()
        statsTimer = timer
    }

    func stop() {
        statsTimer?.cancel()
        statsTimer = nil
        if customFullScreen, let window {
            restoreCustomFullScreen(window, restoreFrame: false, refocus: false)
        }
        host?.stop()
        client?.stop()
        host = nil
        client = nil
        role = nil
        activeHostID = nil
        activeProfileName = nil
        hostState = nil
        if !windowIsClosing { window?.orderOut(nil) }
        windowIsClosing = false
        streamView?.prepareForTeardown()
        streamView = nil
        window = nil
        onChange?()
    }

    private func present(_ error: Error, title: String) {
        lastError = title + ": " + String(describing: error)
        onChange?()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "\(error)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

extension SessionController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Nothing is released here. Dropping the last reference to a window
        // inside its own close notification frees it while AppKit is still
        // unwinding the close, which is what was taking the process down.
        windowIsClosing = true
        // The window is being taken apart by AppKit: restore the system chrome
        // this fullscreen took away, but do not message the dying window.
        if customFullScreen {
            if let options = savedPresentationOptions { NSApp.presentationOptions = options }
            customFullScreen = false
            savedPresentationOptions = nil
            savedWindowFrame = nil
            savedWindowStyleMask = nil
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Nothing here messages the window. It is already being taken
            // apart by AppKit, and asking it for its content view after the
            // close began is what faulted on the freed window.
            let view = self.streamView
            self.streamView = nil
            view?.prepareForTeardown()
            if self.role == .client { self.stop() }
            self.window = nil
        }
    }
}
