import AppKit
import CoreGraphics

/// Display identity and diagnostics shared by the player and relay.
public enum DisplayInfo {
    public static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }

    public static func describe(_ screen: NSScreen) -> String {
        let id = displayID(for: screen)
        let mode = CGDisplayCopyDisplayMode(id)
        let refresh = mode?.refreshRate ?? 0
        let pixelsW = CGDisplayPixelsWide(id)
        let pixelsH = CGDisplayPixelsHigh(id)
        return "id=\(id) name=\"\(screen.localizedName)\" frame=\(screen.frame) scale=\(screen.backingScaleFactor) maxFPS=\(screen.maximumFramesPerSecond) pixels=\(pixelsW) x \(pixelsH) refresh=\(String(format: "%.2f", refresh))"
    }

    public static func unionRect(of screens: [NSScreen]) -> NSRect {
        DisplayLayout.unionRect(of: screens)
    }
}
