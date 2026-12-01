// Frame age (plan section 8, measuring frame age): the Mac pairs a media timestamp with its own
// clock, the iPad estimates the offset between the two clocks from pings, and every presented
// frame then has an age from capture to present.

/// The other device's clock relative to this one, from ping and pong (plan section 10, control
/// messages). The sample with the shortest round trip in the window is the most trustworthy,
/// since its one-way delays are the most nearly equal.
public struct ClockOffsetEstimator: Sendable {
    public static let window = 16
    private var samples: [(rttUs: Int64, offsetUs: Int64)] = []

    public init() {}

    /// One exchange: this side sent at `sentUs`, the peer stamped `peerUs` on arrival, and the
    /// pong came back at `receivedUs`. All in microseconds on each device's monotonic clock.
    public mutating func add(sentUs: UInt64, peerUs: UInt64, receivedUs: UInt64) {
        let rtt = Int64(bitPattern: receivedUs &- sentUs)
        guard rtt >= 0 else { return }
        let midpoint = Int64(bitPattern: sentUs) + rtt / 2
        samples.append((rtt, Int64(bitPattern: peerUs) - midpoint))
        if samples.count > Self.window { samples.removeFirst(samples.count - Self.window) }
    }

    /// Peer clock minus this clock, in microseconds. Nil before the first sample.
    public var offsetUs: Int64? { samples.min { $0.rttUs < $1.rttUs }?.offsetUs }
    /// The round trip of the sample the offset comes from: half of it bounds the offset's error.
    public var bestRoundTripUs: Int64? { samples.map(\.rttUs).min() }
}

/// Maps a video frame's 90 kHz RTP timestamp to the Mac's clock, from one pair the Mac sends.
public struct RTPClockMap: Sendable, Equatable {
    public var rtpTimestamp: UInt32
    public var hostMicroseconds: UInt64

    public init(rtpTimestamp: UInt32, hostMicroseconds: UInt64) {
        self.rtpTimestamp = rtpTimestamp
        self.hostMicroseconds = hostMicroseconds
    }

    /// When the frame with this timestamp was captured, on the Mac's clock. Wraps correctly as
    /// long as the frame is within about 6 hours of the pair.
    public func hostMicroseconds(forRTP rtp: UInt32) -> UInt64 {
        let ticks = Int64(Int32(bitPattern: rtp &- rtpTimestamp))
        return UInt64(bitPattern: Int64(bitPattern: hostMicroseconds) + ticks * 1_000 / 90)
    }
}

/// Frame ages in milliseconds, in buckets, for the stats overlay and the Phase 5 tuning. Keeps
/// the last `capacity` frames.
public struct FrameAgeHistogram: Sendable {
    /// Upper bounds of each bucket, in milliseconds. The last bucket is everything above.
    public static let bounds: [Double] = [16, 25, 33, 40, 50, 66, 100, 150, 250, 500]
    public let capacity: Int
    private var ages: [Double] = []
    private var next = 0

    public init(capacity: Int = 600) {
        self.capacity = capacity
        ages.reserveCapacity(capacity)
    }

    public mutating func add(_ ms: Double) {
        guard ms.isFinite, ms >= 0, ms < 60_000 else { return }
        if ages.count < capacity {
            ages.append(ms)
        } else {
            ages[next] = ms
            next = (next + 1) % capacity
        }
    }

    public var count: Int { ages.count }

    /// Nearest-rank percentile, 0 to 1.
    public func percentile(_ p: Double) -> Double? {
        guard !ages.isEmpty else { return nil }
        let sorted = ages.sorted()
        let index = Int((p * Double(sorted.count)).rounded(.up)) - 1
        return sorted[max(0, min(sorted.count - 1, index))]
    }

    /// Frames per bucket, one more than `bounds`.
    public var buckets: [Int] {
        var counts = [Int](repeating: 0, count: Self.bounds.count + 1)
        for age in ages {
            counts[Self.bounds.firstIndex { age <= $0 } ?? Self.bounds.count] += 1
        }
        return counts
    }
}
