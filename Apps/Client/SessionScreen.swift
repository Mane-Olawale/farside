import InputModel
import MediaCore
import SessionTransport
import SwiftUI
import WireProtocol

/// The session screen (plan section 7): the Mac full screen behind the input-capturing view
/// controller, a small control pill, the stats overlay, and connection messages.
struct SessionScreen: View {
    let connection: ConnectionModel
    let close: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            SessionInputSurface(connection: connection)
                .ignoresSafeArea()

            if connection.showsStats && connection.state == .streaming {
                StatsOverlay(connection: connection)
                    .padding(12)
                    .allowsHitTesting(false)
            }

            if connection.state != .streaming {
                StatusPanel(connection: connection, close: close)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if connection.slowConnection, connection.notice == nil {
                Label("Slow connection: lowered the picture quality to keep up.", systemImage: "wifi.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 24)
                    .allowsHitTesting(false)
            }

            if let notice = connection.notice, connection.state == .streaming {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.75), in: Capsule())
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 32)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }

            if connection.showsToolbar || connection.state != .streaming {
                ControlPill(connection: connection, close: close)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(12)
            }
        }
        .background(.black)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
    }
}

/// The floating toolbar (plan section 7), Phase 2's subset: keyboard, sticky modifiers, common
/// keys, function keys, input mode, shortcuts, stats and disconnect. The display picker and
/// quality arrive later.
private struct ControlPill: View {
    let connection: ConnectionModel
    let close: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            if connection.state == .streaming {
                let keyboard = connection.keyboard
                Button {
                    keyboard.softwareKeyboardShown.toggle()
                } label: {
                    Image(systemName: keyboard.softwareKeyboardShown ? "keyboard.chevron.compact.down" : "keyboard")
                }
                .accessibilityLabel(keyboard.softwareKeyboardShown ? "Hide keyboard" : "Show keyboard")

                Divider().frame(height: 20)
                ForEach(Self.modifiers, id: \.label) { modifier in
                    ModifierButton(label: modifier.label, name: modifier.name,
                                   sticky: keyboard.sticky.contains(modifier.bit),
                                   locked: keyboard.locked.contains(modifier.bit)) {
                        keyboard.toggle(modifier.bit)
                    }
                }

                Divider().frame(height: 20)
                key("esc", "Escape", KeyMap.Usage.escape)
                key("⇥", "Tab", KeyMap.Usage.tab)
                key("←", "Left arrow", KeyMap.Usage.leftArrow)
                key("↑", "Up arrow", KeyMap.Usage.upArrow)
                key("↓", "Down arrow", KeyMap.Usage.downArrow)
                key("→", "Right arrow", KeyMap.Usage.rightArrow)

                Menu {
                    ForEach(0..<12, id: \.self) { n in
                        Button("F\(n + 1)") { keyboard.tap(KeyMap.Usage.f1 + UInt32(n)) }
                    }
                    Divider()
                    Button("Forward Delete") { keyboard.tap(KeyMap.Usage.deleteForward) }
                    Button("Home") { keyboard.tap(KeyMap.Usage.home) }
                    Button("End") { keyboard.tap(KeyMap.Usage.end) }
                    Button("Page Up") { keyboard.tap(KeyMap.Usage.pageUp) }
                    Button("Page Down") { keyboard.tap(KeyMap.Usage.pageDown) }
                } label: {
                    Text("fn…").font(.callout.monospaced())
                }
                .accessibilityLabel("Function and navigation keys")

                Button {
                    connection.inputMode = connection.inputMode == .direct ? .trackpad : .direct
                } label: {
                    Image(systemName: connection.inputMode == .direct ? "hand.point.up.left" : "cursorarrow.rays")
                }
                .accessibilityLabel("Input mode")
                .accessibilityValue(connection.inputMode == .direct ? "Direct touch" : "Trackpad")

                // The Magic Keyboard's three-finger swipes stay with iPadOS, so the Mac's own
                // gestures are a tap away here (field notes, plan Phase 6).
                Button {
                    keyboard.chord(.leftControl, KeyMap.Usage.upArrow)
                } label: {
                    Image(systemName: "rectangle.3.group")
                }
                .accessibilityLabel("Mission Control")

                Menu {
                    Section("Gestures") {
                        ForEach(Self.gestures, id: \.name) { shortcut in
                            Button(shortcut.name, systemImage: shortcut.symbol) { keyboard.chord(shortcut.modifiers, shortcut.key) }
                        }
                    }
                    Section("Shortcuts") {
                        ForEach(Self.shortcuts, id: \.name) { shortcut in
                            Button(shortcut.name) { keyboard.chord(shortcut.modifiers, shortcut.key) }
                        }
                    }
                } label: {
                    Image(systemName: "command.square")
                }
                .accessibilityLabel("Mac shortcuts")

                // Plan section 7, floating toolbar: the display picker, when the Mac has more than one.
                if connection.displays.count > 1 {
                    DisplayMenu(connection: connection)
                }
                ViewMenu(connection: connection)
                PasteButton(payloadType: String.self) { strings in
                    guard let text = strings.first else { return }
                    Task { @MainActor in connection.pasteToMac(text) }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("Paste to Mac")
                QualityMenu(connection: connection)
                if connection.preferences.audio {
                    Button {
                        connection.preferences.muted.toggle()
                        connection.preferencesChanged()
                    } label: {
                        Image(systemName: connection.preferences.muted ? "speaker.slash" : "speaker.wave.2")
                    }
                    .accessibilityLabel(connection.preferences.muted ? "Unmute Mac audio" : "Mute Mac audio")
                }
                Divider().frame(height: 20)
            }

            Button {
                connection.showsStats.toggle()
            } label: {
                Image(systemName: connection.showsStats ? "chart.bar.fill" : "chart.bar")
            }
            .accessibilityLabel(connection.showsStats ? "Hide stats" : "Show stats")
            Button(role: .destructive, action: close) {
                Image(systemName: "xmark")
            }
            .accessibilityLabel("Disconnect")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .opacity(0.9)
    }

