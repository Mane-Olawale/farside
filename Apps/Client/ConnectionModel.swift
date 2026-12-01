import BackendClient
import ClientInput
import ClientVideo
import Foundation
import MediaCore
import Network
import Observation
import os
import Pairing
import QuartzCore
import SessionTransport
import SessionTransportWebRTC
import Synchronization
import UIKit
import WireProtocol

/// One second of numbers for the stats overlay (plan section 16). Nil where unknown.
struct StatsSnapshot: Equatable {
    var path: String?
    var roundTripMs: Double?
    var framesReceived: Double?
    var framesDecoded: Double?
    var framesPresented: Int = 0
    var bitrateMbps: Double?
    var resolution: String?
    var codec: String?
    var decodeMs: Double?
    var jitterBufferMs: Double?
    var packetsLost: Double?
    var freezes: Double?
    var framesDropped: Double?
    var replacedBeforeRefresh: Int = 0
    var skippedRefreshes: Int = 0
    // Phase 5: the Mac's side, and frame age.
    var rung: Int?
    var frameRate: Int?
    var estimateMbps: Double?
    var hostEncodeMs: Double?
    var refinements: Int = 0
    var frameAgeP50: Double?
    var frameAgeP95: Double?
    var limitReasons: [String] = []
}

/// What every stream request carries besides the display: the person's preferences and the
/// iPad's caps (plan section 7, quality and device conditions).
struct StreamOptions: Sendable, Equatable {
    var quality: Farside_V1_QualityPreference = .balanced
    var audio = true
    var limits = StreamLimits.none
}

/// One session from the iPad's side: signaling, the transport, decode, presentation and stats.
/// Views read it; the session work runs in `ClientSession` and the transport (plan section 5,
/// rule 3).
@MainActor
@Observable
final class ConnectionModel: Identifiable {
    /// How this connection reaches the Mac (plan section 12).
    enum Route {
        /// Same network, or a typed address: signaling straight to the Mac.
        case lan(DiscoveredHost)
        /// Anywhere else: signaling through the backend, with its STUN and TURN servers.
        case internet(api: BackendAPI, router: SignalRouter, relay: ClientBackend.RelayMode)
    }

    let id = UUID()
    let route: Route
    /// The paired Mac this connection must reach: its pinned key is checked at every step.
    let peer: PairedPeer
    var name: String { peer.name }
    /// Why connecting failed before a session existed, such as the service being down.
    private(set) var setupError: String?
    /// The id to quote for an internal error: the Mac's, if its Bye carried one, else this
    /// iPad's, which is logged here (plan section 15).
    @ObservationIgnored private(set) lazy var diagnosticsID: String = {
        if let detail = session?.endDetail, !detail.isEmpty { return detail }
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
        log.error("internal error, diagnostics id \(id, privacy: .public)")
        return id
    }()

    /// The Mac's displays, for the toolbar's picker (plan section 10).
    private(set) var displays: [Farside_V1_Display] = []

    func displaysChanged(_ displays: [Farside_V1_Display]) {
        self.displays = displays
    }

    /// Streams another of the Mac's displays, fitted to this screen.
    func switchDisplay(_ id: UInt32) {
        guard id != applied?.displayID else { return }
        note("switching to display \(id)")
        session?.requestStream(Self.streamRequest(displays: displays, screenPixels: screenPixels, preferred: id, options: options))
    }

    /// The next display in the Mac's arrangement, left to right, wrapping (plan section 10).
    func nextDisplay() {
        let ordered = displays.sorted { ($0.originX, $0.originY) < ($1.originX, $1.originY) }
        guard ordered.count > 1, let current = ordered.firstIndex(where: { $0.id == applied?.displayID }) else { return }
        switchDisplay(ordered[(current + 1) % ordered.count].id)
    }

    // MARK: Stream preferences and conditions (Phase 5)

    @ObservationIgnored let preferences = StreamPreferences.shared
    @ObservationIgnored private let conditions = DeviceConditionsMonitor()
    @ObservationIgnored private let frameAges = FrameAgeTracker()
    @ObservationIgnored private var playout: AudioPlayout?
    /// The Picture in Picture experiment, when on in Settings.
    @ObservationIgnored private var pip: PictureInPicture?

