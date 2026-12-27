import AppKit
import Darwin
import Foundation

/// Entry point for `polyptych game ...`. Parses the relay options, sets up an
/// accessory application (the game, not polyptych, owns the foreground), and
/// runs the relay until the target exits or the duration expires.
public func runRelay(args: [String]) {
    guard let config = RelayConfig.parse(args) else {
        fputs(RelayConfig.usage() + "\n", stderr)
        exit(2)
    }

    let log = EventLog(outDir: config.outDir)
    log.log("polyptych relay starting out=\(config.outDir) bundle=\(Bundle.main.bundleIdentifier ?? "nil") path=\(Bundle.main.bundlePath)")

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    // Quit cleanly on SIGINT/SIGTERM so display modes and the virtual display
    // are restored (applicationWillTerminate also terminates a target we
    // launched).
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    var signalSources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM] {
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            NSApp.terminate(nil)
        }
        source.resume()
        signalSources.append(source)
    }

    let delegate = MainActor.assumeIsolated {
        RelayAppDelegate(config: config, log: log)
    }
    app.delegate = delegate
    app.run()
}
