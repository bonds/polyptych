import AppKit
import CoreGraphics
import CVirtualDisplay
import Foundation
import IOSurface
import PolyptychCore
import QuartzCore
import ScreenCaptureKit

enum RelayError: LocalizedError {
    case virtualDisplayFailed
    case virtualScreenNotFound
    case noPhysicalScreen
    case noOverlayScreen
    case wrapperNotFound
    case dstBinaryNotFound
    case dstAlreadyRunning
    case displayArrangementFailed

    var errorDescription: String? {
        switch self {
        case .virtualDisplayFailed:
            return "CGVirtualDisplay creation or applySettings failed"
        case .virtualScreenNotFound:
            return "virtual display did not appear in NSScreen.screens"
        case .noPhysicalScreen:
            return "no physical NSScreen found"
        case .noOverlayScreen:
            return "no overlay screen selected"
        case .wrapperNotFound:
            return "dst-controller-wrapper not found (pass --wrapper)"
        case .dstBinaryNotFound:
            return "Don't Starve Together executable not found (pass --dst-path)"
        case .dstAlreadyRunning:
            return "Don't Starve Together is already running"
        case .displayArrangementFailed:
            return "could not restore the physical display arrangement"
        }
    }
}

private let displayReconfiguredNotification = Notification.Name("PolyptychDisplayReconfigured")

private func polyptychDisplayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    DispatchQueue.main.async {
        NotificationCenter.default.post(
            name: displayReconfiguredNotification,
            object: nil,
            userInfo: ["flags": flags.rawValue]
        )
    }
}

@MainActor
final class RelayAppDelegate: NSObject, NSApplicationDelegate {
    private let config: RelayConfig
    private let log: EventLog
    private var virtualDisplay: PolyptychVirtualDisplay?
    private var virtualDisplayID: CGDirectDisplayID?
    private var overlays: [OverlayWindow] = []
    private var capture: ScreenCaptureController?
    private var finished = false
    private var tornDown = false
    private var overlaysShown = false

    private struct SavedDisplayMode {
        var displayID: CGDirectDisplayID
        var mode: CGDisplayMode
        let name: String
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32
        var frame: CGRect
    }

    private var savedDisplayModes: [SavedDisplayMode] = []
    private var screenChangeWorkItem: DispatchWorkItem?
    private var lastScreenSignature = ""
    private var lastOverlaySignature = ""
    private var inputForwarder: InputForwarder?
    private var targetProcess: Process?
    private var focusTimer: DispatchSourceTimer?
    private var cursorTimer: DispatchSourceTimer?
    private var cursorHidden = false
    private var lastPointerActivity = CACurrentMediaTime()
    private var lastCursorLocation: CGPoint?

