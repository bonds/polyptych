import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import IOSurface
import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case displayNotFound(CGDirectDisplayID)

    var errorDescription: String? {
        switch self {
        case .displayNotFound(let id):
            return "SCDisplay not found for displayID \(id)"
        }
    }
}

private struct PendingFrame {
    let status: String
    let displayTime: CMTime
    let callbackTime: Double
    let surface: IOSurface
}

/// Captures one virtual display and hands each IOSurface to the overlay
/// presenter on the main thread. Frames are coalesced: if the main thread is
/// still busy with the previous frame, the newer surface replaces it and the
/// old one is counted as dropped.
final class ScreenCaptureController: NSObject, SCStreamOutput, SCStreamDelegate {
    private let log: EventLog
    private let captureQueue = DispatchQueue(label: "polyptych.relay.capture", qos: .userInteractive)
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var pending: PendingFrame?
    private var mainScheduled = false
    private var droppedCount = 0
    private var presentedCount = 0
    private var loggedDisplayTimeType = false
    private var presentHandler: ((IOSurface) -> (Double, CGDirectDisplayID))?
    private var statsTimer: DispatchSourceTimer?
    private var windowPresented = 0
    private var windowStatuses: [String: Int] = [:]
    private var windowDisplayIntervals: [Double] = []
    private var windowCommitLatencies: [Double] = []
    private var lastDisplayTime: Double?
    private var lastReportedDropped = 0

    /// Optional context for periodic stats (whether overlays are currently shown).
    var activeProvider: (() -> Bool)?

    init(log: EventLog) {
        self.log = log
    }

    func start(
        displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        minFPS: Int,
        queueDepth: Int,
        present: @escaping (IOSurface) -> (Double, CGDirectDisplayID)
    ) async throws {
        presentHandler = present

        try await ensureScreenRecording()

        let content = try await SCShareableContent.current
        let displayList = content.displays.map { "\($0.displayID):\($0.width)x\($0.height)@\($0.frame.origin)" }.joined(separator: ", ")
        log.log("SCShareableContent displays=[\(displayList)] windows=\(content.windows.count)")

        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.displayNotFound(displayID)
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        if #available(macOS 14.2, *) {
            filter.includeMenuBar = false
        }

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = minFPS > 0
            ? CMTime(value: 1, timescale: CMTimeScale(minFPS))
            : .zero
        config.queueDepth = queueDepth
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        config.scalesToFit = false
        config.shouldBeOpaque = true
        config.backgroundColor = CGColor.black

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        self.stream = stream