    private func key(_ label: String, _ name: String, _ usage: UInt32) -> some View {
        Button {
            connection.keyboard.tap(usage)
        } label: {
            Text(label).font(.callout.monospaced()).frame(minWidth: 28, minHeight: 28)
        }
        .accessibilityLabel(name)
    }

    struct Modifier {
        let label: String
        let name: String
        let bit: ModifierSet
    }

    static let modifiers = [
        Modifier(label: "⌘", name: "Command", bit: .leftCommand),
        Modifier(label: "⌥", name: "Option", bit: .leftOption),
        Modifier(label: "⌃", name: "Control", bit: .leftControl),
        Modifier(label: "⇧", name: "Shift", bit: .leftShift),
        Modifier(label: "fn", name: "Function", bit: .function),
    ]

    struct Shortcut {
        let name: String
        let modifiers: ModifierSet
        let key: UInt32
    }

    struct Gesture {
        let name: String
        let symbol: String
        let modifiers: ModifierSet
        let key: UInt32
    }

    /// The Mac's trackpad gestures, as the shortcuts macOS gives them (plan section 9).
    static let gestures = [
        Gesture(name: "Mission Control", symbol: "rectangle.3.group", modifiers: .leftControl, key: KeyMap.Usage.upArrow),
        Gesture(name: "App Exposé", symbol: "rectangle.stack", modifiers: .leftControl, key: KeyMap.Usage.downArrow),
        Gesture(name: "Previous Space", symbol: "arrow.left.square", modifiers: .leftControl, key: KeyMap.Usage.leftArrow),
        Gesture(name: "Next Space", symbol: "arrow.right.square", modifiers: .leftControl, key: KeyMap.Usage.rightArrow),
    ]

