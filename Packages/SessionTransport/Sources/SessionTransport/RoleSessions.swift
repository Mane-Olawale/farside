import Foundation
import Pairing
import Synchronization
import WireProtocol

/// What one side says about itself in Hello and HelloAck.
public struct DeviceInfo: Sendable, Equatable {
    public var name: String
    public var model: String
    public var osVersion: String
    public var appVersion: String
    public var capabilities: Farside_V1_Capabilities

    public init(name: String, model: String, osVersion: String, appVersion: String, capabilities: Farside_V1_Capabilities) {
        self.name = name
        self.model = model
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.capabilities = capabilities
    }

    init(hello: Farside_V1_Hello) {
        self.init(name: hello.deviceName, model: hello.deviceModel, osVersion: hello.osVersion,
                  appVersion: hello.appVersion, capabilities: hello.capabilities)
    }

    init(ack: Farside_V1_HelloAck) {
        self.init(name: ack.deviceName, model: ack.deviceModel, osVersion: ack.osVersion,
                  appVersion: ack.appVersion, capabilities: ack.capabilities)
    }
}

// MARK: Host

/// Called on the session's queue. Implementations hop to their own queues for slow work.
public protocol HostSessionDelegate: AnyObject, Sendable {
    /// The displays to offer, in wire form.
    func hostSessionDisplays() -> [Farside_V1_Display]
    /// Decides the stream for a request. Nil ends the session with `internal_error`.
    func hostSessionApply(_ request: Farside_V1_StreamConfig, client: DeviceInfo) -> Farside_V1_StreamConfigApplied?
    /// Start capture with this configuration. Capture never starts before the handshake.
    func hostSessionStartMedia(_ applied: Farside_V1_StreamConfigApplied)
    func hostSessionStopMedia()
    func hostSessionStateChanged(_ state: SessionState, client: DeviceInfo?)
    /// Input from the iPad (plan section 9), only while streaming. `seq` is the envelope's, which
    /// orders pointer moves on the unreliable channel.
    func hostSessionInput(_ body: Envelope.OneOf_Body, seq: UInt32)
    /// The iPad could not decode a frame and asks for a key frame (plan section 10).
    func hostSessionKeyFrameRequested()
    /// Clipboard text or an acknowledgement from the iPad (plan section 10), while streaming.
    func hostSessionClipboard(_ body: Envelope.OneOf_Body)
}

extension HostSessionDelegate {
    public func hostSessionInput(_ body: Envelope.OneOf_Body, seq: UInt32) {}
    public func hostSessionKeyFrameRequested() {}
    public func hostSessionClipboard(_ body: Envelope.OneOf_Body) {}
}

/// The Mac's side of one session (plan section 11, handshake): waits for Hello, answers with
/// HelloAck and DisplayList, applies StreamConfig, and starts capture once both agree.
public final class HostSession: SessionBase, @unchecked Sendable {
    private let local: DeviceInfo
    private weak var delegate: HostSessionDelegate?
    private var client: DeviceInfo?
    private var applied: Farside_V1_StreamConfigApplied?
    /// The iPad's last request, applied again when the displays change.
    private var lastRequest: Farside_V1_StreamConfig?
    /// Hello nonces seen by any session on this Mac, so none is accepted twice.
    static let nonces = Mutex(NonceGuard())
    private let resumeToken = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    /// A Hello that arrived before this side saw the path come up: the iPad's data channel can
    /// open first. Handled once this side is securing.
    private var earlyHello: Farside_V1_Hello?

    public init(signaling: SignalingChannel, local: DeviceInfo, delegate: HostSessionDelegate,
                timeouts: SessionTimeouts = .standard, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.local = local
        self.delegate = delegate
        super.init(role: .host, signaling: signaling, timeouts: timeouts, log: log)
    }

    /// Takes the incoming connection. The offer goes out once signaling is ready.
    public func start(transport: SessionTransport) {
        queue.async { [self] in
            attach(transport)
            apply(.connect)
            startSignaling()
        }
    }

    /// Resends the display list, for example after a display was added.
    /// The displays changed (plan section 10, displays): the iPad gets the new list, and if the
    /// streamed display is gone the stream moves to another one, which the iPad is told.
    public func sendDisplays() {
        queue.async { [self] in
            guard machine.state == .streaming || machine.state == .securing, client != nil, let delegate else { return }
            let displays = delegate.hostSessionDisplays()
            send(.displayList(.with { $0.displays = displays }))
            if machine.state == .streaming, let request = lastRequest, let applied,
               !displays.contains(where: { $0.id == applied.displayID }) {
                configure(request)
            }
        }
    }

