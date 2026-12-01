import Testing
@testable import MediaCore

@Suite struct AdaptationLadderTests {
    @Test func rungsFollowThePlanTable() {
        let rungs = AdaptationLadder.rungs(top: 2752, codec: .hevc)
        #expect(rungs.map(\.rung) == [5, 4, 3, 2, 1, 0])
        #expect(rungs.map(\.longEdge) == [2752, 2560, 1920, 1600, 1280, 960])
        #expect(rungs[0].minKbps == 20_000 && rungs[0].maxKbps == 40_000)
    }

    @Test func rungFourIsSkippedBelow2560() {
        #expect(!AdaptationLadder.rungs(top: 2388, codec: .hevc).contains { $0.rung == 4 })
        #expect(AdaptationLadder.rungs(top: 6000, codec: .hevc)[0].longEdge == 6000)
        #expect(AdaptationLadder(topLongEdge: 6000, codec: .hevc).current.longEdge == 2752)
    }

    @Test func h264NeedsAbout40PercentMore() {
        let hevc = AdaptationLadder.rungs(top: 2752, codec: .hevc)
        let h264 = AdaptationLadder.rungs(top: 2752, codec: .h264)
        #expect(h264[2].minKbps == 7_000 && hevc[2].minKbps == 5_000)
    }

    @Test func balancedDropsFrameRateBeforeResolution() {
        let points = AdaptationLadder(topLongEdge: 2752, codec: .hevc, mode: .balanced).points
        #expect(points[0].frameRate == 60 && points[1].frameRate == 30 && points[1].longEdge == 2752)
        #expect(points[2].longEdge == 2560 && points[2].frameRate == 60)
    }

    @Test func smootherDropsResolutionBeforeFrameRate() {
        let points = AdaptationLadder(topLongEdge: 2752, codec: .hevc, mode: .smoother).points
        #expect(points.prefix(4).allSatisfy { $0.frameRate == 60 })
        #expect(points.map(\.longEdge).prefix(4) == [2752, 2560, 1920, 1600])
        #expect(points.last?.frameRate == 15)
    }

    @Test func sharperKeepsResolutionLongest() {
        let points = AdaptationLadder(topLongEdge: 2752, codec: .hevc, mode: .sharper).points
        #expect(points[1].longEdge == 2752 && points[1].frameRate == 30)
        #expect(points.dropFirst().allSatisfy { $0.frameRate <= 30 })
    }

    static func congested(_ estimate: Double = 8_000) -> LinkSample { LinkSample(estimateKbps: estimate, congested: true) }
    static func clean(_ estimate: Double, sending: Double? = nil) -> LinkSample { LinkSample(estimateKbps: estimate, sendingKbps: sending) }