    /// What the next request carries.
    var options: StreamOptions {
        StreamOptions(quality: preferences.wireQuality, audio: preferences.audio, limits: conditions.conditions.limits)
    }

    /// The quality, data saver or audio choice changed: ask the Mac again for the same display.
    func preferencesChanged() {
        conditions.setDataSaver(preferences.dataSaver)
        playout?.setMuted(preferences.muted)
        requestCurrentStream()
    }

    private func requestCurrentStream() {
        guard state == .streaming, let applied else { return }
        session?.requestStream(Self.streamRequest(displays: displays, screenPixels: screenPixels,
                                                  preferred: applied.displayID, options: options))
    }

    /// The Mac lowered quality to keep up: a slow connection, shown as a small banner (plan
    /// section 17, network profiles: poor).
    var slowConnection: Bool { state == .streaming && (stats.rung ?? 5) <= 1 }

    func hostReport(_ body: Envelope.OneOf_Body) {
        switch body {
        case .statsReport(let report):
            stats.rung = Int(report.rung)
            stats.frameRate = Int(report.frameRate)
            stats.estimateMbps = Double(report.estimateKbps) / 1000
            stats.hostEncodeMs = Double(report.encodeMs)
            stats.refinements = Int(report.refinements)
        case .clockMap(let map):
            frameAges.setClockMap(RTPClockMap(rtpTimestamp: map.rtpTimestamp, hostMicroseconds: map.hostTimeUs))
        default:
            break
        }
    }