    override func signalingReadied() {
        // Unattended mode, the only one in Phase 1: accept at once (plan section 6).
        apply(.accepted)
        if machine.state == .negotiating { transport?.start() }
    }

    /// Sends a cursor message to the iPad (plan section 10). Dropped unless streaming.
    public func sendCursor(_ body: Envelope.OneOf_Body) {
        queue.async { [self] in sendWhileStreaming(body) }
    }

    /// Sends a clock map or stats report to the iPad (plan section 10). Dropped unless streaming.
    public func sendReport(_ body: Envelope.OneOf_Body) {
        queue.async { [self] in sendWhileStreaming(body) }
    }

    /// Applies the iPad's last request again, for example after the adaptation ladder moved: the
    /// delegate decides afresh, the iPad hears the result, and capture restarts if it changed.
    public func reapply() {
        queue.async { [self] in
            guard machine.state == .streaming, let request = lastRequest else { return }
            configure(request)
        }
    }

    override func received(_ body: Envelope.OneOf_Body, seq: UInt32) {
        switch body {
        case .pointerMove, .pointerDelta, .button, .scroll, .key, .text, .releaseAll, .inputHeartbeat:
            guard machine.state == .streaming else { return }
            delegate?.hostSessionInput(body, seq: seq)

        case .hello(let hello):
            if machine.state == .negotiating, client == nil {
                earlyHello = hello
                return
            }
            handle(hello)

        case .pause:
            // The iPad left the foreground: capture stops and held input is released (plan
            // section 15, paused). The session waits for Resume until the paused timeout.
            apply(.pause)

        case .resume(let resume):
            guard machine.state == .paused else { return }
            guard resume.resumeToken == resumeToken else {
                log("resume refused: wrong token")
                return apply(.end(.authFailed))
            }
            apply(.resume)

        case .streamConfig(let request):
            guard client != nil, machine.state == .securing || machine.state == .streaming else { return }
            configure(request)

        case .keyFrameRequest:
            guard machine.state == .streaming else { return }
            delegate?.hostSessionKeyFrameRequested()

        case .clipboardText, .clipboardAck:
            guard machine.state == .streaming else { return }
            delegate?.hostSessionClipboard(body)

        default:
            break
        }
    }

    /// The identity handshake and HelloAck (plan sections 11 and 14).
    private func handle(_ hello: Farside_V1_Hello) {
        guard machine.state == .securing, client == nil else { return }
        guard Wire.isCompatible(major: hello.protocolMajor) else {
            log("client speaks protocol \(hello.protocolMajor).\(hello.protocolMinor)")
            return apply(.end(.versionMismatch))
        }
        // The identity handshake (plan section 14): the iPad's pinned key must have signed
        // this session and both certificates. Nothing is captured before this passes.
        guard let transcript = helloTranscript(clientNonce: hello.sessionNonce, isHost: true),
              let key = signaling.pinnedPeerKey,
              key.verify(hello.identitySignature, for: transcript.helloBody, as: .hello),
              Self.nonces.withLock({ $0.use(hello.sessionNonce, now: Int64(Date().timeIntervalSince1970)) }) else {
            log("identity check failed")
            return apply(.end(.authFailed))
        }
        let hostNonce = NonceGuard.make()
        guard let signature = try? signaling.identity.sign(transcript.helloAckBody(hostNonce: hostNonce), as: .helloAck) else {
            return apply(.end(.internalError))
        }
        let client = DeviceInfo(hello: hello)
        self.client = client
        send(.helloAck(.with {
            $0.protocolMajor = Wire.major
            $0.protocolMinor = Wire.minor
            $0.appVersion = local.appVersion
            $0.deviceModel = local.model
            $0.osVersion = local.osVersion
            $0.deviceName = local.name
            $0.capabilities = local.capabilities
            $0.sessionNonce = hostNonce
            $0.identitySignature = signature
            $0.resumeToken = resumeToken
        }))
        send(.displayList(.with { $0.displays = delegate?.hostSessionDisplays() ?? [] }))
        delegate?.hostSessionStateChanged(machine.state, client: client)
    }

    override func controlChannelOpened() {
        if let hello = earlyHello {
            earlyHello = nil
            handle(hello)
        }
    }

