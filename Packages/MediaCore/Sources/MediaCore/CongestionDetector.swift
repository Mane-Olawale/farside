// Signs of congestion for the adaptation ladder (plan section 8), from the sender's statistics
// once a second: what was sent, what the iPad reported lost, and the round trip. Pure logic.

/// The sender's cumulative counters at one moment. Nil when the transport has not reported one.
public struct SenderCounters: Sendable, Equatable {
    public var bytesSent: Double?
    public var packetsSent: Double?
    /// Packets the receiver reported lost (RTCP), cumulative.
    public var packetsLost: Double?
    /// Round trip in seconds, preferably from RTCP.
    public var roundTrip: Double?

    public init(bytesSent: Double? = nil, packetsSent: Double? = nil, packetsLost: Double? = nil, roundTrip: Double? = nil) {
        self.bytesSent = bytesSent
        self.packetsSent = packetsSent
        self.packetsLost = packetsLost
        self.roundTrip = roundTrip
    }
}

/// Turns counters into a send rate and a congestion flag. Congestion is loss of 2 percent or
/// more over the last sample, or a round trip 30 ms or more above the lowest of the last 30 s:
/// a queue building somewhere on the path.
public struct CongestionDetector: Sendable {
    public static let lossThreshold = 0.02
    public static let queueingThreshold = 0.030
    /// Fewer packets than this in a sample say nothing about loss.
    public static let minimumPackets = 50.0
    public static let baseWindow = 30.0

    private var last: (counters: SenderCounters, time: Double)?
    private var roundTrips: [(time: Double, value: Double)] = []

    public private(set) var sendingKbps: Double?
    public private(set) var lossFraction: Double = 0
    public private(set) var queueingDelay: Double = 0

    public init() {}

    public var congested: Bool {
        lossFraction >= Self.lossThreshold || queueingDelay >= Self.queueingThreshold
    }

    public mutating func add(_ counters: SenderCounters, at time: Double) {
        defer { last = (counters, time) }
        if let rtt = counters.roundTrip, rtt > 0 {
            roundTrips.append((time, rtt))
            roundTrips.removeAll { time - $0.time > Self.baseWindow }
            let base = roundTrips.map(\.value).min() ?? rtt
            queueingDelay = max(0, rtt - base)
        }
        guard let last, time > last.time else { return }
        let seconds = time - last.time
        if let bytes = counters.bytesSent, let before = last.counters.bytesSent, bytes >= before {
            sendingKbps = (bytes - before) * 8 / 1000 / seconds
        }
        if let sent = counters.packetsSent, let sentBefore = last.counters.packetsSent,
           let lost = counters.packetsLost, let lostBefore = last.counters.packetsLost {
            let packets = sent - sentBefore
            lossFraction = packets >= Self.minimumPackets ? max(0, lost - lostBefore) / packets : 0
        }
    }

    /// The sample for the ladder.
    public func sample(estimateKbps: Double, pressured: Bool) -> LinkSample {
        LinkSample(estimateKbps: estimateKbps, sendingKbps: sendingKbps, congested: congested, pressured: pressured)
    }
}
