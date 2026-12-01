// Static screen refinement (plan section 8): when motion stops, the last frame sent may be soft,
// because it was encoded under pressure. The host feeds the same pixels to the encoder a few more
// times, about 100 ms apart, so text turns crisp within 500 ms, and then the stream goes silent.
//
// VideoToolbox does not report a frame's quantizer through the API the host uses, so the number
// of passes is fixed instead of stopping at a quantizer threshold. Each pass of unchanged pixels
// costs a small delta frame.

public struct StaticRefinement: Sendable {
    /// Seconds between passes, and from the last real frame to the first pass.
    public var interval: Double
    /// Passes after motion stops.
    public var passes: Int
    private var lastFrame: Double?
    private var done = 0

    public init(interval: Double = 0.1, passes: Int = 3) {
        self.interval = interval
        self.passes = passes
    }

    /// A captured frame with new content went to the encoder at `time`: start over.
    public mutating func frameSent(at time: Double) {
        lastFrame = time
        done = 0
    }

    /// Nothing is being refined, for example while paused or after a display switch.
    public mutating func reset() {
        lastFrame = nil
        done = 0
    }

    /// Called on a timer. True when the last frame should go to the encoder again now.
    public mutating func tick(at time: Double) -> Bool {
        guard let last = lastFrame, done < passes else { return false }
        guard time - last >= interval * Double(done + 1) else { return false }
        done += 1
        return true
    }

    /// True while passes are still due.
    public var isRefining: Bool { lastFrame != nil && done < passes }
}

/// What the iPad is going through, as far as the stream cares (plan section 7, device conditions).
public struct ClientConditions: Sendable, Equatable {
    /// `ProcessInfo.ThermalState` raw value: 0 nominal, 1 fair, 2 serious, 3 critical.
    public var thermalState: Int
    public var lowPowerMode: Bool
    /// The path is cellular or a personal hotspot.
    public var expensivePath: Bool
    /// Low Data Mode is on for the path.
    public var constrainedPath: Bool
    /// The person's own data saver switch.
    public var dataSaver: Bool

    public init(thermalState: Int = 0, lowPowerMode: Bool = false, expensivePath: Bool = false,
                constrainedPath: Bool = false, dataSaver: Bool = false) {
        self.thermalState = thermalState
        self.lowPowerMode = lowPowerMode
        self.expensivePath = expensivePath
        self.constrainedPath = constrainedPath
        self.dataSaver = dataSaver
    }

    /// The caps these conditions put on the stream. Each condition adds its own, and the tightest
    /// one wins.
    public var limits: StreamLimits {
        var limits = StreamLimits.none
        if thermalState >= 3 {
            limits = limits.combined(with: StreamLimits(maxKbps: 5_000, maxFrameRate: 30))
        } else if thermalState == 2 {
            limits = limits.combined(with: StreamLimits(maxKbps: 10_000, maxFrameRate: 30))
        }
        if lowPowerMode { limits = limits.combined(with: StreamLimits(maxFrameRate: 30)) }
        if expensivePath { limits = limits.combined(with: StreamLimits(maxKbps: 8_000)) }
        if constrainedPath || dataSaver { limits = limits.combined(with: StreamLimits(maxKbps: 3_000, maxFrameRate: 30)) }
        return limits
    }

    /// Why the stream is capped, for the stats overlay. Empty when nothing is capping it.
    public var reasons: [String] {
        var reasons: [String] = []
        if thermalState >= 2 { reasons.append(thermalState >= 3 ? "iPad very hot" : "iPad hot") }
        if lowPowerMode { reasons.append("Low Power Mode") }
        if expensivePath { reasons.append("cellular") }
        if constrainedPath { reasons.append("Low Data Mode") }
        if dataSaver { reasons.append("data saver") }
        return reasons
    }
}