    @Test func stepsDownAfterTwoSecondsOfCongestion() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        let first = ladder.update(Self.congested(), at: 0)
        #expect(first == nil)
        let second = ladder.update(Self.congested(), at: 1)
        #expect(second == nil)
        let moved = ladder.update(Self.congested(), at: 2)
        #expect(moved != nil && ladder.index == 1)
    }

    @Test func aShortBurstDoesNotStepDown() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        _ = ladder.update(Self.congested(), at: 0)
        _ = ladder.update(Self.clean(30_000), at: 1)
        _ = ladder.update(Self.congested(), at: 2)
        let moved = ladder.update(Self.congested(), at: 3.5)
        #expect(moved == nil)
        #expect(ladder.index == 0)
    }

    /// The field report of 1 December 2026: same network, 7 ms, a still desktop. The sender had
    /// little to send, so the estimate sat at 4 to 6 Mbit/s, and the old ladder fell to 1920 px.
    @Test func aLowEstimateAloneNeverStepsDown() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        for t in 0..<300 {
            let moved = ladder.update(Self.clean(4_000 + Double(t % 3) * 1_000, sending: 1_500), at: Double(t))
            #expect(moved == nil)
        }
        #expect(ladder.current.rung == 5 && ladder.current.frameRate == 60)
    }

    @Test func stepsUpOnlyAfterTenSecondsWithMargin() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc, startKbps: 6_000)
        let start = ladder.index
        let target = Double(ladder.points[start - 1].floorKbps)
        // Just above the next floor, with the sender using all of it, is not enough.
        for t in 0...12 { _ = ladder.update(Self.clean(target * 1.1, sending: target * 1.1), at: Double(t)) }
        #expect(ladder.index == start)
        for t in 13...22 { _ = ladder.update(Self.clean(target * 1.3, sending: target * 1.3), at: Double(t)) }
        #expect(ladder.index == start)
        _ = ladder.update(Self.clean(target * 1.3, sending: target * 1.3), at: 23)
        #expect(ladder.index == start - 1)
    }

    @Test func aQuietSenderStepsUpOnACleanLink() {
        // A still screen sends little, so the estimate stays low; a clean link is enough to climb.
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc, startKbps: 6_000)
        let start = ladder.index
        for t in 0...10 { _ = ladder.update(Self.clean(5_000, sending: 1_500), at: Double(t)) }
        #expect(ladder.index == start - 1)
    }

    @Test func failedStepUpsBackOff() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc, startKbps: 6_000)
        let start = ladder.index
        var t = 0.0
        // Climb after 10 s, then congestion undoes it.
        while ladder.index == start { _ = ladder.update(Self.clean(5_000, sending: 1_500), at: t); t += 1 }
        let firstClimb = t
        while ladder.index != start { _ = ladder.update(Self.congested(), at: t); t += 1 }
        // The next climb waits 20 s, not 10.
        let since = t
        while ladder.index == start { _ = ladder.update(Self.clean(5_000, sending: 1_500), at: t); t += 1 }
        #expect(firstClimb <= 11)
        #expect(t - since >= 20)
    }

    @Test func pressureStepsDownEvenWithBandwidth() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        _ = ladder.update(LinkSample(estimateKbps: 40_000, pressured: true), at: 0)
        let moved = ladder.update(LinkSample(estimateKbps: 40_000, pressured: true), at: 2)
        #expect(moved != nil)
    }

    @Test func limitsRemovePointsAndCapTheCeiling() {
        let limits = StreamLimits(maxKbps: 8_000, maxFrameRate: 30)
        let ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc, limits: limits)
        #expect(ladder.points.allSatisfy { $0.frameRate <= 30 && $0.floorKbps <= 8_000 && $0.ceilingKbps <= 8_000 })
        #expect(ladder.current.frameRate == 30)
    }

    @Test func reconfigureKeepsTheNearestPoint() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        let moved = ladder.reconfigure(limits: StreamLimits(maxFrameRate: 30))
        #expect(moved?.frameRate == 30 && moved?.longEdge == 2752)
        let result93 = ladder.reconfigure(limits: StreamLimits(maxFrameRate: 30))
        #expect(result93 == nil)
    }

    @Test func conditionsCombineToTheTightestCap() {
        #expect(ClientConditions().limits == .none)
        #expect(ClientConditions(thermalState: 2, expensivePath: true).limits == StreamLimits(maxKbps: 8_000, maxFrameRate: 30))
        #expect(ClientConditions(thermalState: 3, dataSaver: true).limits == StreamLimits(maxKbps: 3_000, maxFrameRate: 30))
        #expect(ClientConditions(lowPowerMode: true).limits == StreamLimits(maxFrameRate: 30))
        #expect(ClientConditions(lowPowerMode: true, expensivePath: true).reasons == ["Low Power Mode", "cellular"])
    }
}

/// The network profiles of plan section 17, run against the ladder with a modelled link. The
/// sender sends what the content needs, up to the point's ceiling and the estimate. The estimate
/// climbs about 8 percent a second toward 85 percent of the link but, as in WebRTC, only a little
/// above what is sent. A point whose floor the link cannot carry builds a queue, which the
/// congestion detector sees. Moving content needs the point's full ceiling; a still screen about
/// 1.5 Mbit/s. The nightly workflow runs these, and so does every pull request. Real
/// shaped-network runs use Tools/NetProfiles/netprofile.sh.
@Suite struct NetworkProfileTests {
    struct Profile {
        let name: String
        let bandwidthKbps: Double
        let noise: Double
        let expectedRungs: ClosedRange<Int>
    }