    init(config: RelayConfig, log: EventLog) {
        self.config = config
        self.log = log
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let target = config.isDstProfile ? "dst" : config.command.joined(separator: " ")
        log.log("launch target=\(target) duration=\(config.effectiveDuration)s overlay=\(config.overlaySelection.rawValue) level=\(config.overlayLevel.rawValue) side1x=\(config.side1x) queueDepth=\(config.queueDepth) minFPS=\(config.minFPS) hideCursorAfter=\(config.hideCursorAfter)s out=\(config.outDir)")
        logScreens("initial")
        Task { await self.run() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        finished = true
        teardown(terminateTarget: true)
    }

    private func run() async {
        do {
            try await runRelay()
        } catch {
            log.log("ERROR: \(error.localizedDescription)")
            finish()
        }
    }

    // MARK: - Relay

    private func runRelay() async throws {
        // Adding a CGVirtualDisplay makes WindowServer re-layout the existing
        // displays (in practice it inserts the virtual display to the right of
        // main and shifts the physical displays left). Record the user's
        // physical arrangement first so we can restore it and slice against it.
        var initialBounds: [CGDirectDisplayID: CGRect] = [:]
        for screen in physicalScreens(excluding: nil) {
            let id = DisplayInfo.displayID(for: screen)
            initialBounds[id] = CGDisplayBounds(id)
        }
        guard !initialBounds.isEmpty else {
            throw RelayError.noPhysicalScreen
        }
        var initialUnion = CGRect.null
        for bounds in initialBounds.values {
            initialUnion = initialUnion.union(bounds)
        }
        let renderScale = config.effectiveRenderScale
        let virtualWidth = config.virtualWidth ?? max(Int((initialUnion.width * renderScale).rounded()), 1)
        let virtualHeight = config.virtualHeight ?? max(Int((initialUnion.height * renderScale).rounded()), 1)
        log.log("initial physical bounds: \(initialBounds.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) union=\(initialUnion) renderScale=\(renderScale)")
        if config.side1x {
            // Remember the user's original HiDPI mode for every side display
            // before the virtual display is added. Adding the virtual display
            // can make DisplayLink reattach in 1x mode, and we still want to
            // restore the original mode on exit.
            for screen in physicalScreens(excluding: nil) {
                let id = DisplayInfo.displayID(for: screen)
                guard id != CGMainDisplayID(), screen.backingScaleFactor > 1.0,
                      let mode = CGDisplayCopyDisplayMode(id) else { continue }
                savedDisplayModes.append(SavedDisplayMode(
                    displayID: id,
                    mode: mode,
                    name: screen.localizedName,
                    vendor: CGDisplayVendorNumber(id),
                    model: CGDisplayModelNumber(id),
                    serial: CGDisplaySerialNumber(id),
                    frame: screen.frame
                ))
            }
        }

        log.log("creating virtual display \(virtualWidth)x\(virtualHeight)@\(config.virtualRefresh) hiDPI=\(config.virtualHiDPI)")
        guard let vd = PolyptychVirtualDisplay(
            width: UInt32(virtualWidth),
            height: UInt32(virtualHeight),
            refreshRate: config.virtualRefresh,
            hiDPI: config.virtualHiDPI,
            name: "Polyptych Virtual"
        ) else {
            throw RelayError.virtualDisplayFailed
        }
        virtualDisplay = vd
        let virtualID = vd.displayID
        virtualDisplayID = virtualID
        log.log("virtual display created id=\(virtualID) name=\(vd.name)")
        logScreens("after virtual display")

        guard await waitForScreen(id: virtualID, timeout: 5.0) != nil else {
            throw RelayError.virtualScreenNotFound
        }
        guard restorePhysicalArrangement(initialBounds, virtualID: virtualID) else {
            throw RelayError.displayArrangementFailed
        }
        guard let virtualScreen = await waitForScreen(id: virtualID, timeout: 3.0) else {
            throw RelayError.virtualScreenNotFound
        }
        log.log("virtual screen: \(DisplayInfo.describe(virtualScreen))")
        logScreens("virtual ready")

        if config.side1x {
            let prePhysical = physicalScreens(excluding: virtualID)
            let preOverlays = chooseOverlayScreens(prePhysical)
            for screen in preOverlays {
                applySide1x(to: screen)
            }
            if !savedDisplayModes.isEmpty {
                try? await Task.sleep(nanoseconds: 800_000_000)
                logScreens("after side 1x")
            }
        }

        let physical = physicalScreens(excluding: virtualID)
        guard !physical.isEmpty else {
            throw RelayError.noPhysicalScreen
        }
        let physicalUnion = DisplayInfo.unionRect(of: physical)
        log.log("physical screens=\(physical.count) union=\(physicalUnion)")

        let overlayScreens = chooseOverlayScreens(physical)
        if config.overlaySelection != .none && overlayScreens.isEmpty {
            throw RelayError.noOverlayScreen
        }

        inputForwarder = InputForwarder(path: config.inputFIFOPath, log: log)
        let virtualSize = virtualScreen.frame.size
        for screen in overlayScreens {
            let slice = sliceRect(for: screen, in: physicalUnion)
            let overlay = OverlayWindow(
                screen: screen,
                slice: slice,
                log: log,
                level: config.overlayLevel.nsLevel,
                initiallyVisible: false
            ) { [weak self] event in
                self?.forwardPointer(event, from: screen, physicalUnion: physicalUnion, virtualSize: virtualSize)
            } onActivity: { [weak self] in
                self?.notePointerActivity()
            }
            overlays.append(overlay)
            log.log("overlay displayID=\(overlay.displayID) screen=\(DisplayInfo.describe(screen)) slice=\(slice)")
        }

        lastOverlaySignature = overlayGeometrySignature(screens: overlayScreens, union: physicalUnion, virtualSize: virtualSize)
        installTargetFocusObserver()
        installScreenChangeObserver()
        startFocusTimer()
        updateTargetFocusVisibility(reason: "initial")
        if config.hideCursorAfter > 0 {
            startCursorTimer()
        }
        lastScreenSignature = screenSignature()

        let captureWidth = max(CGDisplayPixelsWide(virtualID), 1)
        let captureHeight = max(CGDisplayPixelsHigh(virtualID), 1)
        let capture = ScreenCaptureController(log: log)
        capture.activeProvider = { [weak self] in self?.overlaysShown ?? false }
        self.capture = capture
        try await capture.start(
            displayID: virtualID,
            width: captureWidth,
            height: captureHeight,
            minFPS: config.minFPS,
            queueDepth: config.queueDepth
        ) { [weak self] surface in
            self?.presentOnOverlays(surface: surface) ?? (CACurrentMediaTime(), 0)
        }

        log.log("capture started; launching target")
        try launchTargetProcess()
        activateTargetWhenAvailable(remaining: 160)
        let duration = config.effectiveDuration
        if duration > 0 {
            scheduleFinish(after: duration)
        }
    }

    // MARK: - Launching the target

    private func findWrapper() -> String? {
        if let explicit = config.wrapperPath {
            return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        let fm = FileManager.default
        var candidates: [String] = []
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for dir in path.split(separator: ":") {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("dst-controller-wrapper").path)
            }
        }
        let user = NSUserName()
        candidates.append("/etc/profiles/per-user/\(user)/bin/dst-controller-wrapper")
        candidates.append(NSHomeDirectory() + "/.nix-profile/bin/dst-controller-wrapper")
        candidates.append("/run/current-system/sw/bin/dst-controller-wrapper")
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    private func findDstBinary() -> String? {
        if let explicit = config.dstPath {
            return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        let fm = FileManager.default
        let relative = "steamapps/common/Don't Starve Together/dontstarve_steam.app/Contents/MacOS/dontstarve_steam"
        var roots = [NSHomeDirectory() + "/Library/Application Support/Steam"]
        let libraryFile = NSHomeDirectory() + "/Library/Application Support/Steam/steamapps/libraryfolders.vdf"
        if let text = try? String(contentsOfFile: libraryFile, encoding: .utf8) {
            let regex = try? NSRegularExpression(pattern: "\"path\"\\s+\"([^\"]+)\"")
            let ns = text as NSString
            for match in regex?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? [] {
                if match.numberOfRanges > 1 {
                    roots.append(ns.substring(with: match.range(at: 1)))
                }
            }
        }
        for root in roots {
            let candidate = root + "/" + relative
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func launchTargetProcess() throws {
        let virtualBounds = virtualDisplayID.map { CGDisplayBounds($0) } ?? .zero
        let displaySpec = "\(Int(virtualBounds.origin.x)),\(Int(virtualBounds.origin.y)),\(Int(virtualBounds.width)),\(Int(virtualBounds.height))"
        var env = ProcessInfo.processInfo.environment
        env["POLYPTYCH_RELAY"] = "1"
        env["DST_SPAN_RELAY"] = "1"
        env["DST_SPAN_DISPLAY"] = displaySpec
        env["DST_SPAN_INPUT_FIFO"] = config.inputFIFOPath
        env["SDL_MAC_CTRL_CLICK_EMULATE_RIGHT_CLICK"] = "1"
        env["DST_SDL_RECONNECT_LOG"] = log.outDir.appendingPathComponent("shim.log").path

        let process = Process()
        if config.isDstProfile {
            if let existing = NSWorkspace.shared.runningApplications.first(where: { isDstApplication($0) }) {
                log.log("DST already running pid=\(existing.processIdentifier)")
                throw RelayError.dstAlreadyRunning
            }
            guard let wrapper = findWrapper() else {
                throw RelayError.wrapperNotFound
            }
            guard let dst = findDstBinary() else {
                throw RelayError.dstBinaryNotFound
            }
            var dstArgs = config.dstArgs
            if !config.dstVsync && !dstArgs.contains("-novsync") && !dstArgs.contains("--novsync") {
                // The virtual display is 60Hz; DST takes ~20-30ms per frame at
                // full resolution under Rosetta, so vsync quantizes it to
                // 30/20fps. Letting DST present unthrottled keeps it at its
                // real frame rate; SCK still samples at 60Hz and overlays
                // refresh at 60Hz.
                dstArgs.append("-novsync")
            }
            env["SteamAppId"] = "322330"
            env["SteamGameId"] = "322330"
            process.executableURL = URL(fileURLWithPath: wrapper)
            process.arguments = [dst] + dstArgs
            process.environment = env
            process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            process.terminationHandler = { [weak self] proc in
                let status = proc.terminationStatus
                let reason = proc.terminationReason == .uncaughtSignal ? "signal \(status)" : "status \(status)"
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished else { return }
                    self.log.log("DST process exited \(reason)")
                    self.finish()
                }
            }
            try process.run()
            targetProcess = process
            log.log("launched DST pid=\(process.processIdentifier) wrapper=\(wrapper) dst=\(dst) display=\(displaySpec) args=\(dstArgs)")
        } else {
            let command = config.command
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = command
            process.environment = env
            process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            process.terminationHandler = { [weak self] proc in
                let status = proc.terminationStatus
                let reason = proc.terminationReason == .uncaughtSignal ? "signal \(status)" : "status \(status)"
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished else { return }
                    self.log.log("target process exited \(reason)")
                    self.finish()
                }
            }
            try process.run()
            targetProcess = process
            log.log("launched target pid=\(process.processIdentifier) command=\(command.joined(separator: " ")) display=\(displaySpec)")
        }
    }

    private func targetApplication() -> NSRunningApplication? {
        if config.isDstProfile {
            return NSWorkspace.shared.runningApplications.first(where: { running in
                running.bundleIdentifier == "com.Klei.Dontstarve"
                    || running.executableURL?.lastPathComponent == "dontstarve_steam"
            })
        }
        guard let pid = targetProcess?.processIdentifier else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    private func activateTargetWhenAvailable(remaining: Int) {
        guard !finished, remaining > 0 else { return }
        if let app = targetApplication() {
            let ok = app.activate(options: [.activateAllWindows])
            log.log("activating target pid=\(app.processIdentifier) ok=\(ok)")
            if ok {
                DispatchQueue.main.async { [weak self] in
                    self?.updateTargetFocusVisibility(reason: "after activation")
                }
                return
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.activateTargetWhenAvailable(remaining: remaining - 1)
        }
    }

    private func presentOnOverlays(surface: IOSurface) -> (Double, CGDirectDisplayID) {
        guard !overlays.isEmpty else {
            return (CACurrentMediaTime(), 0)
        }
        var commitTime = 0.0
        var screenID: CGDirectDisplayID = 0
        for overlay in overlays where overlay.isVisible {
            commitTime = max(commitTime, overlay.present(surface: surface))
            if screenID == 0 {
                screenID = overlay.displayID
            }
        }
        if screenID == 0 {
            return (CACurrentMediaTime(), 0)
        }
        return (commitTime, screenID)
    }

    /// Map a pointer event on a physical overlay to the virtual display's
    /// top-left-origin coordinates (the game window covers the whole virtual
    /// display) and send it to the in-game input bridge.
    private func forwardPointer(
        _ event: OverlayPointerEvent,
        from screen: NSScreen,
        physicalUnion: NSRect,
        virtualSize: CGSize
    ) {
        guard !finished, overlaysShown,
              physicalUnion.width > 0, physicalUnion.height > 0,
              virtualSize.width > 0, virtualSize.height > 0 else { return }
        let p = event.location
        let unionX = (screen.frame.minX - physicalUnion.minX) + p.x
        let unionY = (screen.frame.minY - physicalUnion.minY) + p.y
        let fx = unionX / physicalUnion.width
        let fy = unionY / physicalUnion.height
        let vx = max(0.0, min(virtualSize.width - 1.0, fx * virtualSize.width))
        let vy = max(0.0, min(virtualSize.height - 1.0, (1.0 - fy) * virtualSize.height))
        let kind: SpanInputMessage.Kind
        switch event.kind {
        case .move: kind = .move
        case .down: kind = .down
        case .up: kind = .up
        case .drag: kind = .drag
        }
        inputForwarder?.send(SpanInputMessage(
            kind: kind,
            button: UInt32(max(0, event.button)),
            clicks: UInt32(max(0, event.clicks)),
            x: Double(vx),
            y: Double(vy)
        ))
    }

    // MARK: - Target focus handling

    private func isDstApplication(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        let exe = app.executableURL?.lastPathComponent ?? ""
        // DST's Master/Caves shards are `dontstarve_dedicated_server_nullrenderer`
        // processes inside the same app bundle and can share its bundle ID.
        // They are not the game client: never treat them as the DST app or
        // their exit will tear down the relay.
        if exe.contains("dedicated_server") || exe.contains("nullrenderer") {
            return false
        }
        return app.bundleIdentifier == "com.Klei.Dontstarve"
            || exe == "dontstarve_steam"
    }

    private func isTargetApplication(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        if config.isDstProfile {
            return isDstApplication(app)
        }
        guard let pid = targetProcess?.processIdentifier else { return false }
        return app.processIdentifier == pid
    }

    private func installTargetFocusObserver() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(workspaceApplicationChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceApplicationChanged(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceApplicationChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
    }

    private func startFocusTimer() {
        guard focusTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.updateTargetFocusVisibility(reason: "poll")
            self?.checkScreenSignature(reason: "poll")
        }
        timer.resume()
        focusTimer = timer
    }

    private func stopFocusTimer() {
        focusTimer?.cancel()
        focusTimer = nil
    }

    // MARK: - Display reconfiguration handling

    private func installScreenChangeObserver() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(displayReconfigured(_:)),
            name: displayReconfiguredNotification,
            object: nil
        )
        CGDisplayRegisterReconfigurationCallback(polyptychDisplayReconfigurationCallback, nil)
    }

    @objc private func screenParametersChanged(_ notification: Notification) {
        scheduleScreenReconcile(reason: "screen parameters changed")
    }

    @objc private func displayReconfigured(_ notification: Notification) {
        let flags = notification.userInfo?["flags"] as? UInt32 ?? 0
        scheduleScreenReconcile(reason: "display reconfiguration flags=0x\(String(flags, radix: 16))")
    }

    private func screenSignature() -> String {
        NSScreen.screens.map { screen in
            let id = DisplayInfo.displayID(for: screen)
            let mode = CGDisplayCopyDisplayMode(id)
            return "\(id):\(Int(screen.frame.minX)),\(Int(screen.frame.minY)),\(Int(screen.frame.width)),\(Int(screen.frame.height)):\(screen.backingScaleFactor):\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0)"
        }.joined(separator: "|")
    }

    private func overlayGeometrySignature(screens: [NSScreen], union: NSRect, virtualSize: CGSize) -> String {
        let screensPart = screens.map { screen in
            let id = DisplayInfo.displayID(for: screen)
            return "\(id):\(screen.frame):\(screen.backingScaleFactor)"
        }.joined(separator: "|")
        return "\(screensPart)|union=\(union)|virtual=\(virtualSize)"
    }

    private func checkScreenSignature(reason: String) {
        guard virtualDisplayID != nil, !finished else { return }
        if screenSignature() != lastScreenSignature {
            scheduleScreenReconcile(reason: "signature changed (\(reason))")
        }
    }

    private func scheduleScreenReconcile(reason: String) {
        guard !finished, virtualDisplayID != nil else { return }
        guard screenChangeWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.screenChangeWorkItem = nil
            self.reconcileScreens(reason: reason)
        }
        screenChangeWorkItem = item
        log.log("screen reconcile scheduled reason=\(reason)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: item)
    }

    /// DisplayLink displays can re-enumerate with new CGDirectDisplayIDs
    /// mid-run (for example after a USB reset). The existing overlay windows
    /// and saved display modes are tied to the old IDs, so rebuild the overlays
    /// against the current screens and migrate the saved modes before restoring.
    private func reconcileScreens(reason: String) {
        guard !finished, let virtualID = virtualDisplayID else { return }
        lastScreenSignature = screenSignature()
        log.log("screen change detected reason=\(reason)")
        logScreens("screen change")
        guard let virtualScreen = NSScreen.screens.first(where: { DisplayInfo.displayID(for: $0) == virtualID }) else {
            log.log("screen change: virtual screen missing; keeping existing overlays")
            return
        }
        var physical = physicalScreens(excluding: virtualID)
        guard !physical.isEmpty else {
            log.log("screen change: no physical screens; keeping existing overlays")
            return
        }
        if config.side1x {
            var applied = false
            for screen in chooseOverlayScreens(physical) {
                let id = DisplayInfo.displayID(for: screen)
                if id != CGMainDisplayID() && screen.backingScaleFactor > 1.0 {
                    if applySide1x(to: screen) {
                        applied = true
                    }
                }
            }
            if applied {
                // Give WindowServer a moment to publish the new 1x modes before
                // recreating overlay layers at the new backing scale.
                scheduleScreenReconcile(reason: "after side1x")
                return
            }
        }
        physical = physicalScreens(excluding: virtualID)
        guard !physical.isEmpty else { return }
        let physicalUnion = DisplayInfo.unionRect(of: physical)
        let overlayScreens = chooseOverlayScreens(physical)
        let virtualSize = virtualScreen.frame.size
        let geometrySignature = overlayGeometrySignature(screens: overlayScreens, union: physicalUnion, virtualSize: virtualSize)
        if geometrySignature == lastOverlaySignature && !overlays.isEmpty {
            log.log("screen change: overlay geometry unchanged; keeping existing overlays")
            lastScreenSignature = screenSignature()
            return
        }
        let visible = overlaysShown
        for overlay in overlays {
            overlay.close()
        }
        overlays = []
        for screen in overlayScreens {
            let slice = sliceRect(for: screen, in: physicalUnion)
            let overlay = OverlayWindow(
                screen: screen,
                slice: slice,
                log: log,
                level: config.overlayLevel.nsLevel,
                initiallyVisible: visible
            ) { [weak self] event in
                self?.forwardPointer(event, from: screen, physicalUnion: physicalUnion, virtualSize: virtualSize)
            } onActivity: { [weak self] in
                self?.notePointerActivity()
            }
            overlays.append(overlay)
            log.log("overlay rebuilt displayID=\(overlay.displayID) screen=\(DisplayInfo.describe(screen)) slice=\(slice)")
        }
        lastOverlaySignature = geometrySignature
        lastScreenSignature = screenSignature()
        log.log("screen change: rebuilt \(overlays.count) overlays union=\(physicalUnion) virtual=\(virtualSize)")
    }

    @objc private func workspaceApplicationChanged(_ notification: Notification) {
        if notification.name == NSWorkspace.didTerminateApplicationNotification,
           let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           isTargetApplication(app), !finished {
            log.log("target terminated pid=\(app.processIdentifier)")
            finish()
            return
        }
        updateTargetFocusVisibility(reason: notification.name.rawValue)
    }

    private func isTargetWindowOnScreen(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? Int, owner == Int(pid) else { continue }
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let width = bounds["Width"] as? Double, let height = bounds["Height"] as? Double,
               width >= 200, height >= 200 {
                return true
            }
        }
        return false
    }

    /// True while a macOS permission/consent dialog is on screen. These are
    /// drawn by system processes above normal windows, but can lose key focus
    /// to the game while remaining visible; keep the click-consuming overlays
    /// out of their way and keep the cursor shown so the user can answer them.
    private func systemPromptOnScreen() -> Bool {
        let owners: Set<String> = [
            "UserNotificationCenter",
            "CoreServicesUIAgent",
            "SecurityAgent",
            "universalAccessAuthWarn",
            "coreautha",
            "CoreLocationAgent",
        ]
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in list {
            guard let owner = info[kCGWindowOwnerName as String] as? String, owners.contains(owner) else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? Double, let height = bounds["Height"] as? Double,
                  width >= 120, height >= 120 else { continue }
            return true
        }
        return false
    }

    /// Overlays are only shown while the target game is frontmost and its
    /// window is on the active Space. Cmd+Tab away, Mission Control, or
    /// switching to a Space without the game hides them instead of displaying
    /// stale/black frames from the virtual display. System consent dialogs
    /// also suppress overlays until they are answered.
    private func updateTargetFocusVisibility(reason: String) {
        guard !finished else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let targetFrontmost = isTargetApplication(front)
        let frontName = front?.localizedName ?? "nil"
        let frontPID = front?.processIdentifier ?? 0
        var targetOnScreen = false
        if targetFrontmost, let front {
            targetOnScreen = isTargetWindowOnScreen(pid: front.processIdentifier)
        }
        let promptOnScreen = systemPromptOnScreen()
        let shouldShow = targetFrontmost && targetOnScreen && !promptOnScreen
        if shouldShow == overlaysShown {
            return
        }
        overlaysShown = shouldShow
        if shouldShow {
            for overlay in overlays {
                overlay.show()
            }
            resetCursorIdle(reason: "overlays shown")
            log.log("target focus: frontmost=\(frontName) pid=\(frontPID) onScreen=\(targetOnScreen) showing overlays reason=\(reason)")
        } else {
            for overlay in overlays {
                overlay.hide()
            }
            showCursor(reason: "overlays hidden")
            log.log("target focus: frontmost=\(frontName) pid=\(frontPID) onScreen=\(targetOnScreen) prompt=\(promptOnScreen) hiding overlays reason=\(reason)")
        }
    }

    // MARK: - Cursor auto-hide

    private func startCursorTimer() {
        guard cursorTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { [weak self] in
            self?.tickCursor()
        }
        timer.resume()
        cursorTimer = timer
    }

    private func stopCursorTimer() {
        cursorTimer?.cancel()
        cursorTimer = nil
    }

    private func notePointerActivity() {
        lastPointerActivity = CACurrentMediaTime()
        lastCursorLocation = NSEvent.mouseLocation
        if overlaysShown {
            showCursor(reason: "mouse activity")
        }
    }

    private func resetCursorIdle(reason: String) {
        lastPointerActivity = CACurrentMediaTime()
        lastCursorLocation = NSEvent.mouseLocation
        showCursor(reason: reason)
    }

    private func tickCursor() {
        guard config.hideCursorAfter > 0, !finished else { return }
        let now = CACurrentMediaTime()
        let location = NSEvent.mouseLocation
        if !overlaysShown {
            showCursor(reason: "overlays hidden")
            lastPointerActivity = now
            lastCursorLocation = location
            return
        }
        // Polling catches movement that lands on another window above the
        // overlays (for example Spotlight); normal play also resets the timer
        // immediately from the overlay's mouse handlers.
        if lastCursorLocation == nil || location != lastCursorLocation! {
            lastCursorLocation = location
            lastPointerActivity = now
            showCursor(reason: "mouse moved")
        }
        if !cursorHidden && now - lastPointerActivity >= config.hideCursorAfter {
            guard let inputForwarder else { return }
            inputForwarder.sendCursorHidden(true)
            cursorHidden = true
            log.log("cursor hide requested after \(config.hideCursorAfter)s idle")
        }
    }

    private func showCursor(reason: String) {
        guard cursorHidden else { return }
        inputForwarder?.sendCursorHidden(false)
        cursorHidden = false
        log.log("cursor show requested reason=\(reason)")
    }

    // MARK: - Selection helpers

    private func physicalScreens(excluding excludedID: CGDirectDisplayID?) -> [NSScreen] {
        NSScreen.screens.filter { screen in
            let id = DisplayInfo.displayID(for: screen)
            if id == 0 { return false }
            if let excludedID, id == excludedID { return false }
            return true
        }
    }

    private func choosePhysicalTarget(_ physical: [NSScreen]) -> NSScreen? {
        if let forced = config.overlayDisplayIDs.first,
           let screen = physical.first(where: { DisplayInfo.displayID(for: $0) == forced }) {
            return screen
        }
        let mainID = CGMainDisplayID()
        if let side = physical.first(where: {
            DisplayInfo.displayID(for: $0) != mainID && $0.maximumFramesPerSecond <= 70
        }) {
            return side
        }
        if let other = physical.first(where: { DisplayInfo.displayID(for: $0) != mainID }) {
            return other
        }
        return physical.first
    }

    private func chooseOverlayScreens(_ physical: [NSScreen]) -> [NSScreen] {
        if !config.overlayDisplayIDs.isEmpty {
            let wanted = Set(config.overlayDisplayIDs)
            return physical.filter { wanted.contains(DisplayInfo.displayID(for: $0)) }
        }
        switch config.overlaySelection {
        case .none:
            return []
        case .all:
            return physical
        case .first:
            if let target = choosePhysicalTarget(physical) {
                return [target]
            }
            return []
        }
    }

    private func sliceRect(for screen: NSScreen, in union: NSRect) -> CGRect {
        guard union.width > 0, union.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return CGRect(
            x: (screen.frame.minX - union.minX) / union.width,
            y: (screen.frame.minY - union.minY) / union.height,
            width: screen.frame.width / union.width,
            height: screen.frame.height / union.height
        )
    }

    // MARK: - Logging / lifecycle

    private func logScreens(_ label: String) {
        log.log("screens [\(label)] count=\(NSScreen.screens.count) mainID=\(CGMainDisplayID())")
        for (index, screen) in NSScreen.screens.enumerated() {
            log.log("  screen[\(index)] \(DisplayInfo.describe(screen))")
        }
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        log.log("  CGGetOnlineDisplayList order=\(ids.map(String.init).joined(separator: ","))")
    }

    private func waitForScreen(id: CGDirectDisplayID, timeout: Double) async -> NSScreen? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let screen = NSScreen.screens.first(where: { DisplayInfo.displayID(for: $0) == id }) {
                return screen
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// Switch a DisplayLink side display from its HiDPI 2x mode to a 1x mode
    /// with the same logical size. This cuts the overlay pixel count 4x (and
    /// the USB bandwidth DisplayLink needs) while keeping the same slice
    /// geometry. Session-scoped; restored when the run ends.
    @discardableResult
    private func applySide1x(to screen: NSScreen) -> Bool {
        let id = DisplayInfo.displayID(for: screen)
        guard id != CGMainDisplayID(), screen.backingScaleFactor > 1.0 else { return false }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] ?? []
        let targetW = Int(screen.frame.width.rounded())
        let targetH = Int(screen.frame.height.rounded())
        let scale = screen.backingScaleFactor
        let current = CGDisplayCopyDisplayMode(id)
        let candidates = modes.filter {
            $0.width == targetW && $0.height == targetH
                && $0.pixelWidth == targetW && $0.pixelHeight == targetH
                && abs($0.refreshRate - 60.0) < 0.5
        }
        guard let target = candidates.first else {
            let low = modes.filter { $0.width == targetW && $0.height == targetH && $0.pixelWidth == targetW && $0.pixelHeight == targetH }.count
            log.log("side1x: no 1x 60Hz mode for displayID=\(id) logical=\(targetW)x\(targetH) current=\(current.map { "\($0.width)x\($0.height) px=\($0.pixelWidth)x\($0.pixelHeight) hz=\($0.refreshRate)" } ?? "nil") modes=\(modes.count) low=\(low)")
            return false
        }
        let originalMode = current ?? modes.first(where: {
            $0.width == targetW && $0.height == targetH
                && $0.pixelWidth == Int((Double(targetW) * scale).rounded())
                && $0.pixelHeight == Int((Double(targetH) * scale).rounded())
        })
        var cfg: CGDisplayConfigRef?
        var err = CGBeginDisplayConfiguration(&cfg)
        guard err == .success, let cfg else {
            log.log("side1x: begin failed displayID=\(id) err=\(err.rawValue)")
            return false
        }
        err = CGConfigureDisplayWithDisplayMode(cfg, id, target, nil)
        guard err == .success else {
            CGCompleteDisplayConfiguration(cfg, .forSession)
            log.log("side1x: configure failed displayID=\(id) err=\(err.rawValue)")
            return false
        }
        let complete = CGCompleteDisplayConfiguration(cfg, .forSession)
        log.log("side1x: displayID=\(id) -> \(target.width)x\(target.height) px=\(target.pixelWidth)x\(target.pixelHeight) hz=\(String(format: "%.1f", target.refreshRate)) complete=\(complete.rawValue)")
        if complete == .success {
            if let index = savedDisplayModes.firstIndex(where: { savedDisplayMatches($0, screen: screen, id: id) }) {
                savedDisplayModes[index].displayID = id
                savedDisplayModes[index].frame = screen.frame
            } else if let originalMode {
                savedDisplayModes.append(SavedDisplayMode(
                    displayID: id,
                    mode: originalMode,
                    name: screen.localizedName,
                    vendor: CGDisplayVendorNumber(id),
                    model: CGDisplayModelNumber(id),
                    serial: CGDisplaySerialNumber(id),
                    frame: screen.frame
                ))
            } else {
                log.log("side1x: applied displayID=\(id) but original mode unavailable for restore")
            }
            return true
        }
        return false
    }

    private func savedDisplayMatches(_ saved: SavedDisplayMode, screen: NSScreen, id: CGDirectDisplayID) -> Bool {
        if id == saved.displayID { return true }
        let vendor = CGDisplayVendorNumber(id)
        let model = CGDisplayModelNumber(id)
        let serial = CGDisplaySerialNumber(id)
        if screen.localizedName == saved.name && vendor == saved.vendor && model == saved.model {
            if saved.serial == 0 || serial == saved.serial { return true }
        }
        if saved.serial != 0 && serial == saved.serial && vendor == saved.vendor && model == saved.model {
            return true
        }
        return false
    }

    private func resolveDisplayID(for saved: SavedDisplayMode) -> CGDirectDisplayID? {
        let screens = NSScreen.screens
        if let exact = screens.first(where: { DisplayInfo.displayID(for: $0) == saved.displayID }) {
            return DisplayInfo.displayID(for: exact)
        }
        let named = screens.filter { screen in
            let id = DisplayInfo.displayID(for: screen)
            return screen.localizedName == saved.name
                && CGDisplayVendorNumber(id) == saved.vendor
                && CGDisplayModelNumber(id) == saved.model
                && (saved.serial == 0 || CGDisplaySerialNumber(id) == saved.serial)
        }
        if let match = named.first {
            return DisplayInfo.displayID(for: match)
        }
        let serialMatches = screens.filter { screen in
            let id = DisplayInfo.displayID(for: screen)
            return saved.serial != 0
                && CGDisplaySerialNumber(id) == saved.serial
                && CGDisplayVendorNumber(id) == saved.vendor
                && CGDisplayModelNumber(id) == saved.model
        }
        if serialMatches.count == 1 {
            return DisplayInfo.displayID(for: serialMatches[0])
        }
        return nil
    }

    private func restoreDisplayModes() {
        guard !savedDisplayModes.isEmpty else { return }
        let pending = savedDisplayModes
        savedDisplayModes.removeAll()
        var cfg: CGDisplayConfigRef?
        let err = CGBeginDisplayConfiguration(&cfg)
        guard err == .success, let cfg else {
            log.log("restore modes: begin failed err=\(err.rawValue)")
            return
        }
        for saved in pending.sorted(by: { $0.displayID < $1.displayID }) {
            guard let targetID = resolveDisplayID(for: saved) else {
                log.log("restore mode skipped savedDisplayID=\(saved.displayID) name=\(saved.name) (display not found)")
                continue
            }
            let result = CGConfigureDisplayWithDisplayMode(cfg, targetID, saved.mode, nil)
            log.log("restore mode displayID=\(targetID) (saved \(saved.displayID)) -> \(saved.mode.width)x\(saved.mode.height) px=\(saved.mode.pixelWidth)x\(saved.mode.pixelHeight) err=\(result.rawValue)")
        }
        let complete = CGCompleteDisplayConfiguration(cfg, .forSession)
        log.log("restore modes complete=\(complete.rawValue)")
    }

    /// Put every physical display back at the origin it had before the virtual
    /// display was added, and place the virtual display immediately to the
    /// right of the physical union so the two rectangles are the same size and
    /// aligned. Session-scoped, so the user's saved arrangement is untouched.
    @discardableResult
    private func restorePhysicalArrangement(_ initial: [CGDirectDisplayID: CGRect], virtualID: CGDirectDisplayID) -> Bool {
        var union = CGRect.null
        for bounds in initial.values {
            union = union.union(bounds)
        }
        guard !union.isNull else { return false }

        var config: CGDisplayConfigRef?
        let err = CGBeginDisplayConfiguration(&config)
        guard err == .success, let config else {
            log.log("restore arrangement: begin failed err=\(err.rawValue)")
            return false
        }
        for (id, bounds) in initial.sorted(by: { $0.key < $1.key }) {
            let result = CGConfigureDisplayOrigin(config, id, Int32(bounds.origin.x), Int32(bounds.origin.y))
            if result != .success {
                log.log("restore arrangement: origin failed id=\(id) target=\(bounds.origin) err=\(result.rawValue)")
            }
        }
        let virtualX = Int32(union.maxX)
        let virtualY = Int32(union.minY)
        let virtualResult = CGConfigureDisplayOrigin(config, virtualID, virtualX, virtualY)
        if virtualResult != .success {
            log.log("restore arrangement: virtual origin failed target=(\(virtualX),\(virtualY)) err=\(virtualResult.rawValue)")
        }
        let complete = CGCompleteDisplayConfiguration(config, .forSession)
        log.log("restore arrangement complete=\(complete.rawValue) physicalUnion=\(union) virtualTarget=(\(virtualX),\(virtualY))")
        return complete == .success
    }

    private func scheduleFinish(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        log.log("finishing")
        capture?.stop()
        capture = nil
        stopFocusTimer()
        stopCursorTimer()
        showCursor(reason: "finishing")

        if config.snapshot && !overlays.isEmpty {
            Task { @MainActor in
                for overlay in self.overlays {
                    await self.captureOverlaySnapshot(overlay: overlay)
                }
                self.cleanupAndTerminate()
            }
        } else {
            cleanupAndTerminate()
        }
    }

    private func captureOverlaySnapshot(overlay: OverlayWindow) async {
        do {
            let content = try await SCShareableContent.current
            guard let display = content.displays.first(where: { $0.displayID == overlay.displayID }) else {
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = max(Int(overlay.screen.frame.width * overlay.screen.backingScaleFactor), 1)
            config.height = max(Int(overlay.screen.frame.height * overlay.screen.backingScaleFactor), 1)
            config.showsCursor = false
            let log = self.log
            let image: CGImage? = await withCheckedContinuation { continuation in
                SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, error in
                    if let error {
                        log.log("overlay snapshot error: \(error.localizedDescription)")
                    }
                    continuation.resume(returning: image)
                }
            }
            if let image {
                let rep = NSBitmapImageRep(cgImage: image)
                if let data = rep.representation(using: .png, properties: [:]) {
                    let name = "overlay-snapshot-\(overlay.displayID).png"
                    try? data.write(to: log.outDir.appendingPathComponent(name))
                    if overlay.displayID == overlays.first?.displayID {
                        try? data.write(to: log.outDir.appendingPathComponent("overlay-snapshot.png"))
                    }
                    log.log("overlay snapshot saved displayID=\(overlay.displayID) slice=\(overlay.slice) \(image.width)x\(image.height)")
                }
            }
        } catch {
            log.log("overlay snapshot failed: \(error.localizedDescription)")
        }
    }

    private func stopTargetProcess() {
        guard let process = targetProcess, process.isRunning else { return }
        log.log("terminating target pid=\(process.processIdentifier)")
        process.terminate()
    }

    private func teardown(terminateTarget: Bool) {
        guard !tornDown else { return }
        tornDown = true
        if terminateTarget {
            stopTargetProcess()
        }
        stopFocusTimer()
        stopCursorTimer()
        screenChangeWorkItem?.cancel()
        screenChangeWorkItem = nil
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: displayReconfiguredNotification, object: nil)
        CGDisplayRemoveReconfigurationCallback(polyptychDisplayReconfigurationCallback, nil)
        showCursor(reason: "teardown")
        capture?.stop()
        capture = nil
        for overlay in overlays {
            overlay.close()
        }
        overlays = []
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        inputForwarder?.close()
        inputForwarder = nil
        restoreDisplayModes()
        log.log("teardown: invalidating virtual display id=\(virtualDisplay?.displayID ?? 0)")
        virtualDisplay?.invalidate()
        virtualDisplay = nil
        log.log("teardown: virtual display invalidated")
        log.flush()
    }

    private func cleanupAndTerminate() {
        teardown(terminateTarget: true)
        NSApp.terminate(nil)
    }
}
