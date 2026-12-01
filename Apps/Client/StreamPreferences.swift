import Foundation
import MediaCore
import Network
import Observation
import Synchronization
import UIKit
import WireProtocol

/// The person's stream choices (plan section 7, floating toolbar: quality, data saver; section
/// 10: audio and mute). Kept across launches.
@MainActor
@Observable
final class StreamPreferences {
    static let shared = StreamPreferences()

    var quality: QualityMode {
        didSet { defaults.set(quality.rawValue, forKey: "quality") }
    }
    /// Caps the stream at 3 Mbit/s and 30 fps, for metered networks.
    var dataSaver: Bool {
        didSet { defaults.set(dataSaver, forKey: "dataSaver") }
    }
    /// Ask the Mac for its sound.
    var audio: Bool {
        didSet { defaults.set(audio, forKey: "audio") }
    }
    /// Sound arrives but is silent here.
    var muted: Bool {
        didSet { defaults.set(muted, forKey: "muted") }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        quality = defaults.string(forKey: "quality").flatMap(QualityMode.init(rawValue:)) ?? .balanced
        dataSaver = defaults.bool(forKey: "dataSaver")
        audio = defaults.object(forKey: "audio") as? Bool ?? true
        muted = defaults.bool(forKey: "muted")
    }

    var wireQuality: Farside_V1_QualityPreference {
        switch quality {
        case .balanced: .balanced
        case .sharper: .sharper
        case .smoother: .smoother
        }
    }
}

/// Watches what the iPad is going through: heat, Low Power Mode, and a metered or Low Data Mode
/// path (plan section 7, device conditions). Calls back on the main actor when anything changes.
@MainActor
final class DeviceConditionsMonitor {
    private(set) var conditions = ClientConditions()
    private var observers: [NSObjectProtocol] = []
    private let path = NWPathMonitor()
    private var expensive = false
    private var constrained = false
    var onChange: (() -> Void)?

    func start(dataSaver: Bool) {
        conditions.dataSaver = dataSaver
        refresh()
        let center = NotificationCenter.default
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        path.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive, constrained = path.isConstrained
            Task { @MainActor in
                self?.expensive = expensive
                self?.constrained = constrained
                self?.refresh()
            }
        }
        path.start(queue: DispatchQueue(label: "farside.client.conditions"))
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        path.cancel()
    }

    func setDataSaver(_ on: Bool) {
        conditions.dataSaver = on
        onChange?()
    }

    private func refresh() {
        let info = ProcessInfo.processInfo
        let next = ClientConditions(thermalState: info.thermalState.rawValue, lowPowerMode: info.isLowPowerModeEnabled,
                                    expensivePath: expensive, constrainedPath: constrained, dataSaver: conditions.dataSaver)
        guard next != conditions else { return }
        conditions = next
        onChange?()
    }
}

/// Frame age from capture on the Mac to present on the iPad (plan section 8, measuring frame
/// age). Fed from the render thread and the session queue, read by the stats loop.
final class FrameAgeTracker: Sendable {
    private struct State {
        var map: RTPClockMap?
        var offsetUs: Int64?
        var histogram = FrameAgeHistogram()
    }
    private let state = Mutex(State())

    func setClockMap(_ map: RTPClockMap) { state.withLock { $0.map = map } }
    func setOffset(_ microseconds: Int64) { state.withLock { $0.offsetUs = microseconds } }

    /// A frame was presented at `presentedSeconds` on this iPad's media clock.
    func presented(rtp: UInt32, presentedSeconds: Double) {
        state.withLock { s in
            guard let map = s.map, let offset = s.offsetUs else { return }
            let captured = Int64(bitPattern: map.hostMicroseconds(forRTP: rtp))
            // This clock, moved onto the Mac's: the offset is the Mac's clock minus this one.
            let presentedOnMac = Int64(presentedSeconds * 1_000_000) + offset
            s.histogram.add(Double(presentedOnMac - captured) / 1000)
        }
    }

    /// Median and 95th percentile in milliseconds, over the last frames.
    var summary: (p50: Double, p95: Double)? {
        state.withLock { s in
            guard let p50 = s.histogram.percentile(0.5), let p95 = s.histogram.percentile(0.95) else { return nil }
            return (p50, p95)
        }
    }
}