    /// Applies a stream request: the delegate decides, the iPad hears the result, and capture
    /// restarts if a stream is running and anything changed.
    private func configure(_ request: Farside_V1_StreamConfig) {
        guard let client else { return }
        guard let applied = delegate?.hostSessionApply(request, client: client) else {
            return apply(.end(.internalError))
        }
        lastRequest = request
        let restart = machine.state == .streaming && self.applied != applied
        self.applied = applied
        send(.streamConfigApplied(applied))
        if machine.state == .securing {
            apply(.handshakeDone)
        } else if restart {
            // A new display or size while streaming.
            delegate?.hostSessionStopMedia()
            delegate?.hostSessionStartMedia(applied)
        }
    }

    /// Tells the iPad something that does not end the session, such as a lost permission.
    public func notice(_ code: Farside_V1_NoticeCode, detail: String = "") {
        queue.async { [self] in
            guard machine.state.isActive else { return }
            send(.notice(.with {
                $0.code = code
                $0.detail = detail
            }))
        }
    }

    override func effect(_ effect: SessionEffect) {
        switch effect {
        case .startMedia:
            if let applied { delegate?.hostSessionStartMedia(applied) }
        case .stopMedia:
            delegate?.hostSessionStopMedia()
        default:
            break
        }
    }

    override func stateChanged(_ state: SessionState) {
        delegate?.hostSessionStateChanged(state, client: client)
    }
}

// MARK: Client

/// Called on the session's queue.
public protocol ClientSessionDelegate: AnyObject, Sendable {
    /// Picks the stream to ask for, once the host's displays are known.
    func clientSessionChooseStream(displays: [Farside_V1_Display], host: DeviceInfo) -> Farside_V1_StreamConfig
    /// The host's decision. Authoritative.
    func clientSessionApplied(_ applied: Farside_V1_StreamConfigApplied)
    func clientSessionDisplaysChanged(_ displays: [Farside_V1_Display])
    func clientSessionStateChanged(_ state: SessionState, host: DeviceInfo?)
    func clientSessionRoundTrip(_ seconds: Double)
    /// Cursor shape, state and position from the Mac (plan section 10), only while streaming.
    func clientSessionCursor(_ body: Envelope.OneOf_Body)
    /// Something the Mac reports that does not end the session (plan section 15).
    func clientSessionNotice(_ notice: Farside_V1_Notice)
    /// A clock map or stats report from the Mac (plan section 10), only while streaming.
    func clientSessionReport(_ body: Envelope.OneOf_Body)
    /// The Mac's clock minus this one, in microseconds, after each pong.
    func clientSessionClockOffset(_ microseconds: Int64)
    /// Clipboard text or an acknowledgement from the Mac (plan section 10), while streaming.
    func clientSessionClipboard(_ body: Envelope.OneOf_Body)
}

extension ClientSessionDelegate {
    public func clientSessionCursor(_ body: Envelope.OneOf_Body) {}
    public func clientSessionNotice(_ notice: Farside_V1_Notice) {}
    public func clientSessionReport(_ body: Envelope.OneOf_Body) {}
    public func clientSessionClockOffset(_ microseconds: Int64) {}
    public func clientSessionClipboard(_ body: Envelope.OneOf_Body) {}
}

/// The iPad's side of one session: sends Hello when the control channel opens, then asks for a
/// stream once the host's displays arrive.
public final class ClientSession: SessionBase, @unchecked Sendable {
    private let local: DeviceInfo
    private weak var delegate: ClientSessionDelegate?
    private var host: DeviceInfo?
    private var requested = false
    private var helloNonce: Data?
    /// This session's resume token from HelloAck, which Resume must carry.
    private var hostResumeToken = Data()

    public init(signaling: SignalingChannel, local: DeviceInfo, delegate: ClientSessionDelegate,
                timeouts: SessionTimeouts = .standard, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.local = local
        self.delegate = delegate
        super.init(role: .client, signaling: signaling, timeouts: timeouts, log: log)
        onRoundTrip = { [weak delegate] rtt in delegate?.clientSessionRoundTrip(rtt) }
        onClockOffset = { [weak delegate] offset in delegate?.clientSessionClockOffset(offset) }
    }

    /// Connects. The transport waits for the host's offer.
    public func start(transport: SessionTransport) {
        queue.async { [self] in
            attach(transport)
            apply(.connect)
            startSignaling()
        }
    }

    override func signalingReadied() {
        apply(.accepted)
    }