    static let profiles = [
        Profile(name: "LAN", bandwidthKbps: 1_000_000, noise: 0.02, expectedRungs: 5...5),
        Profile(name: "Good home", bandwidthKbps: 50_000, noise: 0.05, expectedRungs: 4...5),
        Profile(name: "Average", bandwidthKbps: 15_000, noise: 0.08, expectedRungs: 3...4),
        Profile(name: "Mobile", bandwidthKbps: 6_000, noise: 0.15, expectedRungs: 2...3),
        Profile(name: "Poor", bandwidthKbps: 2_000, noise: 0.2, expectedRungs: 1...1),
        Profile(name: "Very poor", bandwidthKbps: 1_000, noise: 0.25, expectedRungs: 0...0),
    ]

    /// A small deterministic generator, so a failure always reproduces.
    struct Noise {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53) * 2 - 1
        }
    }

    /// The modelled link and sender.
    struct Link {
        let profile: Profile
        var noise: Noise
        var estimate = 20_000.0  // x-google-start-bitrate

        static let stillKbps = 1_500.0

        mutating func sample(at point: LadderPoint, moving: Bool) -> LinkSample {
            let demand = moving ? Double(point.ceilingKbps) : Self.stillKbps
            let sending = min(demand, Double(point.ceilingKbps), estimate)
            let capacity = profile.bandwidthKbps * 0.85 * (1 + profile.noise * noise.next())
            estimate = min(capacity, max(estimate * 1.08, sending * 1.3), 40_000)
            // A point whose floor is more than the link carries is starved: a queue builds.
            let congested = Double(point.floorKbps) > profile.bandwidthKbps * 0.9
            return LinkSample(estimateKbps: estimate, sendingKbps: sending, congested: congested)
        }
    }

    static func run(_ profile: Profile, mode: QualityMode, seconds: Int = 180, seed: UInt64 = 7,
                    moving: (Int) -> Bool = { _ in true }) -> AdaptationLadder {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc, mode: mode)
        var link = Link(profile: profile, noise: Noise(state: seed))
        for t in 0..<seconds {
            _ = ladder.update(link.sample(at: ladder.current, moving: moving(t)), at: Double(t))
        }
        return ladder
    }

    @Test(arguments: profiles.map(\.name))
    func profileSettlesOnItsExpectedRung(_ name: String) {
        let profile = Self.profiles.first { $0.name == name }!
        for mode in QualityMode.allCases {
            for seed: UInt64 in [1, 7, 42] {
                let rung = Self.run(profile, mode: mode, seed: seed).current.rung
                #expect(profile.expectedRungs.contains(rung), "\(name), \(mode), seed \(seed): rung \(rung)")
            }
        }
    }

    @Test func aStillScreenOnALanStaysAtTheTop() {
        for mode in QualityMode.allCases {
            let ladder = Self.run(Self.profiles[0], mode: mode, seconds: 600, moving: { _ in false })
            #expect(ladder.index == 0, "\(mode)")
        }
    }

    @Test func workThatMixesStillAndMotionOnALanStaysAtTheTop() {
        // Typing and reading, with a scroll or a video every so often.
        let ladder = Self.run(Self.profiles[0], mode: .balanced, seconds: 600, moving: { $0 % 30 < 5 })
        #expect(ladder.index == 0)
    }

    @Test func settledLadderDoesNotFlap() {
        var ladder = Self.run(Self.profiles[3], mode: .balanced)
        var link = Link(profile: Self.profiles[3], noise: Noise(state: 99))
        var moves = 0
        for t in 180..<480 {
            if ladder.update(link.sample(at: ladder.current, moving: true), at: Double(t)) != nil { moves += 1 }
        }
        #expect(moves <= 2)
    }

    @Test func handoverRecoversTheRung() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        for t in 0..<3 { _ = ladder.update(LinkSample(estimateKbps: 300, congested: true), at: Double(t)) }
        let dipped = ladder.index
        for t in 3..<120 { _ = ladder.update(LinkSample(estimateKbps: 40_000, sendingKbps: 2_000), at: Double(t)) }
        #expect(dipped > 0 && ladder.index == 0)
    }
}

