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
import CoreGraphics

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
    private var pointerTouchBarButton: NSButtonTouchBarItem?
    private static let pointerLockTouchBarItem = NSTouchBarItem.Identifier("com.willuhd.dz.pointerLock")
    private static let spacesTouchBarItem = NSTouchBarItem.Identifier("com.willuhd.dz.spaces")
    /// Held separately so closing never has to message a window that AppKit
    /// has already taken apart.
    private(set) var streamView: StreamView?
    /// Serializes teardown against the next bind/connect without blocking main.
    private let teardownGroup = DispatchGroup()
    /// The last shape the stream reported, so leaving fullscreen can refit the
    /// restored window to the picture that is actually arriving.
    private var currentStreamSize = NSSize(width: 16, height: 16)
    /// Invalidates an in-flight connect or host start when the session stops.
    private var sessionGeneration: UInt64 = 0
    private var statsTimer: DispatchSourceTimer?
    private(set) var activeHostID: String?
    private(set) var activeProfileName: String?
    private(set) var hostState: HostSessionState?
    /// The address and profile of the current client session, kept so a
    /// dropped control channel can be rebuilt without asking the user.
    private var activeAddress: String?
    private var activeSettings: StreamSettings?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectAttempt = 0
    private var reconnecting = false
    private var isStopping = false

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
        out["reconnecting"] = reconnecting
        if let screen = window?.screen ?? NSScreen.main {
            out["clientRefreshRate"] = screen.maximumFramesPerSecond
        }
        if let sessionSettings { out["settings"] = StreamProfile.json(sessionSettings) }
        if let activeHostID { out["hostId"] = activeHostID }
        if let activeProfileName { out["profileName"] = activeProfileName }
        if let hostState {
            out["hostState"] = hostState.json
            out["configured"] = hostState.configured
        }
        switch role {
        case .host:
            let c = host?.counters ?? HostCounters()
            out["frames"] = c.frames
            out["packets"] = c.packets
            out["bytes"] = c.bytes
            out["fps"] = c.fps
            out["skipped"] = c.skipped
            out["mbps"] = c.mbps
            out["skippedIdentical"] = host?.skippedIdenticalCount ?? 0
            out["skippedBusy"] = host?.skippedBusyCount ?? 0
            out["effectiveFec"] = host?.currentFEC ?? 0
            out["received"] = c.packets
            out["skippedCadence"] = host?.skippedCadenceCount ?? 0
            out["latency"] = c.latency.json
        case .client:
            // What was decoded, and what the display actually showed. The panel
            // paints "Received" from receivedFps, so the presented pair travels
            // beside it rather than replacing it: the two are different numbers
            // and the page owns its own labels.
            let c = client?.liveCounters ?? ClientCounters()
            out["frames"] = c.decoded
            out["decoded"] = c.decoded
            out["presented"] = c.presented
            out["coalesced"] = c.coalesced
            out["presentedFps"] = c.presentedFps
            out["coalescedFps"] = c.coalescedFps
            out["received"] = c.packets
            // The measured round trip, not a one-way latency: the panel used to
            // be handed the difference between two machines' clocks here.
            out["rttMs"] = client?.rttMs ?? 0
            out["rttPeakMs"] = client?.rttPeakMs ?? 0
            out["rttSamples"] = client?.rttSamples ?? 0
            out["videoResets"] = c.videoResets
            out["receivedFps"] = c.receivedFps
            out["latency"] = c.latency.json
            if let counters = client?.linkCounters {
                // dropped is the assembler total, including frames gated while
                // waiting for a keyframe. The panel shows true drops beside
                // gated so the two numbers do not describe the same frames.
                out["dropped"] = max(0, counters.dropped - counters.gated)
                out["repaired"] = counters.recovered
                out["gated"] = counters.gated
                out["gaps"] = counters.gaps
                out["dataReceived"] = counters.dataReceived
                out["erased"] = counters.erased
            }
            // The audio path: the host says which socket it is sending on,
            // and the playout's own counters are the only place a repair, a
            // given-up frame or a late one is visible. Same shape as the video
            // numbers above, and here rather than in the page because the page
            // is a generated document: this is the data the panel is handed.
            out["audioUDP"] = c.hostState?.audioUDP == true
            if let audio = client?.audioPath {
                out["audioReceived"] = audio.received
                out["audioDelivered"] = audio.delivered
                out["audioRecovered"] = audio.recovered
                out["audioUnderruns"] = audio.underruns
                out["audioLate"] = audio.late
                out["audioBuffered"] = audio.buffered
                out["audioBlocks"] = audio.blocks
            }
            if let stats = c.hostStats {
                out["sent"] = stats.packetsSent
                out["mbps"] = stats.mbps
                out["fps"] = stats.fps
                out["skipped"] = stats.framesSkipped
                out["targetFps"] = stats.targetFps
                out["effectiveFec"] = stats.fecOverhead ?? 0
                out["received"] = c.packets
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
            let c = host?.counters ?? HostCounters()
            return "Hosting: \(c.frames) frames, \(c.packets) packets"
        case .client:
            // Named as what they are: frames that reached the display, frames a
            // newer one replaced before they did, and frames the decoder refused.
            let c = client?.liveCounters ?? ClientCounters()
            return "Connected: \(c.presented) presented, \(c.coalesced) coalesced, \(c.dropped) dropped"
        }
    }

    // MARK: - Host

    func startHosting(settings: StreamSettings, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        guard role == nil else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnecting = false
        reconnectAttempt = 0
        isStopping = false
        activeAddress = nil
        activeSettings = nil
        let generation = sessionGeneration
        if teardownGroup.wait(timeout: .now()) == .timedOut {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                self.teardownGroup.wait()
                DispatchQueue.main.async {
                    guard self.sessionGeneration == generation else { return }
                    self.startHosting(settings: settings, displayID: displayID)
                }
            }
            return
        }
        lastError = nil
        hostState = nil
        sessionGeneration &+= 1
        do {
            let session = try HostSession(settings: settings, displayID: displayID)
            // The session owns this closure, so capturing it strongly made a
            // cycle: stop() cleared the property and nothing was ever released.
            session.onStateChange = { [weak self, weak session] in
                DispatchQueue.main.async {
                    guard let self, let session, self.host === session else { return }
                    self.hostState = session.state
                    self.onChange?()
                }
            }
            host = session
            role = .host
            do {
                try session.start()
            } catch {
                host = nil
                role = nil
                present(error, title: "Could not start sharing")
                return
            }
            onChange?()
        } catch {
            present(error, title: "Could not start sharing")
        }
    }

    // MARK: - Client

    func connect(to address: String, settings: StreamSettings,
                 hostID: String? = nil, profileName: String? = nil) {
        connectInternal(to: address, settings: settings, hostID: hostID,
                        profileName: profileName, reconnecting: false)
    }

    private func connectInternal(to address: String, settings: StreamSettings,
                                 hostID: String?, profileName: String?,
                                 reconnecting: Bool) {
        guard role == nil else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        self.reconnecting = reconnecting
        isStopping = false
        lastError = nil
        activeHostID = hostID
        activeProfileName = profileName
        activeAddress = address
        activeSettings = settings
        hostState = nil
        if let hostID { HostStore.shared.touch(hostID) }
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else {
            lastError = "Enter the other Mac's address first"
            activeHostID = nil
            activeProfileName = nil
            onChange?()
            return
        }
        let clean = (try? settings.validated()) ?? settings
        sessionGeneration &+= 1
        let generation = sessionGeneration
        let teardown = teardownGroup
        // The connect goes off the main thread: a name that resolves but never
        // answers would otherwise hold the menubar and the panel until the
        // kernel gave up. The session itself is built on main, because its view
        // is AppKit.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            teardown.wait()
            do {
                let channel = try Self.connectChannel(host: address, port: 47901)
                DispatchQueue.main.async {
                    guard let self else { channel.close(); return }
                    guard self.sessionGeneration == generation, self.role == nil else {
                        channel.close()
                        return
                    }
                    self.finishConnect(channel: channel, settings: clean)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.sessionGeneration == generation else { return }
                    self.activeHostID = nil
                    self.activeProfileName = nil
                    if self.reconnecting {
                        self.scheduleReconnect()
                    } else {
                        self.present(error, title: "Could not connect")
                    }
                }
            }
        }
    }

    /// The host may still be binding its listener when the first Connect is
    /// clicked, and the network route may still be settling. Retry the
    /// transient connect errors briefly before showing an error.
    private static func connectChannel(host: String, port: UInt16) throws -> ControlChannel {
        let retryable: Set<Int32> = [ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, ETIMEDOUT]
        var last: Error?
        for attempt in 0..<3 {
            do {
                // A tailnet/DERP handshake can take a second or more under
                // jitter. 1.5 s failed healthy connects and then showed a modal
                // error after the retries; four seconds still bounds a dead host.
                return try ControlChannel(host: host, port: port, timeout: 4)
            } catch let error as ControlError {
                last = error
                if case .connect(let code) = error, retryable.contains(code), attempt < 2 {
                    Thread.sleep(forTimeInterval: 0.25)
                    continue
                }
                throw error
            }
        }
        throw last ?? ControlError.connect(ETIMEDOUT)
    }

    /// The host's display and the requested resolution scale decide the
    /// window's first shape. Using the saved profile alone made the window
    /// open at one aspect and jump to the host's when the first frame arrived.
    private static func initialStreamSize(settings: StreamSettings, hostState: HostSessionState?) -> NSSize {
        if let state = hostState {
            if let display = state.displays.first(where: { $0.id == state.displayID }) ?? state.displays.first {
                let size = StreamSettings.scaledSize(displayWidth: display.width,
                                                     displayHeight: display.height,
                                                     resolutionScale: settings.resolutionScale)
                return NSSize(width: size.width, height: size.height)
            }
            return NSSize(width: state.settings.width, height: state.settings.height)
        }
        return NSSize(width: settings.width, height: settings.height)
    }

    /// Builds the session around a connection that is already established.
    private func finishConnect(channel: ControlChannel, settings: StreamSettings) {
        do {
            let session = try ClientSession(settings: settings, channel: channel)
            session.onStateChange = { [weak self, weak session] in
                DispatchQueue.main.async {
                    guard let self, let session, self.client === session else { return }
                    self.hostState = session.currentHostState()
                    self.onChange?()
                }
            }
            // A display switch or a resolution change changes the shape of
            // the picture. The view sees the decoded frames themselves, so the
            // window follows the resolution that actually arrived rather than
            // only the size last announced on the control channel.
            session.view.onStreamSizeChange = { [weak self] size in
                self?.applyStreamSize(size) ?? false
            }
            let keepWindow = reconnecting
            client = session
            role = .client
            reconnecting = false
            reconnectAttempt = 0
            session.onDisconnect = { [weak self, weak session] in
                guard let self, let session, self.client === session else { return }
                self.clientLostConnection()
            }
            startStatsWatch(client: session)
            session.beginReading()
            let generation = sessionGeneration
            // Wait for the host's first state off the main thread so opening
            // a session never freezes the panel.
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak session] in
                guard let self, let session else { return }
                let initial = session.waitForInitialHostState(timeout: 1.0)
                let initialSize = Self.initialStreamSize(settings: settings, hostState: initial)
                DispatchQueue.main.async {
                    guard self.sessionGeneration == generation, self.client === session else { return }
                    if keepWindow, let window = self.window {
                        let oldView = self.streamView
                        // Retire the old view before the new one installs the
                        // shared input tap; otherwise the old teardown stops
                        // the tap the new view just installed.
                        oldView?.prepareForTeardown()
                        session.view.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
                        session.view.autoresizingMask = [.width, .height]
                        window.contentView = session.view
                        self.streamView = session.view
                        window.contentAspectRatio = initialSize
                        window.makeFirstResponder(session.view)
                        session.start()
                        self.onChange?()
                    } else {
                        self.showWindow(for: session.view, size: initialSize)
                        session.start()
                        self.onChange?()
                    }
                }
            }
        } catch {
            channel.close()
            activeHostID = nil
            activeProfileName = nil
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
        let clean = (try? settings.validated()) ?? settings
        if role == .client, let client {
            client.requestSettings(clean)
            if let id = activeHostID, var saved = HostStore.shared.find(id) {
                saved.settings = clean
                if let name = activeProfileName { saved.profileName = name }
                _ = HostStore.shared.update(saved)
            }
        } else if role == .host, let host {
            host.applySettings(clean)
        }
        onChange?()
    }

    /// Real fullscreen, which is a native fullscreen Space with the system's
    /// own reveal at the top edge and its own ways out.
    var isFullScreen: Bool {
        window?.styleMask.contains(.fullScreen) ?? false
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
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

    /// Locks the client pointer for games (relative motion) or releases it.
    func togglePointerLock() {
        guard let view = streamView else { return }
        view.pointerCapture = view.pointerCapture == .locked ? .free : .locked
    }

    private func updatePointerTouchBar() {
        let locked = streamView?.pointerCapture == .locked
        pointerTouchBarButton?.title = locked ? "Release Pointer" : "Lock Pointer"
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
    /// view letterboxes inside it, so the window is left alone and the size is
    /// remembered for the exit.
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
        guard !isFullScreen else { return false }
        window.contentAspectRatio = size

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

    /// `show` is false only for the headless window-mode selftest: the real
    /// window object is built and torn down without ordering it on screen or
    /// activating dz, so running the gate never flashes a client window over
    /// the user's desktop.
    func showWindow(for view: StreamView, size streamSize: NSSize, show: Bool = true) {
        currentStreamSize = streamSize
        let size = fitted(streamSize)
        // Become regular before the window exists so the Touch Bar attaches
        // to a regular app and the window has dz's own menubar.
        NSApp.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "dz"
        // Keep the entire client window in SDR sRGB. A CAMetalLayer with no
        // explicit window colourspace could still participate in macOS EDR
        // headroom negotiation on an HDR-capable display, lifting SDR white
        // for every window on that screen.
        window.colorSpace = .sRGB
        // A window created in code is released when closed by default, which
        // is a release on top of the one ARC owns. Releasing it again while the
        // close is being handled is what faulted inside objc_release.
        window.isReleasedWhenClosed = false
        // Resizing keeps the stream's shape; the renderer letterboxes if the
        // window is ever made a different shape, such as in fullscreen.
        window.contentAspectRatio = streamSize
        window.collectionBehavior.insert(.fullScreenPrimary)
        // AppKit animates a close with a transform animation whose teardown is
        // what crashed: the window was freed while that animation was still
        // being released. There is nothing to animate here anyway.
        window.animationBehavior = .none
        window.contentView = view
        streamView = view
        view.onPointerCaptureChange = { [weak self] capture in
            self?.updatePointerTouchBar()
            self?.client?.setPointerLocked(capture == .locked)
        }
        let touchBar = NSTouchBar()
        touchBar.delegate = self
        touchBar.defaultItemIdentifiers = [Self.pointerLockTouchBarItem, Self.spacesTouchBarItem, .otherItemsProxy]
        window.touchBar = touchBar
        // The view takes focus for input; the window must not eat key events.
        window.makeFirstResponder(view)
        window.center()
        window.delegate = self
        self.window = window
        // A menubar app is not frontmost, so a window created in code opens
        // behind whatever the user was doing. Take focus explicitly only for a
        // real session; a headless test builds the same window unshown.
        if show {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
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
    private func startStatsWatch(client: ClientSession) {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dz.stats"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak client] in
            client?.noteSecond()
        }
        timer.resume()
        statsTimer = timer
    }

    /// The client's control channel died or went silent. Rebuild the session
    /// with the address and profile it was using, backing off on repeated
    /// failures so a host that is still asleep is not hammered.
    private func clientLostConnection() {
        guard role == .client, !isStopping else { return }
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard activeAddress != nil, activeSettings != nil else { return }
        reconnectWorkItem?.cancel()
        reconnecting = true
        let delay = min(5.0, 0.5 * pow(2.0, Double(reconnectAttempt)))
        reconnectAttempt += 1
        let work = DispatchWorkItem { [weak self] in self?.reconnectClient() }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        onChange?()
    }

    private func reconnectClient() {
        guard let address = activeAddress, let settings = activeSettings else { return }
        let hostID = activeHostID
        let profileName = activeProfileName
        // Rebuild the session without closing the client window: the old
        // session's sockets are retired in the background while the new one
        // connects, and finishConnect swaps the new view into the same window.
        let oldClient = client
        client = nil
        role = nil
        statsTimer?.cancel()
        statsTimer = nil
        hostState = nil
        if let oldClient {
            teardownGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                oldClient.stop()
                self?.teardownGroup.leave()
            }
        }
        connectInternal(to: address, settings: settings, hostID: hostID,
                        profileName: profileName, reconnecting: true)
    }

    func stop(wait: Bool = false) {
        isStopping = true
        reconnecting = false
        reconnectAttempt = 0
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        sessionGeneration &+= 1
        statsTimer?.cancel()
        statsTimer = nil
        let stoppingHost = host
        let stoppingClient = client
        host = nil
        client = nil
        role = nil
        activeHostID = nil
        activeProfileName = nil
        activeAddress = nil
        activeSettings = nil
        hostState = nil
        currentStreamSize = NSSize(width: 16, height: 16)
        if !windowIsClosing {
            window?.orderOut(nil)
            window?.touchBar = nil
        }
        windowIsClosing = false
        streamView?.prepareForTeardown()
        streamView = nil
        window = nil
        pointerTouchBarButton = nil
        NSApp.setActivationPolicy(.accessory)
        onChange?()
        guard stoppingHost != nil || stoppingClient != nil else {
            if wait { teardownGroup.wait() }
            return
        }
        teardownGroup.enter()
        let teardown = {
            stoppingHost?.stop()
            stoppingClient?.stop()
            self.teardownGroup.leave()
        }
        if wait || Thread.isMainThread == false {
            teardown()
        } else {
            DispatchQueue.global(qos: .userInitiated).async(execute: teardown)
        }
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

extension SessionController: NSTouchBarDelegate {
    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        makeTouchBarItem(identifier, remember: true)
    }

    /// Builds an item for tests without replacing the live button reference.
    func makeTouchBarItemForTesting(_ identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        makeTouchBarItem(identifier, remember: false)
    }

    private func makeTouchBarItem(_ identifier: NSTouchBarItem.Identifier, remember: Bool) -> NSTouchBarItem? {
        if identifier == Self.pointerLockTouchBarItem {
            let locked = streamView?.pointerCapture == .locked
            let item = NSButtonTouchBarItem(identifier: identifier,
                                            title: locked ? "Release Pointer" : "Lock Pointer",
                                            target: self,
                                            action: #selector(touchBarTogglePointerLock(_:)))
            item.customizationLabel = "Pointer Lock"
            item.isEnabled = true
            if remember { pointerTouchBarButton = item }
            return item
        }
        if identifier == Self.spacesTouchBarItem {
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.customizationLabel = "Mission Control"
            let view = SpacesTouchBarView(frame: NSRect(x: 0, y: 0, width: 140, height: 30))
            view.onTap = { [weak self] in self?.sendHostAction(.missionControl) }
            view.onSwipe = { [weak self] direction in self?.sendHostSpace(direction) }
            item.view = view
            return item
        }
        return nil
    }

    @objc private func touchBarTogglePointerLock(_ sender: Any?) {
        togglePointerLock()
    }

    private func sendHostAction(_ action: HostAction) {
        client?.sendHostAction(action)
    }

    /// Sends a normal Control-Left/Right chord through the client's input path.
    /// The arrow carries the same Fn and numeric-pad flags a real arrow key
    /// carries; without them macOS treats the synthetic chord as plain arrows.
    private func sendHostSpace(_ direction: Int) {
        guard let view = streamView else { return }
        let control = CGEventFlags.maskControl.rawValue
        let arrowFlags = CGEventFlags.maskControl.rawValue
            | CGEventFlags.maskSecondaryFn.rawValue
            | CGEventFlags.maskNumericPad.rawValue
        let arrow: UInt16 = direction > 0 ? 124 : 123
        func send(_ kind: InputEvent.Kind, code: UInt16, flags: UInt64) {
            var event = InputEvent(kind: kind)
            event.code = code
            event.flags = flags
            event.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
            view.onInput?(event)
        }
        send(.flagsChanged, code: 59, flags: control)
        send(.keyDown, code: arrow, flags: arrowFlags)
        send(.keyUp, code: arrow, flags: arrowFlags)
        send(.flagsChanged, code: 59, flags: 0)
    }
}

/// The Touch Bar control for Spaces and Mission Control. A click opens
/// Mission Control; a horizontal swipe moves one Space in that direction.
final class SpacesTouchBarView: NSView {
    var onTap: (() -> Void)?
    var onSwipe: ((Int) -> Void)?
    private var highlighted = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        allowedTouchTypes = [.direct]
        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick(_:)))
        click.buttonMask = 0
        click.allowedTouchTypes = [.direct]
        click.numberOfTouchesRequired = 1
        addGestureRecognizer(click)
        let pan = NSPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.buttonMask = 0
        pan.allowedTouchTypes = [.direct]
        pan.numberOfTouchesRequired = 1
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 140, height: 30) }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(highlighted ? 0.28 : 0.12).setFill()
        path.fill()
        let title = "Mission Control" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = title.size(withAttributes: attributes)
        title.draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                               y: (bounds.height - size.height) / 2),
                   withAttributes: attributes)
    }

    @objc private func handleClick(_ sender: NSClickGestureRecognizer) {
        guard sender.state == .ended else { return }
        onTap?()
    }

    @objc private func handlePan(_ sender: NSPanGestureRecognizer) {
        switch sender.state {
        case .began:
            highlighted = true
        case .ended:
            highlighted = false
            let translation = sender.translation(in: self)
            guard abs(translation.x) >= 20, abs(translation.x) > abs(translation.y) else { return }
            onSwipe?(translation.x < 0 ? 1 : -1)
        case .cancelled, .failed:
            highlighted = false
        default:
            break
        }
    }
}