        log.log("SCK starting display=\(displayID) size=\(width)x\(height) minFPS=\(minFPS) queueDepth=\(queueDepth)")
        try await startCapture(stream)
        log.log("SCK started")
        startStatsTimer()
    }

    func stop() {
        statsTimer?.cancel()
        statsTimer = nil
        guard let stream else { return }
        self.stream = nil
        log.log("SCK stopping presented=\(presentedCount) dropped=\(droppedCount)")
        stream.stopCapture { [log] error in
            if let error {
                log.log("SCK stop error: \(error.localizedDescription)")
            } else {
                log.log("SCK stopped")
            }
        }
    }

    private func startStatsTimer() {
        guard statsTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.emitStats()
        }
        timer.resume()
        statsTimer = timer
    }

    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let k = Double(sorted.count - 1) * p
        let lo = Int(k.rounded(.down))
        let hi = Int(k.rounded(.up))
        if lo == hi { return sorted[lo] }
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (k - Double(lo))
    }

    private func emitStats() {
        stateLock.lock()
        let dropped = droppedCount
        stateLock.unlock()
        let droppedDelta = dropped - lastReportedDropped
        lastReportedDropped = dropped
        let presented = windowPresented
        let statuses = windowStatuses
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        let intervals = windowDisplayIntervals.sorted()
        let commits = windowCommitLatencies.sorted()
        let dt50 = percentile(intervals, 0.5) * 1000
        let dt95 = percentile(intervals, 0.95) * 1000
        let dtMax = (intervals.last ?? 0) * 1000
        let cm50 = percentile(commits, 0.5) * 1000
        let cm95 = percentile(commits, 0.95) * 1000
        let shown = activeProvider?() ?? false
        windowPresented = 0
        windowStatuses = [:]
        windowDisplayIntervals = []
        windowCommitLatencies = []
        log.log(String(
            format: "capture stats fps=%d dropped=%d shown=%d statuses=[%@] dt50=%.1f dt95=%.1f dtMax=%.1f commit50=%.1f commit95=%.1f",
            presented, droppedDelta, shown ? 1 : 0, statuses, dt50, dt95, dtMax, cm50, cm95
        ))
    }

    private func ensureScreenRecording() async throws {
        let preflight = CGPreflightScreenCaptureAccess()
        log.log("CGPreflightScreenCaptureAccess=\(preflight)")
        if preflight {
            return
        }
        let requested = CGRequestScreenCaptureAccess()
        log.log("CGRequestScreenCaptureAccess=\(requested)")
        // CGPreflight/CGRequest can disagree with the ScreenCaptureKit TCC
        // state on newer macOS. Let SCShareableContent/SCStream be the
        // authority; if permission is really missing they will throw.
    }

    private func startCapture(_ stream: SCStream) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.startCapture { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let callbackTime = CACurrentMediaTime()

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }

        let status = extractStatus(sampleBuffer)
        let displayTime = extractDisplayTime(sampleBuffer)

        stateLock.lock()
        if pending != nil {
            droppedCount += 1
        }
        pending = PendingFrame(
            status: status,
            displayTime: displayTime,
            callbackTime: callbackTime,
            surface: surface
        )
        let schedule = !mainScheduled
        if schedule {
            mainScheduled = true
        }
        stateLock.unlock()

        if schedule {
            DispatchQueue.main.async { [weak self] in
                self?.presentPendingOnMain()
            }
        }
    }

    private func presentPendingOnMain() {
        stateLock.lock()
        let frame = pending
        pending = nil
        mainScheduled = false
        stateLock.unlock()

        guard let frame, let handler = presentHandler else { return }
        let (commitTime, _) = handler(frame.surface)
        presentedCount += 1
        windowPresented += 1
        windowStatuses[frame.status, default: 0] += 1
        let dt = CMTimeGetSeconds(frame.displayTime)
        if dt.isFinite, dt > 0 {
            if let last = lastDisplayTime, dt > last {
                windowDisplayIntervals.append(dt - last)
            }
            lastDisplayTime = dt
        }
        let commitLatency = commitTime - frame.callbackTime
        if commitLatency.isFinite, commitLatency >= 0 {
            windowCommitLatencies.append(commitLatency)
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log.log("SCK stream stopped with error: \(error.localizedDescription)")
    }

    // MARK: - Attachments

    private func frameInfo(_ sampleBuffer: CMSampleBuffer) -> [SCStreamFrameInfo: Any]? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]] else {
            return nil
        }
        return attachments.first
    }

    private func extractStatus(_ sampleBuffer: CMSampleBuffer) -> String {
        guard let info = frameInfo(sampleBuffer),
              let raw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else {
            return "unknown"
        }
        switch status {
        case .complete: return "complete"
        case .idle: return "idle"
        case .blank: return "blank"
        case .suspended: return "suspended"
        case .started: return "started"
        case .stopped: return "stopped"
        @unknown default: return "unknown(\(raw))"
        }
    }

    private func extractDisplayTime(_ sampleBuffer: CMSampleBuffer) -> CMTime {
        if let info = frameInfo(sampleBuffer), let value = info[.displayTime] {
            if let time = value as? CMTime {
                return time
            }
            if let dict = value as? NSDictionary {
                let time = CMTimeMakeFromDictionary(dict as CFDictionary)
                if time.isValid {
                    return time
                }
            }
            if let number = value as? NSNumber {
                // ScreenCaptureKit on this OS boxes the mach absolute display
                // time as an NSNumber of host ticks.
                var info = mach_timebase_info_data_t()
                mach_timebase_info(&info)
                let ticks = number.uint64Value
                let nanos = Double(ticks) * Double(info.numer) / Double(info.denom)
                return CMTime(value: CMTimeValue(nanos), timescale: 1_000_000_000)
            }
            if !loggedDisplayTimeType {
                loggedDisplayTimeType = true
                log.log("SCK displayTime attachment type=\(type(of: value)) value=\(String(describing: value))")
            }
        }
        return CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    }
}