    /// A notice from the Mac that does not end the session, shown over the picture.
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    func show(_ notice: Farside_V1_Notice) {
        let text: String? = switch notice.code {
        case .accessibilityLost: "\(name) can't be controlled right now: Farside Host needs Accessibility. Allow it on the Mac, in Farside Host's Permissions."
        case .screenRecordingLost: "\(name) stopped sharing its screen: Farside Host needs Screen Recording."
        case .unspecified, .UNRECOGNIZED: nil
        }
        guard let text else { return }
        self.notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// Reconnecting by itself after the network dropped (plan section 15, automatic retry).
    private(set) var reconnecting = false
    @ObservationIgnored private var everStreamed = false
    @ObservationIgnored private var inForeground = true
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// The display shown last, asked for again after a reconnect.
    @ObservationIgnored private var lastDisplay: UInt32?
    /// Ended by the person, so nothing reconnects.
    @ObservationIgnored private var closedByUser = false
    /// The next attempt asks the Mac to end its current session (plan section 6, take over).
    @ObservationIgnored private var takeOverNext = false

    /// The Mac was busy with another device: try again, ending that session.
    func takeOver() {
        takeOverNext = true
        attempt()
    }

    /// The session's recent log lines (states, path and transport errors; never input or
    /// keys), for the Details list when a connection fails.
    private(set) var recentLog: [String] = []

    func note(_ line: String) {
        let stamp = Date().formatted(.dateTime.hour().minute().second())
        recentLog.append("\(stamp) \(line)")
        if recentLog.count > 40 { recentLog.removeFirst(recentLog.count - 40) }
    }
    /// The backend's session id, for the session record. Internet only.
    @ObservationIgnored private(set) var backendSession: String?
    @ObservationIgnored private let credentials: SessionCredentials

    private(set) var state: SessionState = .idle
    private(set) var hostInfo: DeviceInfo?
    private(set) var applied: Farside_V1_StreamConfigApplied?
    private(set) var stats = StatsSnapshot()
    /// From tapping Connect to the first frame on the display (Phase 1 exit criterion: 2 s).
    private(set) var timeToFirstFrame: Double?
    var showsStats = true
    /// The floating toolbar (plan section 7); a three-finger tap shows or hides it.
    var showsToolbar = true
    /// Direct touch or trackpad (plan section 7, input mode). Remembered on this iPad.
    var inputMode: TouchGestureRecognizer.Mode = TouchGestureRecognizer.Mode(
        rawValue: UserDefaults.standard.string(forKey: "inputMode") ?? "") ?? .direct {
        didSet { UserDefaults.standard.set(inputMode.rawValue, forKey: "inputMode") }
    }
    /// Runs on the main thread when the Mac applies a new stream configuration.
    @ObservationIgnored var onAppliedChange: (() -> Void)?
    /// Keys, modifiers and text for this session.
    @ObservationIgnored private(set) lazy var keyboard: KeyboardModel = {
        let keyboard = KeyboardModel { [weak self] body in self?.sendInput(body) }
        keyboard.beforePaste = { [weak self] then in
            guard let self, let clipboard = self.clipboard else { return then() }
            clipboard.beforePaste(then: then)
        }
        // Control-Option-Command-N: the next display (plan section 10; Phase 6).
        keyboard.localShortcut = { [weak self] usage, modifiers in
            guard usage == 0x11, modifiers.contains(.leftControl) || modifiers.contains(.rightControl),
                  !modifiers.isDisjoint(with: .option), !modifiers.isDisjoint(with: .command) else { return false }
            self?.nextDisplay()
            return true
        }
        return keyboard
    }()
    @ObservationIgnored let settings = ClientSettings.shared
    /// The clipboard for this session (plan section 10). Exists while streaming.
    @ObservationIgnored private var clipboard: ClientClipboard?
    /// Pointer lock (plan section 9, hardware pointer): relative movement for apps that grab the
    /// mouse. Full screen only.
    var pointerLocked = false {
        didSet { if oldValue != pointerLocked { onPointerLockChange?() } }
    }
    @ObservationIgnored var onPointerLockChange: (() -> Void)?

    /// Settings changed: the keyboard and the session view pick them up.
    func settingsChanged() {
        keyboard.typeWhatISee = settings.typeWhatISee
        keyboard.setRemaps(settings.remaps)
        onAppliedChange?()
    }

    func clipboardMessage(_ body: Envelope.OneOf_Body) {
        clipboard?.received(body)
    }

    /// The Paste to Mac button: the text goes to the Mac's clipboard, then Command V.
    func pasteToMac(_ text: String) {
        guard let clipboard else { return }
        clipboard.paste(text) { [weak self] in self?.keyboard.chord(.leftCommand, KeyboardModel.vUsage) }
    }

    /// The video surface. Lives as long as this connection.
    @ObservationIgnored let surface = VideoSurfaceView()
    @ObservationIgnored private var presenter: VideoPresenter?
    /// The Mac's cursor: shapes, the one in use, and its predicted position.
    @ObservationIgnored private(set) var cursor: CursorModel?
    @ObservationIgnored private var session: ClientSession?
    @ObservationIgnored private var transport: WebRTCTransport?
    @ObservationIgnored private var link: ClientLink?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var previous: TransportStats?
    @ObservationIgnored private var connectStarted: CFTimeInterval = 0
    @ObservationIgnored private let log = Logger(subsystem: "app.farside.client", category: "session")

    init(route: Route, peer: PairedPeer, credentials: SessionCredentials) {
        self.route = route
        self.peer = peer
        self.credentials = credentials
    }

    func start() {
        connectStarted = CACurrentMediaTime()
        switch route {
        case .lan(let host):
            let takeOver = takeOverNext
            takeOverNext = false
            begin(signaling: SignalingConnection.connect(to: host.endpoint, credentials: credentials, peer: peer.id, takeOver: takeOver),
                  configuration: .lan)
        case let .internet(api, router, relay):
            let relayOnly = relay != .off
            let takeOver = takeOverNext
            takeOverNext = false
            state = .ringing
            Task {
                do {
                    let created = try await api.createSession(to: peer.id.rawValue, takeOver: takeOver)
                    guard state == .ringing else { return }  // Cancelled meanwhile.
                    backendSession = created.session
                    let log = self.log
                    let signaling = BackendSignaling(api: api, credentials: credentials, session: created.session, peer: peer.id,
                                                     role: .client, router: router, log: { [weak self] line in
                                                         log.info("\(line, privacy: .public)")
                                                         Task { @MainActor in self?.note(line) }
                                                     })
                    var servers = created.iceServers.map { TransportIceServer(urls: $0.urls, username: $0.username, credential: $0.credential) }
                    if relay == .tls {
                        // Only TURN over TLS on 443, as on a network that blocks UDP.
                        servers = servers.compactMap { server in
                            let urls = server.urls.filter { $0.hasPrefix("turns:") && $0.contains(":443") }
                            return urls.isEmpty ? nil : TransportIceServer(urls: urls, username: server.username, credential: server.credential)
                        }
                    }
                    note("internet path, relay \(relay.rawValue), \(servers.count) ICE servers")
                    let hasRelay = servers.contains { $0.urls.contains { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") } }
                    if relayOnly, !hasRelay {
                        // Relay only allows no other path, so with no TURN server nothing can connect.
                        setupError = "Relay is forced on, but the Farside service has no relay server for it. Set Relay to Off under Your Macs."
                        signaling.close()
                        state = .ended(.internalError)
                        return
                    }
                    begin(signaling: signaling, configuration: .internet(iceServers: servers, relayOnly: relayOnly))
                } catch {
                    log.error("could not create the session: \(String(describing: error), privacy: .public)")
                    setupError = (error as? BackendError).map { Self.explain($0, mac: peer.name) } ?? "Could not start a session with \(peer.name)."
                    state = .ended(.internalError)
                }
            }
        }
    }

    static func explain(_ error: BackendError, mac: String) -> String {
        switch error {
        case .unauthorized: "Sign in again to reach \(mac) over the internet."
        case .notFound: "\(mac) is no longer on this account."
        case .unavailable: "The Farside service is unavailable. Macs on this network still work."
        case .rateLimited: "Too many attempts. Wait a minute and try again."
        case .network: "This iPad is offline."
        case .rejected, .malformed: "Could not start a session with \(mac)."
        }
    }

    private func begin(signaling: any SignalingChannel, configuration: TransportConfiguration) {
        guard let presenter = VideoPresenter(layer: surface.metalLayer) else {
            state = .ended(.internalError)
            return
        }
        surface.onDrawableSize = { presenter.setDrawableSize($0) }
        presenter.start()
        self.presenter = presenter

        let cursor = CursorModel(presenter: presenter)
        self.cursor = cursor
        let link = ClientLink(model: self, preferredDisplay: lastDisplay, options: options, frameAges: frameAges)
        link.cursor.withLock { $0 = cursor }
        let log = self.log
        let session = ClientSession(signaling: signaling, local: Self.deviceInfo(), delegate: link,
                                    log: { [weak self] text in
                                        log.info("\(text, privacy: .public)")
                                        Task { @MainActor in self?.note(text) }
                                    })
        let firstFrame = FirstFrameClock(start: connectStarted) { [weak self] seconds in
            Task { @MainActor in self?.timeToFirstFrame = seconds }
        }
        let frameAges = self.frameAges
        // System audio (plan section 10): played unless the person turned it off.
        let playout: AudioPlayout? = preferences.audio ? AudioPlayout() : nil
        playout?.setMuted(preferences.muted)
        self.playout = playout
        let keyFrames = KeyFrameAsker { [weak session] in session?.requestKeyFrame() }
        if settings.pictureInPicture, PictureInPicture.isSupported, pip == nil {
            let pip = PictureInPicture()
            pip.view.frame = surface.bounds
            pip.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            surface.addSubview(pip.view)
            self.pip = pip
        }
        let pipFeed = pip?.feed
        let transport = WebRTCTransport(
            role: .client, configuration: configuration,
            audio: playout.map { .receive($0) } ?? .none,
            makeDecoder: { _ in AskingDecoder(VideoDecoder(), onFailure: keyFrames.ask) },
            handlers: session.transportHandlers(frame: { pixels, rtp in
                pipFeed?.enqueue(pixels)
                presenter.enqueue(pixels) { _, times in
                    if firstFrame.pending { firstFrame.presented(times) }
                    frameAges.presented(rtp: rtp, presentedSeconds: times.presentedSeconds)
                }
            }))
        conditions.onChange = { [weak self] in self?.requestCurrentStream() }
        conditions.start(dataSaver: preferences.dataSaver)
        self.link = link
        self.session = session
        self.transport = transport
        session.start(transport: transport)
        startStats()
    }

    // MARK: Input and drawing, for the session view controller

    /// Sends input to the Mac. Returns the envelope sequence number, or nil when not connected.
    @discardableResult
    func sendInput(_ body: Envelope.OneOf_Body) -> UInt32? {
        guard state == .streaming, let session else { return nil }
        return session.sendInput(body)
    }

    /// Where the video and cursor are drawn from the next refresh on.
    func setScene(_ scene: RenderScene) {
        presenter?.setScene(scene)
    }

    func disconnect() {
        conditions.stop()
        pip?.stop()
        pip?.view.removeFromSuperview()
        pip = nil
        closedByUser = true
        retryTask?.cancel()
        reconnecting = false
        if state.isActive { session?.end(.userEnded) }
        statsTask?.cancel()
        statsTask = nil
        presenter?.stop()
    }

    /// The app left the foreground (plan section 7, app lifecycle): the session pauses, so the
    /// Mac stops capture and releases held input, and resumes on return.
    func appBackgrounded() {
        // The Picture in Picture experiment keeps the session running in its small window.
        if pip != nil, state == .streaming { return }
        inForeground = false
        // A reconnect in progress stops here and starts again on return. Clearing the flag
        // matters: left set, the return would see a reconnect "running" and never start one.
        retryTask?.cancel()
        retryTask = nil
        reconnecting = false
        guard state == .streaming || state == .recovering, let session else { return }
        // A few seconds to get the Pause out before iPadOS suspends the app.
        let task = UIApplication.shared.beginBackgroundTask(withName: "Pause the session")
        session.pause()
        Task {
            try? await Task.sleep(for: .seconds(1))
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    func appForegrounded() {
        inForeground = true
        if state == .paused {
            session?.resume()
        } else if case .ended(let reason) = state, shouldReconnect(after: reason) {
            reconnect()
        }
    }

    /// Whether the ended screen offers Reconnect: the reasons a second try can fix.
    func canRetry(after reason: SessionEndReason) -> Bool {
        !reconnecting && [.networkLost, .pathTimeout, .ringTimeout, .hostSleeping].contains(reason)
    }

    private func shouldReconnect(after reason: SessionEndReason) -> Bool {
        guard everStreamed, !closedByUser else { return false }
        return [.networkLost, .pathTimeout].contains(reason)
    }

    /// Waits for a network, then connects again: up to 3 attempts, 1, 2 and 4 seconds apart, the
    /// first as soon as the network is there (plan section 15, automatic retry).
    private func reconnect() {
        guard inForeground, !reconnecting else { return }
        reconnecting = true
        note("reconnecting")
        retryTask = Task { [weak self] in
            await Self.waitForNetwork()
            for delay in [0.0, 1.0, 2.0, 4.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.reconnecting else { return }
                self.attempt()
                // Wait for this attempt to stream or end. It starts from idle, so an attempt
                // whose first state has not arrived yet is not taken for one that ended.
                while !Task.isCancelled, self.state != .streaming, self.state == .idle || self.state.isActive {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if Task.isCancelled { return }
                if self.state == .streaming { return }
            }
            self?.reconnecting = false
        }
    }

    /// Reconnect from the ended screen, for when the automatic attempts ran out.
    func retry() {
        guard !reconnecting else { return }
        closedByUser = false
        reconnect()
    }

    private func attempt() {
        statsTask?.cancel()
        statsTask = nil
        transport?.close()
        presenter?.stop()
        session = nil
        transport = nil
        previous = nil
        setupError = nil
        state = .idle
        start()
    }

    private static func waitForNetwork() async {
        let monitor = NWPathMonitor()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                if path.status == .satisfied, once.take() { continuation.resume() }
            }
            monitor.start(queue: DispatchQueue(label: "farside.client.path"))
        }
        monitor.cancel()
    }

    // MARK: From the session, via ClientLink

    func sessionChanged(_ state: SessionState, host: DeviceInfo?) {
        self.state = state
        if let host { hostInfo = host }
        UIApplication.shared.isIdleTimerDisabled = state.isActive
        if state == .streaming {
            everStreamed = true
            reconnecting = false
            if clipboard == nil {
                clipboard = ClientClipboard { [weak self] body in self?.session?.sendClipboard(body) }
            }
            settingsChanged()
        } else if !state.isActive {
            clipboard = nil
        }
        if case .ended(let reason) = state {
            log.info("ended: \(reason.rawValue, privacy: .public)")
            statsTask?.cancel()
            recordEnded(reason)
            if shouldReconnect(after: reason) { reconnect() }
        }
    }

    func appliedChanged(_ applied: Farside_V1_StreamConfigApplied) {
        self.applied = applied
        lastDisplay = applied.displayID
        cursor?.setDisplay(applied.displayID)
        onAppliedChange?()
    }

    func roundTrip(_ seconds: Double) {
        stats.roundTripMs = seconds * 1000
    }

    /// What to ask the Mac for: its main display, fitted to this screen in pixels.
    /// The display shown before a reconnect if it is still there, else the main one.
    nonisolated static func streamRequest(displays: [Farside_V1_Display], screenPixels: CGSize,
                                          preferred: UInt32? = nil, options: StreamOptions = StreamOptions()) -> Farside_V1_StreamConfig {
        let display = displays.first { $0.id == preferred } ?? displays.first(where: \.main) ?? displays.first
        return .with {
            $0.displayID = display?.id ?? 0
            $0.width = UInt32(screenPixels.width)
            $0.height = UInt32(screenPixels.height)
            $0.frameRate = 60
            $0.codecPreference = [.hevc, .h264]
            $0.quality = options.quality
            $0.audio = options.audio
            $0.maxBitrateKbps = UInt32(options.limits.maxKbps ?? 0)
            $0.maxFrameRate = UInt32(options.limits.maxFrameRate ?? 0)
        }
    }

    /// This screen's size in pixels, the right way round for the current orientation.
    var screenPixels: CGSize {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let scene else { return CGSize(width: 2752, height: 2064) }
        let native = scene.screen.nativeBounds.size
        let landscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
        let long = max(native.width, native.height), short = min(native.width, native.height)
        return landscape ? CGSize(width: long, height: short) : CGSize(width: short, height: long)
    }

    // MARK: Stats

    private func startStats() {
        FrameTimeline.shared.reset()
        let timing = TimingLog()
        statsTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let transport = self.transport else { return }
                let current = await transport.stats()
                self.update(with: current)
                tick += 1
                if tick % 5 == 0 {
                    let s = self.stats
                    timing.write(String(format: "rtt %.0f ms, jitter buffer %.1f ms; ", s.roundTripMs ?? -1, s.jitterBufferMs ?? -1)
                                 + FrameTimeline.shared.summary())
                }
            }
        }
    }

    /// The path kind for the overlay and the session record (plan section 12, path quality):
    /// both host candidates is the same network, any relay candidate is the relay, else direct.
    nonisolated static func pathType(local: String?, remote: String?) -> String? {
        guard let local, let remote else { return nil }
        if local == "relay" || remote == "relay" { return "relay" }
        return local == "host" && remote == "host" ? "lan" : "direct"
    }

    // MARK: Session record (internet sessions; plan section 13)

    @ObservationIgnored private var reportedConnected = false
    @ObservationIgnored private var recordPath: String?
    @ObservationIgnored private var bitrateSamples: [Double] = []
    @ObservationIgnored private var rttSamples: [Double] = []

    private func record(path: String?, bitrateMbps: Double?, rttMs: Double?) {
        guard case let .internet(api, _, _) = route, let session = backendSession else { return }
        if let path { recordPath = path }
        if state == .streaming {
            if let bitrateMbps { bitrateSamples.append(bitrateMbps) }
            if let rttMs { rttSamples.append(rttMs) }
        }
        guard !reportedConnected, state == .streaming, let path = recordPath else { return }
        reportedConnected = true
        Task { try? await api.report(SessionReport(type: .connected, pathType: path), session: session) }
    }

    private func recordEnded(_ reason: SessionEndReason) {
        guard case let .internet(api, _, _) = route, let session = backendSession else { return }
        func average(_ values: [Double]) -> Int? { values.isEmpty ? nil : Int(values.reduce(0, +) / Double(values.count)) }
        let report = SessionReport(type: .ended, pathType: recordPath, endReason: reason.rawValue,
                                   avgBitrate: average(bitrateSamples.map { $0 * 1000 }), avgRtt: average(rttSamples))
        Task { try? await api.report(report, session: session) }
    }

    private func update(with s: TransportStats) {
        let counters = presenter?.takeCounters() ?? VideoPresenter.Counters()
        let p = previous
        previous = s
        func delta(_ key: KeyPath<TransportStats, Double?>) -> Double? {
            guard let now = s[keyPath: key] else { return nil }
            return now - (p?[keyPath: key] ?? 0)
        }
        var next = stats
        let path = Self.pathType(local: s.localCandidateType, remote: s.remoteCandidateType)
        next.path = path.map { ["lan": "Same network", "direct": "Direct", "relay": "Relay"][$0] ?? $0 }
        if next.roundTripMs == nil, let rtt = s.roundTripTime { next.roundTripMs = rtt * 1000 }
        next.framesReceived = delta(\.framesReceived)
        next.framesDecoded = delta(\.framesDecoded)
        next.framesPresented = counters.presented
        next.replacedBeforeRefresh = counters.replaced
        next.skippedRefreshes = counters.skippedRefreshes
        next.bitrateMbps = delta(\.bytesReceived).map { $0 * 8 / 1_000_000 }
        if let w = s.frameWidth, let h = s.frameHeight { next.resolution = "\(Int(w))×\(Int(h))" }
        next.codec = s.codec?.replacingOccurrences(of: "video/", with: "")
        if let time = delta(\.totalDecodeTime), let frames = delta(\.framesDecoded), frames > 0 { next.decodeMs = time / frames * 1000 }
        if let jb = delta(\.jitterBufferDelay), let emitted = delta(\.jitterBufferEmittedCount), emitted > 0 { next.jitterBufferMs = jb / emitted * 1000 }
        next.packetsLost = s.packetsLost
        next.freezes = s.freezeCount
        next.framesDropped = s.framesDropped
        if let ages = frameAges.summary {
            next.frameAgeP50 = ages.p50
            next.frameAgeP95 = ages.p95
        }
        next.limitReasons = conditions.conditions.reasons
        stats = next
        record(path: path, bitrateMbps: next.bitrateMbps, rttMs: next.roundTripMs)
    }

    // MARK: Identity

    nonisolated static var deviceModel: String { deviceInfo().model }

    nonisolated static func deviceInfo() -> DeviceInfo {
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let app = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return DeviceInfo(name: "iPad", model: model,
                          osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
                          appVersion: app, capabilities: .with {
                              $0.codecs = [.hevc, .h264]
                              // The 13-inch iPad Pro panel. The request itself carries the real screen.
                              $0.maxWidth = 2752
                              $0.maxHeight = 2064
                              $0.maxFrameRate = 120
                          })
    }
}

/// Measures connect-to-first-frame once.
private final class FirstFrameClock: @unchecked Sendable {
    private let start: CFTimeInterval
    private let report: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var done = false

    init(start: CFTimeInterval, report: @escaping @Sendable (Double) -> Void) {
        self.start = start
        self.report = report
    }

    var pending: Bool { lock.withLock { !done } }

    func presented(_ times: RenderTimes) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        if first { report(times.presentedSeconds - start) }
    }
}

/// The session's delegate. Called on the session queue; hops to the main actor.
private final class ClientLink: ClientSessionDelegate, @unchecked Sendable {
    private weak var model: ConnectionModel?
    private let screenPixels: CGSize
    private let preferredDisplay: UInt32?
    private let options: StreamOptions
    private let frameAges: FrameAgeTracker

