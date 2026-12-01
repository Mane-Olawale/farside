import AppKit
import CoreGraphics
import HostCapture
import os
import SwiftUI

/// Match iPad shape (plan section 10, displays): for the session, the streamed display switches
/// to its mode closest to the iPad's shape, and switches back when the session ends. The change is
/// made for this process's session only, so macOS restores the original mode by itself if the
/// host quits or crashes; the original is also saved, and restored at the next launch if needed.
@MainActor
final class DisplayShape {
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "matchIPadShape") }
        set { UserDefaults.standard.set(newValue, forKey: "matchIPadShape") }
    }

    private let log = Logger(subsystem: "app.farside.host", category: "displays")
    private var changed: (display: CGDirectDisplayID, original: CGDisplayMode)?
    private static let savedKey = "matchIPadShapeOriginal"

    /// Switches `display` to the mode nearest `aspect`. Does nothing if already closest.
    func apply(display: CGDirectDisplayID, aspect: Double) {
        guard Self.enabled, changed == nil, let current = CGDisplayCopyDisplayMode(display) else { return }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? []).filter { $0.isUsableForDesktopGUI() }
        func option(_ m: CGDisplayMode) -> DisplayModeOption {
            DisplayModeOption(id: m.ioDisplayModeID, width: m.width, height: m.height,
                              pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight, refreshRate: m.refreshRate)
        }
        guard let choice = ShapeMatch.choose(from: modes.map(option), current: option(current), targetAspect: aspect),
              let mode = modes.first(where: { $0.ioDisplayModeID == choice.id }) else { return }
        UserDefaults.standard.set(["display": Int(display), "mode": Int(current.ioDisplayModeID)], forKey: Self.savedKey)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayWithDisplayMode(config, display, mode, nil)
        if CGCompleteDisplayConfiguration(config, .forSession) == .success {
            changed = (display, current)
            log.info("matched the iPad's shape: \(choice.width)×\(choice.height)")
        } else {
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
        }
    }

    func restore() {
        guard let changed else { return }
        self.changed = nil
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayWithDisplayMode(config, changed.display, changed.original, nil)
        CGCompleteDisplayConfiguration(config, .forSession)
        UserDefaults.standard.removeObject(forKey: Self.savedKey)
        log.info("restored the display's mode")
    }

    /// At launch: a saved original means the last run ended mid-session without restoring.
    static func restoreAfterCrash() {
        guard let saved = UserDefaults.standard.dictionary(forKey: savedKey),
              let display = saved["display"] as? Int, let modeID = saved["mode"] as? Int else { return }
        UserDefaults.standard.removeObject(forKey: savedKey)
        let id = CGDirectDisplayID(display)
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let current = CGDisplayCopyDisplayMode(id), current.ioDisplayModeID != Int32(modeID),
              let mode = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode])?.first(where: { $0.ioDisplayModeID == Int32(modeID) })
        else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
        CGCompleteDisplayConfiguration(config, .permanently)
    }
}

/// Farside Host's settings (plan section 6, menu bar; Phase 6), in one window as well as the menu.
struct HostSettingsView: View {
    let controller: HostController
    @State private var attended: Bool
    @State private var lockOnEnd: Bool
    @State private var keepReachable: Bool
    @State private var matchShape = DisplayShape.enabled
    @State private var shareClipboard = HostClipboard.enabled

    init(controller: HostController) {
        self.controller = controller
        _attended = State(initialValue: controller.control.attended)
        _lockOnEnd = State(initialValue: controller.control.lockOnEnd)
        _keepReachable = State(initialValue: controller.power.keepReachable)
    }

    var body: some View {
        Form {
            Section("Sessions") {
                Toggle("Ask before each session", isOn: $attended)
                    .onChange(of: attended) { controller.control.attended = attended }
                Toggle("Lock this Mac when a session ends", isOn: $lockOnEnd)
                    .onChange(of: lockOnEnd) { controller.control.lockOnEnd = lockOnEnd }
                Toggle("Share the clipboard with the iPad", isOn: $shareClipboard)
                    .onChange(of: shareClipboard) { HostClipboard.enabled = shareClipboard }
            }
            Section("Displays") {
                Toggle(isOn: $matchShape) {
                    Text("Match the iPad's shape")
                    Text("During a session, the shown display switches to its resolution closest to the iPad's shape, and back afterwards.")
                }
                .onChange(of: matchShape) { DisplayShape.enabled = matchShape }
            }
            Section("Power") {
                Toggle(isOn: $keepReachable) {
                    Text("Keep this Mac reachable")
                    Text("Stops idle sleep so your iPad can always connect. The display may still sleep.")
                }
                .onChange(of: keepReachable) { controller.power.keepReachable = keepReachable }
                if let warning = controller.power.lidWarning {
                    Text(warning).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Disconnect") {
                Text("Press \(HostControl.shortcutDescription) on this Mac's keyboard to end a session at any time.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize()
    }
}