    override func controlChannelOpened() {
        let nonce = NonceGuard.make()
        guard let transcript = helloTranscript(clientNonce: nonce, isHost: false),
              let signature = try? signaling.identity.sign(transcript.helloBody, as: .hello) else {
            log("identity handshake: session details missing")
            return apply(.end(.authFailed))
        }
        helloNonce = nonce
        send(.hello(.with {
            $0.protocolMajor = Wire.major
            $0.protocolMinor = Wire.minor
            $0.appVersion = local.appVersion
            $0.deviceModel = local.model
            $0.osVersion = local.osVersion
            $0.deviceName = local.name
            $0.capabilities = local.capabilities
            $0.sessionNonce = nonce
            $0.identitySignature = signature
        }))
    }

    /// Sends input to the Mac (plan section 9). Dropped unless streaming. Call from one thread to
    /// keep messages in order. Returns the envelope sequence number the message carries, which the
    /// Mac echoes in cursor reports (plan section 9, local cursor prediction).
    @discardableResult
    public func sendInput(_ body: Envelope.OneOf_Body) -> UInt32 {
        let seq = nextSeq()
        queue.async { [self] in sendWhileStreaming(body, seq: seq) }
        return seq
    }

    /// Asks for another display or size while streaming (plan section 10, displays). The
    /// Mac's StreamConfigApplied answers, as at the start.
    public func requestStream(_ config: Farside_V1_StreamConfig) {
        queue.async { [self] in
            guard machine.state == .streaming else { return }
            send(.streamConfig(config))
        }
    }

    /// Asks the Mac for a key frame, as a backup to the transport's own request (plan section 10).
    public func requestKeyFrame() {
        queue.async { [self] in sendWhileStreaming(.keyFrameRequest(.init())) }
    }

    /// The app left the foreground (plan section 7, app lifecycle): the Mac stops capture and
    /// releases held input, and the session waits.
    public func pause() {
        queue.async { [self] in
            guard machine.state == .streaming || machine.state == .recovering else { return }
            send(.pause(.init()))
            apply(.pause)
        }
    }

    /// Back in the foreground: picks up where it paused, if the session is still there.
    public func resume() {
        queue.async { [self] in
            guard machine.state == .paused else { return }
            send(.resume(.with { $0.resumeToken = hostResumeToken }))
            apply(.resume)
        }
    }

    override func received(_ body: Envelope.OneOf_Body, seq: UInt32) {
        switch body {
        case .cursorShape, .cursorState, .cursorPosition:
            guard machine.state == .streaming else { return }
            delegate?.clientSessionCursor(body)

        case .clockMap, .statsReport:
            guard machine.state == .streaming else { return }
            delegate?.clientSessionReport(body)

        case .clipboardText, .clipboardAck:
            guard machine.state == .streaming else { return }
            delegate?.clientSessionClipboard(body)

        case .notice(let notice):
            delegate?.clientSessionNotice(notice)

        case .helloAck(let ack):
            guard machine.state == .securing, host == nil else { return }
            guard Wire.isCompatible(major: ack.protocolMajor) else {
                log("host speaks protocol \(ack.protocolMajor).\(ack.protocolMinor)")
                return apply(.end(.versionMismatch))
            }
            guard let nonce = helloNonce, let transcript = helloTranscript(clientNonce: nonce, isHost: false),
                  let key = signaling.pinnedPeerKey,
                  key.verify(ack.identitySignature, for: transcript.helloAckBody(hostNonce: ack.sessionNonce), as: .helloAck) else {
                log("identity check failed")
                return apply(.end(.authFailed))
            }
            host = DeviceInfo(ack: ack)
            hostResumeToken = ack.resumeToken
            delegate?.clientSessionStateChanged(machine.state, host: host)

        case .displayList(let list):
            guard let host else { return }
            if !requested, machine.state == .securing, let delegate {
                requested = true
                send(.streamConfig(delegate.clientSessionChooseStream(displays: list.displays, host: host)))
            } else {
                delegate?.clientSessionDisplaysChanged(list.displays)
            }

        case .streamConfigApplied(let applied):
            guard requested else { return }
            delegate?.clientSessionApplied(applied)
            if machine.state == .securing { apply(.handshakeDone) }

        default:
            break
        }
    }

    override func stateChanged(_ state: SessionState) {
        delegate?.clientSessionStateChanged(state, host: host)
    }

    /// Leaves the ended state for idle, so the owner can drop the session.
    public func dismiss() {
        queue.async { [self] in apply(.dismiss) }
    }
}