    /// Plan section 7 and 9: what iPadOS keeps for itself, sent from the menu instead.
    static let shortcuts = [
        Shortcut(name: "Mission Control", modifiers: .leftControl, key: KeyMap.Usage.upArrow),
        Shortcut(name: "Spotlight", modifiers: .leftCommand, key: KeyMap.Usage.space),
        Shortcut(name: "App Switcher", modifiers: .leftCommand, key: KeyMap.Usage.tab),
        Shortcut(name: "Show or Hide the Dock", modifiers: [.leftCommand, .leftOption], key: 0x07),  // D
        Shortcut(name: "Lock Screen", modifiers: [.leftControl, .leftCommand], key: 0x14),           // Q
        Shortcut(name: "Screenshot", modifiers: [.leftCommand, .leftShift], key: 0x20),              // 3
        Shortcut(name: "Screenshot of a Selection", modifiers: [.leftCommand, .leftShift], key: 0x21), // 4
        Shortcut(name: "Force Quit", modifiers: [.leftCommand, .leftOption], key: KeyMap.Usage.escape),
    ]
}

/// A toolbar modifier: outlined when it applies to the next key, filled when locked.
private struct ModifierButton: View {
    let label: String
    let name: String
    let sticky: Bool
    let locked: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.callout.monospaced().weight(locked ? .bold : .regular))
                .frame(minWidth: 28, minHeight: 28)
                .foregroundStyle(locked ? Color.black : Color.primary)
                .background(locked ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: sticky ? 1.5 : 0))
        }
        .accessibilityLabel(name)
        .accessibilityValue(locked ? "Locked" : sticky ? "On for the next key" : "Off")
    }
}

/// The Mac's displays by name, with where each sits and its size, and the next-display shortcut
/// (plan section 10; Phase 6).
private struct DisplayMenu: View {
    let connection: ConnectionModel

    var body: some View {
        Menu {
            ForEach(Self.arranged(connection.displays), id: \.id) { display in
                Button {
                    connection.switchDisplay(display.id)
                } label: {
                    Label {
                        Text(display.name)
                        Text(Self.detail(display, among: connection.displays))
                    } icon: {
                        Image(systemName: display.id == connection.applied?.displayID ? "checkmark" : (display.builtIn ? "laptopcomputer" : "display"))
                    }
                }
            }
            Divider()
            Button("Next Display  ⌃⌥⌘N", systemImage: "arrow.right.circle") { connection.nextDisplay() }
        } label: {
            Image(systemName: "display.2")
        }
        .accessibilityLabel("Display")
    }

    /// Left to right, then top to bottom, as in the Mac's Displays settings.
    static func arranged(_ displays: [Farside_V1_Display]) -> [Farside_V1_Display] {
        displays.sorted { ($0.originX, $0.originY) < ($1.originX, $1.originY) }
    }

    static func detail(_ display: Farside_V1_Display, among all: [Farside_V1_Display]) -> String {
        var parts: [String] = []
        if display.main { parts.append("main") }
        if let main = all.first(where: \.main), !display.main {
            if display.originX + display.pointWidth <= main.originX { parts.append("left") }
            else if display.originX >= main.originX + main.pointWidth { parts.append("right") }
            else if display.originY + display.pointHeight <= main.originY { parts.append("above") }
            else if display.originY >= main.originY + main.pointHeight { parts.append("below") }
        }
        parts.append("\(display.pixelWidth)×\(display.pixelHeight)")
        return parts.joined(separator: ", ")
    }
}

/// How the picture sits on the iPad and pointer lock (plan section 7, viewport; section 9).
private struct ViewMenu: View {
    let connection: ConnectionModel
    @State private var showingSettings = false

