import ClientInput
import InputModel
import LocalAuthentication
import MediaCore
import SwiftUI

/// Settings (plan section 7; Phase 6): input, the picture, the stream, the keyboard remap table,
/// and privacy.
struct SettingsView: View {
    @Bindable var settings: ClientSettings
    @Bindable var stream: StreamPreferences
    /// Called after any change, so a running session picks it up.
    var changed: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Input") {
                    Toggle("Natural Scrolling", isOn: $settings.input.naturalScrolling)
                    VStack(alignment: .leading) {
                        Text("Trackpad Mode Pointer Speed")
                        Slider(value: $settings.input.pointerSpeed, in: InputPreferences.speedRange) {
                            Text("Pointer speed")
                        } minimumValueLabel: {
                            Image(systemName: "tortoise")
                        } maximumValueLabel: {
                            Image(systemName: "hare")
                        }
                    }
                    Toggle(isOn: $settings.typeWhatISee) {
                        Text("Type What I See")
                        Text("Sends the characters this iPad's keyboard layout types, for when it differs from the Mac's. Shortcuts still go as keys.")
                    }
                    Toggle(isOn: $settings.input.pencilPressure) {
                        Text("Apple Pencil Pressure")
                        Text("Experiment: sends pressure with Pencil drags, for drawing apps that read it.")
                    }
                }

                Section("Picture") {
                    Picker("View", selection: $settings.viewportMode) {
                        Text("Fit").tag(Viewport.Mode.fit)
                        Text("Fill").tag(Viewport.Mode.fill)
                        Text("Actual Size").tag(Viewport.Mode.actualSize)
                    }
                    Toggle(isOn: $settings.sharperScaling) {
                        Text("Sharper Scaling")
                        Text("Crisper text when the Mac's picture is scaled. Uses a little more power.")
                    }
                }

                Section("Stream") {
                    Picker("Quality", selection: $stream.quality) {
                        Text("Sharper").tag(QualityMode.sharper)
                        Text("Balanced").tag(QualityMode.balanced)
                        Text("Smoother").tag(QualityMode.smoother)
                    }
                    Toggle(isOn: $stream.dataSaver) {
                        Text("Data Saver")
                        Text("At most 3 Mbit/s and 30 frames a second.")
                    }
                    Toggle("Mac Audio", isOn: $stream.audio)
                }

                Section {
                    ForEach(Array(settings.remaps.enumerated()), id: \.offset) { index, rule in
                        RemapRow(rule: Binding(get: { settings.remaps[index] }, set: { settings.remaps[index] = $0 }))
                    }
                    .onDelete { settings.remaps.remove(atOffsets: $0) }
                    Button("Add Remap") {
                        settings.remaps.append(.init(from: .option, key: RemapRow.keys[0].usage, to: .command))
                    }
                    Button("Restore Defaults") { settings.remaps = ShortcutRemap.defaults }
                } header: {
                    Text("Keyboard Remaps")
                } footer: {
                    Text("iPadOS keeps some shortcuts for itself. Hold the first modifier and press the key, and the Mac gets the second modifier with it: Option-Tab works as Command-Tab.")
                }

                Section("Privacy") {
                    Toggle(isOn: $settings.appLock) {
                        Text("Require Face ID")
                        Text("When Farside opens, and when it returns after a minute away.")
                    }
                    Toggle(isOn: $settings.pictureInPicture) {
                        Text("Keep Session in Picture in Picture")
                        Text("Experiment: when you switch apps, the Mac stays in a small window instead of pausing.")
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onChange(of: settings.input) { changed() }
            .onChange(of: settings.viewportMode) { changed() }
            .onChange(of: settings.sharperScaling) { changed() }
            .onChange(of: settings.typeWhatISee) { changed() }
            .onChange(of: settings.remaps) { changed() }
            .onChange(of: stream.quality) { changed() }
            .onChange(of: stream.dataSaver) { changed() }
            .onChange(of: stream.audio) { changed() }
        }
    }
}

/// One remap: hold this modifier and press this key, and the Mac gets that modifier instead.
private struct RemapRow: View {
    @Binding var rule: ShortcutRemap.Rule

    struct Key: Identifiable {
        let name: String
        let usage: UInt32
        var id: UInt32 { usage }
    }

    static let keys: [Key] = [
        Key(name: "Tab", usage: KeyMap.Usage.tab),
        Key(name: "Space", usage: KeyMap.Usage.space),
        Key(name: "`", usage: KeyMap.Usage.graveAccent),
        Key(name: "H", usage: 0x0B),
        Key(name: "Q", usage: 0x14),
        Key(name: "3", usage: 0x20),
        Key(name: "4", usage: 0x21),
        Key(name: "5", usage: 0x22),
        Key(name: "D", usage: 0x07),
    ]

    var body: some View {
        HStack {
            modifierPicker("Hold", selection: $rule.from)
            Picker("Key", selection: $rule.key) {
                ForEach(Self.keys) { Text($0.name).tag($0.usage) }
            }
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            modifierPicker("Sends", selection: $rule.to)
        }
        .pickerStyle(.menu)
    }

    private func modifierPicker(_ title: String, selection: Binding<ShortcutRemap.ModifierKind>) -> some View {
        Picker(title, selection: selection) {
            Text("⌘ Command").tag(ShortcutRemap.ModifierKind.command)
            Text("⌥ Option").tag(ShortcutRemap.ModifierKind.option)
            Text("⌃ Control").tag(ShortcutRemap.ModifierKind.control)
            Text("⇧ Shift").tag(ShortcutRemap.ModifierKind.shift)
        }
    }
}

/// App lock and the privacy cover (plan section 7, privacy on the device). The cover replaces
/// everything whenever the app is not active, so the app switcher's snapshot never shows the Mac.
/// The lock asks for Face ID, Touch ID or the passcode when the app opens, and when it returns
/// after more than a minute away.
@MainActor
@Observable
final class AppLock {
    private(set) var locked: Bool
    private(set) var covered = false
    @ObservationIgnored private var leftAt: Date?
    @ObservationIgnored private var asking = false
    static let grace: TimeInterval = 60

    init(settings: ClientSettings = .shared) {
        locked = settings.appLock
    }

    func phaseChanged(_ phase: ScenePhase, settings: ClientSettings = .shared) {
        switch phase {
        case .active:
            covered = false
            if let leftAt, Date().timeIntervalSince(leftAt) > Self.grace, settings.appLock { locked = true }
            leftAt = nil
            if locked { unlock() }
        case .inactive:
            covered = true
        case .background:
            covered = true
            if leftAt == nil { leftAt = Date() }
        @unknown default:
            break
        }
    }

    func unlock() {
        guard locked, !asking else { return }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // No passcode on this iPad: nothing to check against.
            locked = false
            return
        }
        asking = true
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Farside to reach your Macs.") { ok, _ in
            Task { @MainActor in
                self.asking = false
                if ok { self.locked = false }
            }
        }
    }
}

struct PrivacyCover: View {
    let locked: Bool
    let unlock: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.background)
            VStack(spacing: 16) {
                Image(systemName: "lock.display").font(.system(size: 56)).foregroundStyle(.secondary)
                Text("Farside").font(.title2.bold())
                if locked {
                    Button("Unlock", systemImage: "faceid", action: unlock)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .ignoresSafeArea()
    }
}