@Suite struct CongestionDetectorTests {
    @Test func sendRateComesFromBytes() {
        var detector = CongestionDetector()
        detector.add(SenderCounters(bytesSent: 0), at: 0)
        detector.add(SenderCounters(bytesSent: 250_000), at: 1)
        #expect(detector.sendingKbps == 2_000)
        #expect(!detector.congested)
    }

    @Test func lossOfTwoPercentIsCongestion() {
        var detector = CongestionDetector()
        detector.add(SenderCounters(packetsSent: 0, packetsLost: 0), at: 0)
        detector.add(SenderCounters(packetsSent: 1_000, packetsLost: 10), at: 1)
        #expect(!detector.congested)
        detector.add(SenderCounters(packetsSent: 2_000, packetsLost: 40), at: 2)
        #expect(detector.congested)
    }

    @Test func aFewPacketsSayNothingAboutLoss() {
        var detector = CongestionDetector()
        detector.add(SenderCounters(packetsSent: 0, packetsLost: 0), at: 0)
        detector.add(SenderCounters(packetsSent: 20, packetsLost: 5), at: 1)
        #expect(!detector.congested)
    }

    @Test func aGrowingRoundTripIsCongestion() {
        var detector = CongestionDetector()
        detector.add(SenderCounters(roundTrip: 0.007), at: 0)
        detector.add(SenderCounters(roundTrip: 0.020), at: 1)
        #expect(!detector.congested)
        detector.add(SenderCounters(roundTrip: 0.045), at: 2)
        #expect(detector.congested)
        // A new, higher base after 30 s is the path, not a queue.
        for t in 3...40 { detector.add(SenderCounters(roundTrip: 0.045), at: Double(t)) }
        #expect(!detector.congested)
    }
}

@Suite struct ClockSyncTests {
    @Test func offsetComesFromTheShortestRoundTrip() {
        var clock = ClockOffsetEstimator()
        // Peer clock is 1_000_000 us ahead. A slow exchange skews the midpoint; a fast one does not.
        clock.add(sentUs: 0, peerUs: 1_000_000 + 90_000, receivedUs: 100_000)
        clock.add(sentUs: 200_000, peerUs: 1_200_000 + 5_000, receivedUs: 210_000)
        #expect(clock.offsetUs == 1_000_000)
        #expect(clock.bestRoundTripUs == 10_000)
    }

    @Test func rtpMapsToHostTimeAcrossWrap() {
        let map = RTPClockMap(rtpTimestamp: UInt32.max - 89, hostMicroseconds: 5_000_000)
        #expect(map.hostMicroseconds(forRTP: UInt32.max - 89) == 5_000_000)
        #expect(map.hostMicroseconds(forRTP: 0) == 5_001_000)  // 90 ticks later is 1 ms.
        #expect(map.hostMicroseconds(forRTP: UInt32.max - 179) == 4_999_000)
    }

    @Test func histogramKeepsTheNewestFrames() {
        var h = FrameAgeHistogram(capacity: 4)
        for age in [10.0, 20, 30, 40, 1000] { h.add(age) }
        #expect(h.count == 4)
        #expect(h.percentile(1) == 1000)
        #expect(h.percentile(0.25) == 20)
        #expect(h.buckets.reduce(0, +) == 4 && h.buckets.last == 1)
        h.add(.nan)
        #expect(h.count == 4)
    }
}

@Suite struct StaticRefinementTests {
    @Test func refinesThreeTimesAfterMotionStops() {
        var r = StaticRefinement()
        r.frameSent(at: 0)
        let ticks = stride(from: 0.0, through: 1.0, by: 0.02).filter { r.tick(at: $0) }
        #expect(ticks.count == 3)
        #expect(ticks.allSatisfy { $0 < 0.5 })
        #expect(!r.isRefining)
    }

    @Test func newMotionStartsOver() {
        var r = StaticRefinement()
        r.frameSent(at: 0)
        let result219 = r.tick(at: 0.11)
        #expect(result219)
        r.frameSent(at: 0.15)
        let result222 = r.tick(at: 0.2)
        #expect(!result222)
        let result224 = r.tick(at: 0.26)
        #expect(result224)
        r.reset()
        let result227 = r.tick(at: 5)
        #expect(!result227)
    }
}
