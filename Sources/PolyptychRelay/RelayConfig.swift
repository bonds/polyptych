import AppKit
import CoreGraphics
import Foundation

enum OverlaySelection: String {
    case first
    case all
    case none
}

enum OverlayLevel: String {
    case screenSaver
    case floating
    case normal

    var nsLevel: NSWindow.Level {
        switch self {
        case .screenSaver: return .screenSaver
        case .floating: return .floating
        case .normal: return .normal
        }
    }
}

struct RelayConfig {
    var virtualWidth: Int?
    var virtualHeight: Int?
    var renderScale: Double?
    var virtualRefresh = 60.0
    var virtualHiDPI = false
    var overlaySelection: OverlaySelection = .all
    var overlayDisplayIDs: [CGDirectDisplayID] = []
    var side1x = true
    var overlayLevel: OverlayLevel = .floating
    var queueDepth = 6
    var minFPS = 0
    var duration = 0.0
    var outDir = NSHomeDirectory() + "/Library/Logs/polyptych-relay"
    var snapshot = false
    /// DST profile: launch through dst-controller-wrapper with DST-specific
    /// environment and arguments. Empty `command` means this profile.
    var wrapperPath: String?
    var dstPath: String?
    var dstArgs: [String] = []
    var dstVsync = false
    /// Generic game profile: `polyptych game ... -- <command> [args...]`.
    var command: [String] = []
    var inputFIFOPath = "/tmp/polyptych-input.fifo"
    /// Hide the physical mouse cursor after this many seconds without mouse
    /// activity while overlays are shown. 0 disables.
    var hideCursorAfter = 3.0

    /// 0 means "run until the launched game exits".
    var effectiveDuration: Double {
        duration > 0 ? duration : 0
    }

    /// Games render at 75% of the physical union by default (2430x1440 for
    /// 3240x1920): full-resolution DST under Rosetta only holds ~30fps, while
    /// 75% holds ~50fps; overlays upscale the slices.
    var effectiveRenderScale: Double {
        renderScale ?? 0.75
    }

    var isDstProfile: Bool {
        command.isEmpty
    }

    static func usage() -> String {
        """
        polyptych game — span a game across all physical displays

        Usage:
          polyptych game [options] [-- <command> [args...]]

        Without a command after `--`, polyptych launches Don't Starve Together
        through dst-controller-wrapper using its DST profile. With a command, it
        launches that command with the relay environment instead.

        Options:
          --duration <seconds>      auto-quit after this long (default: until the game exits)
          --out <dir>               output directory (default ~/Library/Logs/polyptych-relay)
          --overlay first|all|none  which physical displays get an overlay (default all)
          --overlay-display-id <id> overlay only this physical display
          --overlay-display-ids <a,b> overlay only these physical display IDs
          --side-1x                 switch non-main overlay displays to a 1x 1080x1920 mode
                                    (default on; session-scoped, restored on exit)
          --no-side-1x              keep non-main displays in their HiDPI mode
          --overlay-level screenSaver|floating|normal
                                    overlay window level (default floating)
          --virtual-width <px>      override virtual display width (default physical union width)
          --virtual-height <px>     override virtual display height (default physical union height)
          --render-scale <f>        scale virtual display vs physical union (default 0.75;
                                    1.0 is sharpest but DST runs ~30fps)
          --virtual-refresh <hz>    default 60
          --virtual-hidpi           create a HiDPI virtual display (default off)
          --queue-depth <n>         SCK queueDepth (default 6)
          --min-fps <n>             SCK minimumFrameInterval fps; 0 disables (default 0)
          --snapshot                save overlay snapshots on exit (diagnostic)
          --wrapper <path>          dst-controller-wrapper to launch DST with
                                    (default: find dst-controller-wrapper on PATH or
                                    /etc/profiles/per-user/$USER/bin)
          --dst-path <path>         DST executable (default: Steam install path)
          --dst-arg <arg>           extra argument passed to DST (repeatable)
          --dst-vsync               keep DST's vsync (default: launch DST with -novsync)
          --input-fifo <path>       mouse input FIFO (default /tmp/polyptych-input.fifo)
          --hide-cursor-after <s>   hide the mouse cursor after this many seconds
                                    without mouse activity while overlays are shown
                                    (default 3; 0 disables)
          --help
        """
    }

