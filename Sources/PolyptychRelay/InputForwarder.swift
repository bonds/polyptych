import Darwin
import Foundation

/// Fixed 32-byte message read by the SDL shim inside DST:
///   0..3   kind   (0 move, 1 button down, 2 button up, 3 drag,
///                  4 overlays shown, 5 overlays hidden)
///   4..7   button (NSEvent button number: 0 left, 1 right, 2 other)
///   8..11  clicks
///   12..15 reserved
///   16..23 x (Double, window-local points, top-left origin)
///   24..31 y (Double, window-local points, top-left origin)
struct SpanInputMessage {
    enum Kind: UInt32 {
        case move = 0
        case down = 1
        case up = 2
        case drag = 3
        case overlaysShown = 4
        case overlaysHidden = 5
    }

    let kind: Kind
    let button: UInt32
    let clicks: UInt32
    let x: Double
    let y: Double

    func encoded() -> Data {
        var data = Data(capacity: 32)
        func put32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func put64(_ value: UInt64) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        put32(kind.rawValue)
        put32(button)
        put32(clicks)
        put32(0)
        put64(x.bitPattern)
        put64(y.bitPattern)
        return data
    }
}

/// Owns a FIFO that the in-DST SDL shim reads on every SDL_PollEvent/PumpEvents
/// and turns into synthetic AppKit mouse events for DST's window. Using a FIFO
/// keeps the shim independent of any TCC Accessibility permission.
final class InputForwarder {
    let path: String
    private let log: EventLog
    private var fd: Int32 = -1
    private var sent = 0

    init?(path: String, log: EventLog) {
        self.path = path
        self.log = log
        unlink(path)
        if mkfifo(path, 0o600) != 0 {
            log.log("input forwarder: mkfifo \(path) failed errno=\(errno)")
            return nil
        }
        // Keep both ends open so writers never block waiting for the shim and
        // the shim's non-blocking read sees a live writer from the start.
        fd = open(path, O_RDWR | O_NONBLOCK)
        if fd < 0 {
            log.log("input forwarder: open \(path) failed errno=\(errno)")
            unlink(path)
            return nil
        }
        log.log("input forwarder: fifo=\(path) fd=\(fd)")
    }

    func send(_ message: SpanInputMessage) {
        guard fd >= 0 else { return }
        let data = message.encoded()
        let written = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return Darwin.write(fd, base, buffer.count)
        }
        if written == data.count {
            sent += 1
            if message.kind == .down || message.kind == .up {
                log.log("input \(message.kind == .down ? "down" : "up") button=\(message.button) clicks=\(message.clicks) at=(\(String(format: "%.1f", message.x)),\(String(format: "%.1f", message.y)))")
            }
        } else if written < 0 && errno != EAGAIN && errno != EWOULDBLOCK {
            log.log("input forwarder: write failed errno=\(errno)")
        }
    }

    /// Tell the shim whether the relay overlays are on screen. The shim owns
    /// cursor auto-hide (CGDisplayHideCursor only works from DST's foreground
    /// process); it hides the cursor while overlays are shown and shows it
    /// again when they are hidden (Cmd+Tab, Mission Control, system prompts).
    func sendOverlayVisibility(_ shown: Bool) {
        send(SpanInputMessage(
            kind: shown ? .overlaysShown : .overlaysHidden,
            button: 0,
            clicks: 0,
            x: 0,
            y: 0
        ))
    }

    func close() {
        if fd >= 0 {
            log.log("input forwarder: closing sent=\(sent)")
            Darwin.close(fd)
            fd = -1
        }
        unlink(path)
    }
}