    @MainActor
    init(model: ConnectionModel, preferredDisplay: UInt32?, options: StreamOptions, frameAges: FrameAgeTracker) {
        self.model = model
        screenPixels = model.screenPixels
        self.preferredDisplay = preferredDisplay
        self.options = options
        self.frameAges = frameAges
    }

    func clientSessionChooseStream(displays: [Farside_V1_Display], host: DeviceInfo) -> Farside_V1_StreamConfig {
        Task { @MainActor [weak model] in model?.displaysChanged(displays) }
        return ConnectionModel.streamRequest(displays: displays, screenPixels: screenPixels, preferred: preferredDisplay, options: options)
    }

    func clientSessionReport(_ body: Envelope.OneOf_Body) {
        if case .clockMap(let map) = body {
            frameAges.setClockMap(RTPClockMap(rtpTimestamp: map.rtpTimestamp, hostMicroseconds: map.hostTimeUs))
            return
        }
        Task { @MainActor [weak model] in model?.hostReport(body) }
    }

    func clientSessionClockOffset(_ microseconds: Int64) {
        frameAges.setOffset(microseconds)
    }

    func clientSessionClipboard(_ body: Envelope.OneOf_Body) {
        Task { @MainActor [weak model] in model?.clipboardMessage(body) }
    }