    var body: some View {
        let settings = connection.settings
        Menu {
            Picker("View", selection: Binding(get: { settings.viewportMode }, set: {
                settings.viewportMode = $0
                connection.settingsChanged()
            })) {
                Label("Fit", systemImage: "arrow.down.right.and.arrow.up.left").tag(Viewport.Mode.fit)
                Label("Fill", systemImage: "arrow.up.left.and.arrow.down.right").tag(Viewport.Mode.fill)
                Label("Actual Size", systemImage: "1.magnifyingglass").tag(Viewport.Mode.actualSize)
            }
            Toggle("Sharper Scaling", isOn: Binding(get: { settings.sharperScaling }, set: {
                settings.sharperScaling = $0
                connection.settingsChanged()
            }))
            Toggle("Lock Pointer", isOn: Binding(get: { connection.pointerLocked }, set: { connection.pointerLocked = $0 }))
            Divider()
            Button("Settings…", systemImage: "gear") { showingSettings = true }
        } label: {
            Image(systemName: "rectangle.dashed")
        }
        .accessibilityLabel("View")
        .sheet(isPresented: $showingSettings) {
            SettingsView(settings: .shared, stream: .shared) {
                connection.settingsChanged()
                connection.preferencesChanged()
            }
        }
    }
}

/// Quality preference, data saver and Mac audio (plan section 7, floating toolbar: quality).
private struct QualityMenu: View {
    let connection: ConnectionModel

    var body: some View {
        let preferences = connection.preferences
        Menu {
            Picker("Quality", selection: Binding(get: { preferences.quality }, set: {
                preferences.quality = $0
                connection.preferencesChanged()
            })) {
                Text("Sharper").tag(QualityMode.sharper)
                Text("Balanced").tag(QualityMode.balanced)
                Text("Smoother").tag(QualityMode.smoother)
            }
            Toggle("Data Saver", isOn: Binding(get: { preferences.dataSaver }, set: {
                preferences.dataSaver = $0
                connection.preferencesChanged()
            }))
            Toggle("Mac Audio", isOn: Binding(get: { preferences.audio }, set: {
                preferences.audio = $0
                connection.preferencesChanged()
            }))
        } label: {
            Image(systemName: "dial.medium")
        }
        .accessibilityLabel("Quality")
    }
}

/// Connecting steps and ended messages (plan section 15, end reasons).
private struct StatusPanel: View {
    let connection: ConnectionModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            switch connection.state {
            case .idle, .ringing:
                ProgressView()
                Text(connection.reconnecting ? "Reconnecting to \(connection.name)…" : "Connecting to \(connection.name)…").font(.headline)
            case .negotiating:
                ProgressView()
                Text("Finding a path to \(connection.name)…").font(.headline)
            case .securing:
                ProgressView()
                Text("Starting the stream…").font(.headline)
            case .recovering:
                ProgressView()
                Text("Reconnecting…").font(.headline)
            case .paused:
                Text("Paused").font(.headline)
            case .ended where connection.reconnecting:
                ProgressView()
                Text("Connection lost. Reconnecting…").font(.headline)
                Button("Cancel", action: close)
            case .ended(let reason):
                if let message = connection.setupError ?? Self.message(reason, host: connection.name).map({
                    reason == .internalError ? "\($0) Code \(connection.diagnosticsID)." : $0
                }) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.yellow)
                    Text(message).font(.headline).multilineTextAlignment(.center)
                }
                if !connection.recentLog.isEmpty {
                    DisclosureGroup("Details") {
                        ScrollView {
                            Text(connection.recentLog.joined(separator: "\n"))
                                .font(.caption2.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 220)
                    }
                    .font(.caption)
                }
                if reason == .busy {
                    Button("Take Over") { connection.takeOver() }
                        .buttonStyle(.borderedProminent)
                }
                if connection.canRetry(after: reason) {
                    Button("Reconnect") { connection.retry() }
                        .buttonStyle(.borderedProminent)
                }
                if reason == .busy || connection.canRetry(after: reason) {
                    Button("Back to Macs", action: close).buttonStyle(.bordered)
                } else {
                    Button("Back to Macs", action: close).buttonStyle(.borderedProminent)
                }
            case .streaming:
                EmptyView()
            }
        }
        .foregroundStyle(.white)
        .padding(24)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: 480)
    }

    static func message(_ reason: SessionEndReason, host: String) -> String? {
        switch reason {
        case .userEnded: nil
        case .hostEnded: "The session was ended from \(host)."
        case .takenOver: "Another device took control of \(host)."
        case .busy: "Another device is controlling \(host)."
        case .ringTimeout: "\(host) did not answer. It may be asleep or offline."
        case .pathTimeout: "Could not reach \(host) from this network."
        case .authFailed: "\(host) could not prove its identity, or no longer trusts this iPad. Pair them again."
        case .declined: "Someone at \(host) declined the session."
        case .notPaired: "\(host) has not paired with this iPad. Choose Pair New Device in Farside Host's menu on the Mac, then scan the code."
        case .versionMismatch: "Farside on this iPad and Farside Host on \(host) need the same version. Update the older one."
        case .permissionMissing: "\(host) needs Screen Recording access. Open Farside Host on the Mac to allow it."
        case .hostSleeping: "\(host) went to sleep."
        case .networkLost: "The connection to \(host) was lost."
        case .internalError: "Something went wrong."  // The diagnostics id is added by the caller.
        }
    }
}

