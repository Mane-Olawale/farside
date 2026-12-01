// The adaptation ladder (plan section 8): which resolution and frame rate the stream runs at,
// moved by the transport's bandwidth estimate. Pure logic, driven once a second by the host.

/// The iPad's preference (plan section 7, floating toolbar: quality).
public enum QualityMode: String, Sendable, Codable, CaseIterable {
    /// Desktop work: frame rate goes before resolution.
    case balanced
    /// Text first: resolution is kept as long as possible.
    case sharper
    /// Motion first: resolution goes before frame rate.
    case smoother
}

/// Caps from the iPad's conditions or the person's data saver choice. Nil means no cap.
public struct StreamLimits: Sendable, Equatable {
    public var maxKbps: Int?
    public var maxFrameRate: Int?

    public init(maxKbps: Int? = nil, maxFrameRate: Int? = nil) {
        self.maxKbps = maxKbps
        self.maxFrameRate = maxFrameRate
    }

    public static let none = StreamLimits()

    /// The tighter of two sets of limits.
    public func combined(with other: StreamLimits) -> StreamLimits {
        func tighter(_ a: Int?, _ b: Int?) -> Int? {
            switch (a, b) {
            case let (a?, b?): min(a, b)
            case let (a?, nil): a
            case let (nil, b?): b
            case (nil, nil): nil
            }
        }
        return StreamLimits(maxKbps: tighter(maxKbps, other.maxKbps), maxFrameRate: tighter(maxFrameRate, other.maxFrameRate))
    }
}

/// One operating point: a rung of the ladder at one frame rate.
public struct LadderPoint: Sendable, Equatable, CustomStringConvertible {
    /// 0 to 5, as in the plan's table.
    public var rung: Int
    /// Pixels on the stream's long edge.
    public var longEdge: Int
    public var frameRate: Int
    /// Below this estimate for 2 s, the ladder steps down.
    public var floorKbps: Int
    /// The sender's maximum bitrate at this point.
    public var ceilingKbps: Int

    public var description: String { "rung \(rung) \(longEdge)px \(frameRate)fps \(floorKbps)-\(ceilingKbps)kbps" }
}

public struct AdaptationLadder: Sendable {
    /// Seconds below the floor, or under pressure, before stepping down.
    public static let stepDownAfter = 2.0
    /// Seconds 20 percent above the next point's floor before stepping up.
    public static let stepUpAfter = 10.0
    public static let stepUpMargin = 1.2

    /// Every point this ladder may use, best first, after limits.
    public private(set) var points: [LadderPoint]
    public private(set) var index: Int
    public private(set) var mode: QualityMode
    public private(set) var limits: StreamLimits
    private let top: Int
    private let codec: VideoCodec
    private var lowSince: Double?
    private var highSince: Double?

    public var current: LadderPoint { points[index] }

    /// - Parameters:
    ///   - topLongEdge: the smaller of the Mac display's and the iPad panel's long edge.
    ///   - startKbps: the estimate to start from; the ladder starts at the best point it covers.
    public init(topLongEdge: Int, codec: VideoCodec, mode: QualityMode = .balanced, limits: StreamLimits = .none,
                startKbps: Double = 20_000) {
        top = min(topLongEdge, 2752)
        self.codec = codec
        self.mode = mode
        self.limits = limits
        points = Self.points(top: top, codec: codec, mode: mode, limits: limits)
        index = points.firstIndex { Double($0.floorKbps) <= startKbps } ?? points.count - 1
    }

    /// The rungs of the plan's table, for this top size and codec. H.264 needs about 40 percent more.
    public static func rungs(top: Int, codec: VideoCodec) -> [(rung: Int, longEdge: Int, minKbps: Int, maxKbps: Int)] {
        let scale = codec == .h264 ? 1.4 : 1.0
        func k(_ v: Int) -> Int { Int((Double(v) * scale).rounded()) }
        var rungs: [(Int, Int, Int, Int)] = [(5, top, k(20_000), k(40_000))]
        if top > 2560 { rungs.append((4, 2560, k(10_000), k(20_000))) }
        for (rung, edge, low, high) in [(3, 1920, 5_000, 10_000), (2, 1600, 3_000, 5_000), (1, 1280, 1_500, 3_000), (0, 960, 0, 1_500)]
        where edge < top {
            rungs.append((rung, edge, k(low), k(high)))
        }
        return rungs
    }