    func clientSessionApplied(_ applied: Farside_V1_StreamConfigApplied) {
        Task { @MainActor [weak model] in model?.appliedChanged(applied) }
    }

    func clientSessionDisplaysChanged(_ displays: [Farside_V1_Display]) {
        Task { @MainActor [weak model] in model?.displaysChanged(displays) }
    }

    func clientSessionStateChanged(_ state: SessionState, host: DeviceInfo?) {
        Task { @MainActor [weak model] in model?.sessionChanged(state, host: host) }
    }

    func clientSessionRoundTrip(_ seconds: Double) {
        Task { @MainActor [weak model] in model?.roundTrip(seconds) }
    }

    /// Straight to the cursor model, off the main thread: shapes upload to the GPU here.
    let cursor = Mutex<CursorModel?>(nil)
    func clientSessionCursor(_ body: Envelope.OneOf_Body) {
        cursor.withLock { $0 }?.handle(body)
    }

    func clientSessionNotice(_ notice: Farside_V1_Notice) {
        Task { @MainActor [weak model] in model?.show(notice) }
    }
}

/// Asks the Mac for a key frame when a frame cannot be decoded, at most every 300 ms (plan
/// section 8, loss recovery). A backup for the transport's own request.
final class KeyFrameAsker: Sendable {
    private let last = Mutex<CFTimeInterval>(0)
    private let send: @Sendable () -> Void

