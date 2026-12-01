import CoreGraphics
import Foundation
import HostCapture
import MediaCore
import os
import SessionTransport
import SessionTransportWebRTC
import WireProtocol

/// The host session's delegate: describes the displays, decides the stream, and runs capture
/// into the transport. Called on the session's queue; capture starts and stops on tasks.
final class HostMedia: HostSessionDelegate, @unchecked Sendable {
    enum Problem: Sendable {
        /// ScreenCaptureKit refused with -3801: the grant is missing or was revoked (spike S6).
        case screenRecordingDenied
        case captureFailed(String)
    }

    private let log = Logger(subsystem: "app.farside.host", category: "capture")
    private let lock = NSLock()
    private var transport: SessionTransport?
    private var capture: DisplayCapture?
    /// Bumped on every start and stop, so a start that finishes after a stop is undone.
    private var generation = 0
    private var streamedDisplay: UInt32?
    /// Set when the cursor's shape cannot be read: capture draws it instead (plan section 10).
    let cursorInVideo: Bool

    /// The display being streamed, for cursor reports.
    var streamedDisplayID: UInt32? { lock.withLock { streamedDisplay } }

    private let onState: @Sendable (SessionState, DeviceInfo?) -> Void
    private let onProblem: @Sendable (Problem) -> Void
    /// The iPad's input, replayed on this Mac.
    let input: HostInputHandler
    /// System audio goes here when the iPad asks for audio (plan section 10).
    let audio: InjectedAudioInput?

    // Stream quality (plan section 8, Phase 5). Guarded by `lock`.
    private var ladder: AdaptationLadder?
    private var ladderKey: String?
    private var congestion = CongestionDetector()
    /// The codec the transport negotiated, from its stats. HEVC until known.
    private var negotiated: VideoCodec = .hevc
    private var refinement = StaticRefinement()
    private var lastFrame: PixelBufferBox?
    private var refinements = 0
    private var latestEncoded: EncodedFrameReport?
    private var lastKeyFrameRequest: ContinuousClock.Instant?
    private let refineQueue = DispatchQueue(label: "farside.refine", qos: .userInteractive)
    private var refineTimer: DispatchSourceTimer?

    init(input: HostInputHandler, cursorInVideo: Bool, audio: InjectedAudioInput? = nil,
         onState: @escaping @Sendable (SessionState, DeviceInfo?) -> Void,
         onProblem: @escaping @Sendable (Problem) -> Void) {
        self.input = input
        self.audio = audio
        self.cursorInVideo = cursorInVideo
        self.onState = onState
        self.onProblem = onProblem
    }

    /// Capture counters since the last call: complete frames delivered, idle frames dropped.
    func takeCaptureCounters() -> CaptureCounters {
        lock.withLock { capture }?.takeCounters() ?? CaptureCounters()
    }

    func use(_ transport: SessionTransport?) {
        lock.withLock { self.transport = transport }
    }

    // MARK: HostSessionDelegate

    func hostSessionDisplays() -> [Farside_V1_Display] {
        Displays.current().map(Self.wire)
    }

    func hostSessionApply(_ request: Farside_V1_StreamConfig, client: DeviceInfo) -> Farside_V1_StreamConfigApplied? {
        let displays = Displays.current()
        guard let display = displays.first(where: { $0.id == request.displayID }) ?? displays.first(where: \.isMain) ?? displays.first
        else { return nil }
        // Fit what the iPad asked for, or else its panel.
        let fit = request.width > 0 && request.height > 0
            ? PixelSize(width: Int(request.width), height: Int(request.height))
            : PixelSize(width: Int(client.capabilities.maxWidth), height: Int(client.capabilities.maxHeight))
        let full = StreamSizing.size(display: display.pixels, fit: fit)
        if fit.width > 0, fit.height > 0 { lock.withLock { requestedAspect = Double(fit.width) / Double(fit.height) } }
        // The adaptation ladder's point (plan section 8): rung 5 is the full size, and lower
        // rungs shrink its long edge. Its frame rate never exceeds what the iPad asked for.
        let mode = Self.mode(request.quality)
        let limits = StreamLimits(maxKbps: request.maxBitrateKbps > 0 ? Int(request.maxBitrateKbps) : nil,
                                  maxFrameRate: request.maxFrameRate > 0 ? Int(request.maxFrameRate) : nil)
        let point = lock.withLock { () -> LadderPoint in
            let key = "\(display.id) \(full.longEdge) \(negotiated)"
            if var ladder, ladderKey == key {
                _ = ladder.reconfigure(mode: mode, limits: limits)
                self.ladder = ladder
            } else {
                ladder = AdaptationLadder(topLongEdge: full.longEdge, codec: negotiated, mode: mode, limits: limits)
                ladderKey = key
                congestion = CongestionDetector()
            }
            return ladder!.current
        }
        let size = StreamSizing.size(display: display.pixels, fit: fit, maxLongEdge: min(point.longEdge, full.longEdge))
        let rate = min(Int(request.frameRate == 0 ? 60 : request.frameRate), 60, point.frameRate)
        let codec = lock.withLock { negotiated }
        log.info("stream \(display.id) at \(size.description, privacy: .public), \(rate) fps, \(point.description, privacy: .public) for \(client.model, privacy: .public)")
        return .with {
            $0.displayID = display.id
            $0.width = UInt32(size.width)
            $0.height = UInt32(size.height)
            $0.frameRate = UInt32(rate)
            $0.codec = codec == .hevc ? .hevc : .h264
            $0.rung = UInt32(point.rung)
            $0.maxBitrateKbps = UInt32(point.ceilingKbps)
            $0.audio = request.audio && audio != nil
            $0.quality = request.quality == .unspecified ? .balanced : request.quality
            $0.contentRect = .with { $0.width = Float(size.width); $0.height = Float(size.height) }
            $0.scale = Float(Double(size.width) / display.bounds.width)
        }
    }

