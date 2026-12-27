import AppKit
import CoreGraphics

/// Shared multi-display geometry used by both the video player and the game
/// relay. Coordinates are AppKit screen frames (bottom-left origin) unless
/// noted otherwise.
public enum DisplayLayout {
    public static func selectedScreens() -> [NSScreen] {
        NSScreen.screens
    }

    public static func unionRect(of screens: [NSScreen]) -> NSRect {
        guard let first = screens.first else { return .zero }
        var union = first.frame
        for screen in screens.dropFirst() {
            union = union.union(screen.frame)
        }
        return union
    }

    public static func slices(for screens: [NSScreen], relativeTo rect: NSRect) -> [(screen: NSScreen, slice: NSRect)] {
        screens.map { screen in
            let slice = NSRect(
                x: screen.frame.origin.x - rect.origin.x,
                y: screen.frame.origin.y - rect.origin.y,
                width: screen.frame.width,
                height: screen.frame.height
            )
            return (screen, slice)
        }
    }

    public static func isBuiltin(_ screen: NSScreen) -> Bool {
        let id = DisplayInfo.displayID(for: screen)
        return CGDisplayIsBuiltin(id) != 0
    }
}