/// Native desktop actions performed on the host at the client's request.
/// Mission Control uses the Dock's own notification; Spaces post the same
/// Control-arrow chord a keyboard would, so macOS runs its normal animated
/// Space transition.
enum HostActions {
    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void

    private static let coreDockSendNotification: CoreDockSendNotificationFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let symbol = dlsym(handle, "CoreDockSendNotification") else { return nil }
        return unsafeBitCast(symbol, to: CoreDockSendNotificationFn.self)
    }()

    static func perform(_ action: HostAction) {
        switch action {
        case .missionControl: toggleMissionControl()
        }
    }

    static func toggleMissionControl() {
        coreDockSendNotification?("com.apple.expose.awake" as CFString, nil)
    }
}

extension SessionController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Nothing is released here. Dropping the last reference to a window
        // inside its own close notification frees it while AppKit is still
        // unwinding the close, which is what was taking the process down.
        windowIsClosing = true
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

    func windowDidExitFullScreen(_ notification: Notification) {
        // AppKit restores the pre-fullscreen frame. If the stream changed shape
        // while fullscreen, that frame still has the old aspect; refit it to
        // the picture that is actually arriving now.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            _ = self.applyStreamSize(self.currentStreamSize)
            self.streamView?.enforceSDRPresentation()
            if let view = self.streamView { window.makeFirstResponder(view) }
        }
    }
}