    static func points(top: Int, codec: VideoCodec, mode: QualityMode, limits: StreamLimits) -> [LadderPoint] {
        let rungs = rungs(top: top, codec: codec)
        // Frame rates each rung may run at, best first. Rung 1 runs at 30, rung 0 at 30 then 15.
        func rates(_ rung: Int) -> [Int] {
            switch rung {
            case 0: [30, 15]
            case 1: [30]
            default: [60, 30]
            }
        }
        func floor(_ minKbps: Int, _ fps: Int) -> Int {
            Int((Double(minKbps) * (fps >= 60 ? 1 : fps >= 30 ? 0.75 : 0.5)).rounded())
        }
        func point(_ r: (rung: Int, longEdge: Int, minKbps: Int, maxKbps: Int), _ fps: Int) -> LadderPoint {
            let fpsScale = fps >= 60 ? 1 : fps >= 30 ? 0.75 : 0.5
            return LadderPoint(rung: r.rung, longEdge: r.longEdge, frameRate: fps,
                               floorKbps: floor(r.minKbps, fps), ceilingKbps: Int((Double(r.maxKbps) * fpsScale).rounded()))
        }
        var all: [LadderPoint] = []
        switch mode {
        case .balanced:
            // Frame rate, then resolution, at each step down (plan section 8, order of sacrifice).
            for r in rungs { for fps in rates(r.rung) { all.append(point(r, fps)) } }
        case .sharper:
            // Resolution is the last thing to go: 30 fps from the first step down.
            for (i, r) in rungs.enumerated() {
                let fpsList = rates(r.rung).filter { i == 0 || $0 < 60 }
                for fps in fpsList { all.append(point(r, fps)) }
            }
        case .smoother:
            // 60 fps for as long as a rung allows, resolution first.
            for r in rungs { for fps in rates(r.rung) { all.append(point(r, fps)) } }
            all = Self.smootherOrder(all)
        }
        var limited = all.filter { p in
            (limits.maxFrameRate.map { p.frameRate <= $0 } ?? true) && (limits.maxKbps.map { p.floorKbps <= $0 } ?? true)
        }
        if let cap = limits.maxKbps {
            limited = limited.map { var p = $0; p.ceilingKbps = min(p.ceilingKbps, max(cap, p.floorKbps)); return p }
        }
        // Never empty: the bottom point always stays.
        return limited.isEmpty ? [all[all.count - 1]] : limited
    }

    /// Smoother: every 60 fps point by size, then the lowest 60 fps rung's 30 fps point and below.
    private static func smootherOrder(_ points: [LadderPoint]) -> [LadderPoint] {
        let sixty = points.filter { $0.frameRate == 60 }.sorted { $0.longEdge > $1.longEdge }
        let lowestSixty = sixty.last?.longEdge ?? Int.max
        let slower = points.filter { $0.frameRate < 60 && $0.longEdge <= lowestSixty }
            .sorted { ($0.longEdge, $0.frameRate) > ($1.longEdge, $1.frameRate) }
        return sixty + slower
    }

    /// One update from the host's stats loop. `pressured` is true when the encoder is struggling at
    /// this point, for example dropping frames to hold its quantizer cap. Returns the new point
    /// when the ladder moved.
    public mutating func update(estimateKbps: Double, pressured: Bool = false, at time: Double) -> LadderPoint? {
        let floor = Double(current.floorKbps)
        if (estimateKbps < floor || pressured) && index < points.count - 1 {
            highSince = nil
            let since = lowSince ?? time
            lowSince = since
            if time - since >= Self.stepDownAfter {
                index += 1
                lowSince = nil
                return current
            }
            return nil
        }
        lowSince = nil
        guard index > 0, !pressured else {
            highSince = nil
            return nil
        }
        if estimateKbps >= Double(points[index - 1].floorKbps) * Self.stepUpMargin {
            let since = highSince ?? time
            highSince = since
            if time - since >= Self.stepUpAfter {
                index -= 1
                highSince = nil
                return current
            }
        } else {
            highSince = nil
        }
        return nil
    }

    /// A new preference or new limits. Keeps the nearest point that still exists. Returns the new
    /// point if it changed.
    public mutating func reconfigure(mode: QualityMode? = nil, limits: StreamLimits? = nil) -> LadderPoint? {
        let before = current
        self.mode = mode ?? self.mode
        self.limits = limits ?? self.limits
        points = Self.points(top: top, codec: codec, mode: self.mode, limits: self.limits)
        // The best point no better than before, in size and frame rate.
        index = points.firstIndex { $0.longEdge <= before.longEdge && $0.frameRate <= before.frameRate } ?? points.count - 1
        lowSince = nil
        highSince = nil
        return current == before ? nil : current
    }
}
