import AppKit
import CoreGraphics
import IOSurface
import PolyptychCore
import QuartzCore

/// Non-activating panel: clicks land on the overlay and are consumed there,
/// without activating this app or passing through to whatever window is behind
/// the overlay.
final class NonActivatingOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct OverlayPointerEvent {
    enum Kind {
        case move
        case down
        case up
        case drag
    }

    let kind: Kind
    /// AppKit mouse button number: 0 left, 1 right, 2 other.
    let button: Int
    let clicks: Int
    /// Location in the overlay view, bottom-left origin, points.
    let location: CGPoint
}

/// Content view that consumes mouse input (so a click cannot reach the desktop
/// behind the overlay) and forwards it to DST through the input forwarder.
final class OverlayClickView: NSView {
    var onPointer: ((OverlayPointerEvent) -> Void)?
    /// Called for any mouse activity, including wheel events that are not
    /// forwarded to DST, so the idle-cursor timer can be reset.
    var onActivity: (() -> Void)?
    private var pointerTrackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea {
            removeTrackingArea(pointerTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    private func emit(_ kind: OverlayPointerEvent.Kind, _ event: NSEvent, button: Int? = nil) {
        onActivity?()
        let location = convert(event.locationInWindow, from: nil)
        let clicks = (kind == .move) ? 0 : max(1, Int(event.clickCount))
        onPointer?(OverlayPointerEvent(
            kind: kind,
            button: button ?? Int(event.buttonNumber),
            clicks: clicks,
            location: location
        ))
    }

    override func mouseDown(with event: NSEvent) { emit(.down, event, button: 0) }
    override func mouseUp(with event: NSEvent) { emit(.up, event, button: 0) }
    override func mouseDragged(with event: NSEvent) { emit(.drag, event, button: 0) }
    override func rightMouseDown(with event: NSEvent) { emit(.down, event, button: 1) }
    override func rightMouseUp(with event: NSEvent) { emit(.up, event, button: 1) }
    override func rightMouseDragged(with event: NSEvent) { emit(.drag, event, button: 1) }
    override func otherMouseDown(with event: NSEvent) { emit(.down, event, button: 2) }
    override func otherMouseUp(with event: NSEvent) { emit(.up, event, button: 2) }
    override func otherMouseDragged(with event: NSEvent) { emit(.drag, event, button: 2) }
    override func scrollWheel(with event: NSEvent) { onActivity?() }
    override func mouseMoved(with event: NSEvent) { emit(.move, event, button: 0) }
    override func mouseEntered(with event: NSEvent) { emit(.move, event, button: 0) }
}

final class OverlayWindow: NSObject {
    let window: NonActivatingOverlayPanel
    let view: OverlayClickView
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let slice: CGRect
    let log: EventLog
    private(set) var isVisible = false

    init(
        screen: NSScreen,
        slice: CGRect,
        log: EventLog,
        level: NSWindow.Level = .screenSaver,
        initiallyVisible: Bool = true,
        onPointer: ((OverlayPointerEvent) -> Void)? = nil,
        onActivity: (() -> Void)? = nil
    ) {
        self.screen = screen
        self.displayID = DisplayInfo.displayID(for: screen)
        self.slice = slice
        self.log = log

        let frame = screen.frame
        let view = OverlayClickView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        view.onPointer = onPointer
        view.onActivity = onActivity
        self.view = view

        let window = NonActivatingOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.level = level
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = false
        window.becomesKeyOnlyIfNeeded = true
        window.acceptsMouseMovedEvents = true
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.isMovableByWindowBackground = false
        window.animationBehavior = .none
        window.contentView = view
        window.setFrame(frame, display: true)
        self.window = window

        super.init()

        if let layer = view.layer {
            layer.backgroundColor = NSColor.black.cgColor
            layer.isOpaque = true
            layer.contentsGravity = .resize
            layer.contentsRect = slice
            layer.contentsScale = screen.backingScaleFactor
            layer.magnificationFilter = .linear
            layer.minificationFilter = .linear
            layer.actions = [
                "contents": NSNull(),
                "contentsRect": NSNull(),
            ]
        }

        if initiallyVisible {
            show()
        }
    }

    func show() {
        guard !isVisible else { return }
        window.orderFrontRegardless()
        isVisible = true
    }

    func hide() {
        guard isVisible else { return }
        window.orderOut(nil)
        isVisible = false
    }

    /// Assign the IOSurface directly to the layer. Returns the time after the
    /// Core Animation transaction was committed.
    func present(surface: IOSurface) -> Double {
        guard isVisible, let layer = view.layer else { return CACurrentMediaTime() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = surface
        layer.contentsRect = slice
        CATransaction.commit()
        CATransaction.flush()
        return CACurrentMediaTime()
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }
}