    func hostSessionStartMedia(_ applied: Farside_V1_StreamConfigApplied) {
        let settings = CaptureSettings(width: Int(applied.width), height: Int(applied.height),
                                       framesPerSecond: Int(applied.frameRate),
                                       capturesAudio: applied.audio && audio != nil, showsCursor: cursorInVideo)
        stopRefinement()
        let started = lock.withLock { () -> Int in
            streamedDisplay = applied.displayID
            generation += 1
            restarts = []
            return generation
        }
        startCapture(displayID: CGDirectDisplayID(applied.displayID), settings: settings, generation: started)
    }

    /// Restarts in the last minute. ScreenCaptureKit stops every stream on the Mac by itself at
    /// times, for example when macOS purges caches because the disk is nearly full (-3821, "stopped
    /// by the system"). The session survives that by starting capture again; only a stop that keeps
    /// coming back ends it.
    private var restarts: [ContinuousClock.Instant] = []
    private static let maxRestartsPerMinute = 3

    private func startCapture(displayID: CGDirectDisplayID, settings: CaptureSettings, generation started: Int) {
        let capture = lock.withLock { () -> DisplayCapture? in
            guard generation == started else { return nil }
            let transport = self.transport
            let audio = settings.capturesAudio ? self.audio : nil
            let capture = DisplayCapture(
                onFrame: { [weak self] frame in
                    FrameTimeline.shared.mark(.captured, at: frame.arrivalTicks)
                    transport?.push(frame.pixels, timestampNs: Int64(HostClock.seconds(frame.displayTicks) * 1_000_000_000))
                    self?.frameSent(frame.pixels)
                },
                onAudio: audio.map { input -> CapturedAudioHandler in
                    { left, right, frames, ticks in input.push(left: left, right: right, frames: frames, hostTime: ticks) }
                },
                onStop: { [weak self] error in
                    guard let self, let error else { return }
                    self.captureStopped(error, displayID: displayID, settings: settings, generation: started)
                })
            self.capture = capture
            return capture
        }
        guard let capture else { return }
        Task { [self] in
            do {
                try await capture.start(displayID: displayID, settings: settings)
                log.info("capture started")
                // Stopped while starting: undo.
                if lock.withLock({ self.generation != started }) { await capture.stop() }
            } catch {
                log.error("capture failed: \(String(describing: error), privacy: .public)")
                let denied = CaptureError.isPermissionDenied(error) ? true : await ScreenRecordingAccess.live() == false
                onProblem(denied ? .screenRecordingDenied : .captureFailed("\(error)"))
            }
        }
    }

    private func captureStopped(_ error: Error, displayID: CGDirectDisplayID, settings: CaptureSettings, generation started: Int) {
        if CaptureError.isPermissionDenied(error) { return onProblem(.screenRecordingDenied) }
        // A grant revoked mid-stream can stop capture with another error. Ask ScreenCaptureKit
        // whether the grant is still there before restarting (spike S6: its answer is the live one).
        Task { [self] in
            if await ScreenRecordingAccess.live() == false {
                onProblem(.screenRecordingDenied)
            } else {
                restartAfterStop(error, displayID: displayID, settings: settings, generation: started)
            }
        }
    }

