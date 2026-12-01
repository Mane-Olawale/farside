import ClientInput
import Foundation
import InputModel
import Observation
import SessionTransport
import UIKit
import WireProtocol

/// The iPad's settings (plan section 7, settings; Phase 6). Kept across launches.
@MainActor
@Observable
final class ClientSettings {
    static let shared = ClientSettings()

    var input: InputPreferences { didSet { save(input, "inputPreferences") } }
    var viewportMode: Viewport.Mode { didSet { defaults.set(viewportMode.rawValue, forKey: "viewportMode") } }
    var sharperScaling: Bool { didSet { defaults.set(sharperScaling, forKey: "sharperScaling") } }
    var typeWhatISee: Bool { didSet { defaults.set(typeWhatISee, forKey: "typeWhatISee") } }
    var remaps: [ShortcutRemap.Rule] { didSet { save(remaps, "shortcutRemaps") } }
    /// Ask for Face ID, Touch ID or the passcode when Farside opens or comes back after a minute.
    var appLock: Bool { didSet { defaults.set(appLock, forKey: "appLock") } }
    /// Experiment: keep the session running in Picture in Picture while another app is in front.
    var pictureInPicture: Bool { didSet { defaults.set(pictureInPicture, forKey: "pictureInPicture") } }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func load<T: Decodable>(_ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        input = load("inputPreferences") ?? InputPreferences()
        viewportMode = defaults.string(forKey: "viewportMode").flatMap(Viewport.Mode.init(rawValue:)) ?? .fit
        sharperScaling = defaults.bool(forKey: "sharperScaling")
        typeWhatISee = defaults.bool(forKey: "typeWhatISee")
        remaps = load("shortcutRemaps") ?? ShortcutRemap.defaults
        appLock = defaults.bool(forKey: "appLock")
        pictureInPicture = defaults.bool(forKey: "pictureInPicture")
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}

/// The iPad's side of the clipboard (plan section 10). Mac copies arrive by themselves and are
/// written to the iPad's pasteboard, which needs no permission. iPad copies go only when the
/// person pastes on the Mac: Command V, or the Paste to Mac button. Main actor only.
@MainActor
final class ClientClipboard {
    private let send: (Envelope.OneOf_Body) -> Void
    private var echo = ClipboardEcho()
    private var assembler = ClipboardAssembler()
    /// The pasteboard's change count after the last sync either way, so an unchanged pasteboard
    /// is never read (reading can show the paste prompt).
    private var syncedChangeCount = UIPasteboard.general.changeCount
    private var nextID = UInt64.random(in: 1...UInt64(UInt32.max))
    private var waiting: (id: UInt64, then: () -> Void)?

    /// How long Command V waits for the Mac's acknowledgement before it goes anyway.
    static let ackTimeout = Duration.milliseconds(150)

    init(send: @escaping (Envelope.OneOf_Body) -> Void) {
        self.send = send
    }

    func received(_ body: Envelope.OneOf_Body) {
        switch body {
        case .clipboardText(let part):
            guard let text = assembler.add(part) else { return }
            echo.received(text)
            UIPasteboard.general.string = text
            syncedChangeCount = UIPasteboard.general.changeCount
        case .clipboardAck(let ack):
            if let waiting, waiting.id == ack.id {
                self.waiting = nil
                waiting.then()
            }
        default:
            break
        }
    }

    /// Command V is about to go to the Mac: send the iPad's text first if it changed since the
    /// last sync, then call `then`, after the Mac's acknowledgement or 150 ms.
    func beforePaste(then: @escaping () -> Void) {
        let pasteboard = UIPasteboard.general
        guard pasteboard.changeCount != syncedChangeCount, pasteboard.hasStrings else { return then() }
        syncedChangeCount = pasteboard.changeCount
        guard let text = pasteboard.string else { return then() }
        sendText(text, then: then)
    }

    /// The Paste to Mac button's text, from the system paste control, which never prompts.
    func paste(_ text: String, then: @escaping () -> Void) {
        sendText(text, then: then)
    }

    private func sendText(_ text: String, then: @escaping () -> Void) {
        guard echo.shouldSend(text) else { return then() }
        nextID &+= 1
        guard let parts = ClipboardParts.split(text, id: nextID) else { return then() }
        let id = nextID
        waiting?.then()
        waiting = (id, then)
        parts.forEach { send(.clipboardText($0)) }
        Task { [weak self] in
            try? await Task.sleep(for: Self.ackTimeout)
            guard let self, let waiting = self.waiting, waiting.id == id else { return }
            self.waiting = nil
            waiting.then()
        }
    }
}