    init(send: @escaping @Sendable () -> Void) { self.send = send }

    @Sendable func ask() {
        let now = CACurrentMediaTime()
        let due = last.withLock { last -> Bool in
            guard now - last >= 0.3 else { return false }
            last = now
            return true
        }
        if due { send() }
    }
}

/// The hardware decoder, reporting frames it could not take.
final class AskingDecoder: FrameDecoding, Sendable {
    private let inner: FrameDecoding
    private let onFailure: @Sendable () -> Void

    init(_ inner: FrameDecoding, onFailure: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onFailure = onFailure
    }

    func decodeFrame(_ frame: EncodedFrame, completion: @escaping @Sendable (PixelBufferBox) -> Void) -> Bool {
        let accepted = inner.decodeFrame(frame, completion: completion)
        if !accepted { onFailure() }
        return accepted
    }
}

/// A view whose layer is the Metal layer the presenter draws into.
final class VideoSurfaceView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var onDrawableSize: ((CGSize) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.nativeScale ?? traitCollection.displayScale
        metalLayer.contentsScale = scale
        onDrawableSize?(CGSize(width: bounds.width * scale, height: bounds.height * scale))
    }
}

/// Diagnostics: the frame timeline every 5 s, appended to Documents/timing.log. Copy it off with
/// `xcrun devicectl device copy from --domain-type appDataContainer`.
final class TimingLog: Sendable {
    private let url = URL.documentsDirectory.appending(path: "timing.log")
    private let queue = DispatchQueue(label: "farside.timing-log", qos: .utility)
    private let log = Logger(subsystem: "app.farside.client", category: "timing")

    func write(_ line: String) {
        log.info("\(line, privacy: .public)")
        let stamped = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(line)\n"
        queue.async { [url] in
            guard let data = stamped.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}

/// True the first time only, for a continuation that may be resumed from several callbacks.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool {
        lock.withLock {
            defer { taken = true }
            return !taken
        }
    }
}