    private func restartAfterStop(_ error: Error, displayID: CGDirectDisplayID, settings: CaptureSettings, generation started: Int) {
        let now = ContinuousClock.now
        let retry = lock.withLock { () -> Bool in
            guard generation == started else { return false }
            restarts = restarts.filter { now - $0 < .seconds(60) } + [now]
            return restarts.count <= Self.maxRestartsPerMinute
        }
        guard retry else {
            if lock.withLock({ generation == started }) { onProblem(.captureFailed("\(error)")) }
            return
        }
        log.error("capture stopped by the system, restarting: \(String(describing: error), privacy: .public)")
        startCapture(displayID: displayID, settings: settings, generation: started)
    }

    func hostSessionStopMedia() {
        stopRefinement()
        let capture = lock.withLock { () -> DisplayCapture? in
            generation += 1
            defer { self.capture = nil }
            return self.capture
        }
        guard let capture else { return }
        Task { [log] in
            await capture.stop()
            log.info("capture stopped")
        }
    }

    func hostSessionStateChanged(_ state: SessionState, client: DeviceInfo?) {
        switch state {
        case .securing:
            input.sessionStarted()
        case .paused, .recovering:
            input.releaseAll(reason: "\(state)")
        case .ended:
            input.sessionEnded()
        case .idle, .ringing, .negotiating, .streaming:
            break
        }
        onState(state, client)
    }

    func hostSessionInput(_ body: Envelope.OneOf_Body, seq: UInt32) {
        input.handle(body, seq: seq)
    }

    /// Clipboard messages go to the Mac's clipboard handler (plan section 10).
    var onClipboard: (@Sendable (Envelope.OneOf_Body) -> Void)? {
        get { lock.withLock { clipboardHandler } }
        set { lock.withLock { clipboardHandler = newValue } }
    }
    private var clipboardHandler: (@Sendable (Envelope.OneOf_Body) -> Void)?

    func hostSessionClipboard(_ body: Envelope.OneOf_Body) {
        onClipboard?(body)
    }

    /// At most one key frame every 300 ms on the iPad's request (plan section 8, key frame policy).
    func hostSessionKeyFrameRequested() {
        let now = ContinuousClock.now
        let send = lock.withLock { () -> Bool in
            if let last = lastKeyFrameRequest, now - last < .milliseconds(300) { return false }
            lastKeyFrameRequest = now
            return true
        }
        if send { lock.withLock { transport }?.requestKeyFrame() }
    }

    // MARK: Stream quality (plan section 8, Phase 5)

    static func mode(_ quality: Farside_V1_QualityPreference) -> QualityMode {
        switch quality {
        case .sharper: .sharper
        case .smoother: .smoother
        default: .balanced
        }
    }

    /// The iPad's screen shape from its last request, width over height, for match iPad shape.
    var clientAspect: Double? { lock.withLock { requestedAspect } }
    private var requestedAspect: Double?

    /// The ladder's current point, for the sender's limits.
    var currentPoint: LadderPoint? { lock.withLock { ladder?.current } }

    /// A frame left the encoder: the newest one is the clock map's pair.
    func encoded(_ report: EncodedFrameReport) {
        lock.withLock { latestEncoded = report }
    }

    /// The newest frame's RTP timestamp and capture time, for the iPad's frame age.
    func clockMap() -> Farside_V1_ClockMap? {
        guard let report = lock.withLock({ latestEncoded }), report.captureNs > 0 else { return nil }
        return .with {
            $0.rtpTimestamp = report.rtpTimestamp
            $0.hostTimeUs = UInt64(report.captureNs / 1000)
        }
    }