/// The first stats overlay (plan section 16). Frame age arrives with the clock map in Phase 5.
private struct StatsOverlay: View {
    let connection: ConnectionModel

    var body: some View {
        let s = connection.stats
        VStack(alignment: .leading, spacing: 2) {
            line("Path", s.path ?? "–", s.roundTripMs.map { String(format: "%.1f ms rtt", $0) })
            line("Video", [s.codec, s.resolution].compactMap { $0 }.joined(separator: " ").nilIfEmpty ?? "–",
                 s.bitrateMbps.map { String(format: "%.1f Mbps", $0) })
            line("Frames", String(format: "%.0f in, %.0f decoded, %d shown", s.framesReceived ?? 0, s.framesDecoded ?? 0, s.framesPresented), nil)
            line("Decode", s.decodeMs.map { String(format: "%.1f ms", $0) } ?? "–",
                 s.jitterBufferMs.map { String(format: "jitter buffer %.1f ms", $0) })
            line("Loss", String(format: "%.0f packets, %.0f freezes, %.0f dropped", s.packetsLost ?? 0, s.freezes ?? 0, s.framesDropped ?? 0), nil)
            line("Display", "\(s.replacedBeforeRefresh) replaced, \(s.skippedRefreshes) refreshes skipped", nil)
            line("Ladder", s.rung.map { "rung \($0)" + (s.frameRate.map { ", \($0) fps" } ?? "") } ?? "–",
                 s.estimateMbps.map { String(format: "estimate %.1f Mbps", $0) })
            line("Mac", s.hostEncodeMs.map { String(format: "encode %.1f ms", $0) } ?? "–",
                 s.refinements > 0 ? "\(s.refinements) refinements" : nil)
            line("Frame age", s.frameAgeP50.map { String(format: "%.0f ms median", $0) } ?? "–",
                 s.frameAgeP95.map { String(format: "%.0f ms p95", $0) })
            if !s.limitReasons.isEmpty {
                line("Capped", s.limitReasons.joined(separator: ", "), nil)
            }
            if let first = connection.timeToFirstFrame {
                line("First frame", String(format: "%.2f s after Connect", first), nil)
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .foregroundStyle(.green)
        .padding(10)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func line(_ label: String, _ value: String, _ extra: String?) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(.green.opacity(0.7)).frame(width: 84, alignment: .leading)
            Text(value)
            if let extra { Text(extra).foregroundStyle(.green.opacity(0.8)) }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