    static func parse(_ args: [String]) -> RelayConfig? {
        var cfg = RelayConfig()
        var i = 0
        while i < args.count {
            let arg = args[i]
            func nextValue() -> String? {
                guard i + 1 < args.count else { return nil }
                i += 1
                return args[i]
            }
            if arg == "--" {
                cfg.command = Array(args[(i + 1)...])
                break
            }
            switch arg {
            case "--help", "-h":
                print(usage())
                exit(0)
            case "--duration":
                guard let v = nextValue(), let d = Double(v), d >= 0 else {
                    fputs("invalid --duration\n", stderr); return nil
                }
                cfg.duration = d
            case "--out":
                guard let v = nextValue(), !v.isEmpty else {
                    fputs("invalid --out\n", stderr); return nil
                }
                cfg.outDir = v
            case "--overlay":
                guard let v = nextValue(), let o = OverlaySelection(rawValue: v) else {
                    fputs("invalid --overlay\n", stderr); return nil
                }
                cfg.overlaySelection = o
            case "--overlay-display-id":
                guard let v = nextValue(), let n = UInt32(v) else {
                    fputs("invalid --overlay-display-id\n", stderr); return nil
                }
                cfg.overlayDisplayIDs = [n]
            case "--overlay-display-ids":
                guard let v = nextValue(), !v.isEmpty else {
                    fputs("invalid --overlay-display-ids\n", stderr); return nil
                }
                var ids: [CGDirectDisplayID] = []
                for part in v.split(separator: ",") {
                    guard let n = UInt32(part) else {
                        fputs("invalid --overlay-display-ids\n", stderr); return nil
                    }
                    ids.append(n)
                }
                cfg.overlayDisplayIDs = ids
            case "--side-1x":
                cfg.side1x = true
            case "--no-side-1x":
                cfg.side1x = false
            case "--overlay-level":
                guard let v = nextValue(), let l = OverlayLevel(rawValue: v) else {
                    fputs("invalid --overlay-level\n", stderr); return nil
                }
                cfg.overlayLevel = l
            case "--virtual-width":
                guard let v = nextValue(), let n = Int(v), n > 0 else {
                    fputs("invalid --virtual-width\n", stderr); return nil
                }
                cfg.virtualWidth = n
            case "--virtual-height":
                guard let v = nextValue(), let n = Int(v), n > 0 else {
                    fputs("invalid --virtual-height\n", stderr); return nil
                }
                cfg.virtualHeight = n
            case "--render-scale":
                guard let v = nextValue(), let d = Double(v), d > 0, d <= 1.0 else {
                    fputs("invalid --render-scale\n", stderr); return nil
                }
                cfg.renderScale = d
            case "--virtual-refresh":
                guard let v = nextValue(), let d = Double(v), d > 0 else {
                    fputs("invalid --virtual-refresh\n", stderr); return nil
                }
                cfg.virtualRefresh = d
            case "--virtual-hidpi":
                cfg.virtualHiDPI = true
            case "--queue-depth":
                guard let v = nextValue(), let n = Int(v), n >= 1 else {
                    fputs("invalid --queue-depth\n", stderr); return nil
                }
                cfg.queueDepth = n
            case "--min-fps":
                guard let v = nextValue(), let n = Int(v), n >= 0 else {
                    fputs("invalid --min-fps\n", stderr); return nil
                }
                cfg.minFPS = n
            case "--snapshot":
                cfg.snapshot = true
            case "--wrapper":
                guard let v = nextValue(), !v.isEmpty else {
                    fputs("invalid --wrapper\n", stderr); return nil
                }
                cfg.wrapperPath = v
            case "--dst-path":
                guard let v = nextValue(), !v.isEmpty else {
                    fputs("invalid --dst-path\n", stderr); return nil
                }
                cfg.dstPath = v
            case "--dst-vsync":
                cfg.dstVsync = true
            case "--dst-arg":
                guard let v = nextValue() else {
                    fputs("invalid --dst-arg\n", stderr); return nil
                }
                cfg.dstArgs.append(v)
            case "--input-fifo":
                guard let v = nextValue(), !v.isEmpty else {
                    fputs("invalid --input-fifo\n", stderr); return nil
                }
                cfg.inputFIFOPath = v
            case "--hide-cursor-after":
                guard let v = nextValue(), let d = Double(v), d >= 0 else {
                    fputs("invalid --hide-cursor-after\n", stderr); return nil
                }
                cfg.hideCursorAfter = d
            default:
                fputs("unknown argument: \(arg)\n", stderr)
                return nil
            }
            i += 1
        }
        return cfg
    }
}