    /// One second of the quality loop: feeds the ladder and returns the stats report for the iPad,
    /// and whether the ladder moved, in which case the session applies the stream again.
    func qualityTick(stats: TransportStats, counters: EncoderCounters, at time: Double) -> (report: Farside_V1_StatsReport, moved: Bool) {
        let codec: VideoCodec? = stats.codec.map { $0.uppercased().contains("H264") ? .h264 : .hevc }
        // The bandwidth estimate, for stepping up and for the stats overlay. Stepping down waits
        // for loss or queueing delay: a still desktop keeps the estimate low on any network.
        let estimateKbps = (stats.availableOutgoingBitrate ?? stats.targetBitrate).map { $0 / 1000 }
        let senderCounters = SenderCounters(bytesSent: stats.bytesSent, packetsSent: stats.packetsSent,
                                            packetsLost: stats.remotePacketsLost,
                                            roundTrip: stats.remoteRoundTripTime ?? stats.roundTripTime)
        // Pressure: the encoder could not keep up and the gate dropped a quarter of the frames.
        let pressured = counters.frames >= 10 && counters.droppedAtGate * 4 >= counters.frames
        return lock.withLock {
            if let codec, codec != negotiated {
                negotiated = codec
                log.info("negotiated \(codec.rawValue, privacy: .public)")
            }
            var moved = false
            congestion.add(senderCounters, at: time)
            if var ladder, let estimateKbps {
                let sample = congestion.sample(estimateKbps: estimateKbps, pressured: pressured)
                if let point = ladder.update(sample, at: time) {
                    let why = [pressured ? "pressured" : nil,
                               congestion.lossFraction >= CongestionDetector.lossThreshold ? "loss \(Int(congestion.lossFraction * 100))%" : nil,
                               congestion.queueingDelay >= CongestionDetector.queueingThreshold ? "queueing \(Int(congestion.queueingDelay * 1000)) ms" : nil]
                        .compactMap { $0 }.joined(separator: ", ")
                    log.info("ladder: \(point.description, privacy: .public) at \(Int(estimateKbps)) kbps, sending \(Int(sample.sendingKbps ?? 0)) kbps\(why.isEmpty ? "" : ", " + why, privacy: .public)")
                    moved = true
                }
                self.ladder = ladder
            }
            let point = ladder?.current
            let report = Farside_V1_StatsReport.with {
                $0.rung = UInt32(point?.rung ?? 0)
                $0.frameRate = UInt32(point?.frameRate ?? 0)
                $0.width = UInt32(stats.frameWidth ?? 0)
                $0.height = UInt32(stats.frameHeight ?? 0)
                $0.codec = negotiated == .hevc ? .hevc : .h264
                $0.estimateKbps = UInt32(max(0, estimateKbps ?? 0))
                $0.targetKbps = UInt32(max(0, (stats.targetBitrate ?? 0) / 1000))
                $0.encodeMs = Float(counters.averageEncodeMs)
                $0.framesSent = UInt32(counters.frames)
                $0.refinements = UInt32(refinements)
                $0.droppedAtGate = UInt32(counters.droppedAtGate)
            }
            refinements = 0
            return (report, moved)
        }
    }

    /// A captured frame with new content went to the encoder: refinement starts over, and keeps
    /// this frame to send again once motion stops (plan section 8, static screen refinement).
    private func frameSent(_ pixels: PixelBufferBox) {
        let now = HostClock.seconds(HostClock.now())
        let needsTimer = lock.withLock { () -> Bool in
            lastFrame = pixels
            refinement.frameSent(at: now)
            return refineTimer == nil
        }
        if needsTimer { startRefinementTimer() }
    }

    private func startRefinementTimer() {
        let timer = DispatchSource.makeTimerSource(queue: refineQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.refineTick() }
        let started = lock.withLock { () -> Bool in
            guard refineTimer == nil else { return false }
            refineTimer = timer
            return true
        }
        if started { timer.resume() }
    }

    private func refineTick() {
        let now = HostClock.now()
        var finished: DispatchSourceTimer?
        let due = lock.withLock { () -> (PixelBufferBox, SessionTransport)? in
            guard refinement.tick(at: HostClock.seconds(now)), let frame = lastFrame, let transport else {
                // Done refining: let go of the frame, so the capture pool gets its surface back,
                // and stop ticking until motion starts again.
                if !refinement.isRefining {
                    lastFrame = nil
                    finished = refineTimer
                    refineTimer = nil
                }
                return nil
            }
            refinements += 1
            return (frame, transport)
        }
        finished?.cancel()
        guard let (frame, transport) = due else { return }
        transport.push(frame, timestampNs: Int64(HostClock.seconds(now) * 1_000_000_000))
    }

    private func stopRefinement() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            refinement.reset()
            lastFrame = nil
            defer { refineTimer = nil }
            return refineTimer
        }
        timer?.cancel()
    }

    // MARK: Wire form

    static func wire(_ d: DisplayInfo) -> Farside_V1_Display {
        .with {
            $0.id = d.id
            $0.name = d.name
            $0.pixelWidth = UInt32(d.pixels.width)
            $0.pixelHeight = UInt32(d.pixels.height)
            $0.pointWidth = d.bounds.width
            $0.pointHeight = d.bounds.height
            $0.scale = d.scale
            $0.originX = d.bounds.minX
            $0.originY = d.bounds.minY
            $0.main = d.isMain
            $0.builtIn = d.isBuiltIn
            $0.refreshRate = d.refreshRate
        }
    }
}
