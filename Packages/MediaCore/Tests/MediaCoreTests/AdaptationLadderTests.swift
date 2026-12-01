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

    @Test func stepsDownAfterTwoSecondsBelowTheFloor() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        let result44 = ladder.update(estimateKbps: 8_000, at: 0)
        #expect(result44 == nil)
        let result46 = ladder.update(estimateKbps: 8_000, at: 1)
        #expect(result46 == nil)
        let moved = ladder.update(estimateKbps: 8_000, at: 2)
        #expect(moved != nil && ladder.index == 1)
    }

    @Test func aShortDipDoesNotStepDown() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        _ = ladder.update(estimateKbps: 8_000, at: 0)
        _ = ladder.update(estimateKbps: 30_000, at: 1)
        _ = ladder.update(estimateKbps: 8_000, at: 2)
        let result57 = ladder.update(estimateKbps: 8_000, at: 3.5)
        #expect(result57 == nil)
        #expect(ladder.index == 0)
    }

    @Test func stepsUpOnlyAfterTenSecondsWithMargin() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc, startKbps: 6_000)
        let start = ladder.index
        let target = ladder.points[start - 1].floorKbps
        // Just above the next floor is not enough.
        for t in 0...12 { _ = ladder.update(estimateKbps: Double(target) * 1.1, at: Double(t)) }
        #expect(ladder.index == start)
        for t in 13...22 { _ = ladder.update(estimateKbps: Double(target) * 1.3, at: Double(t)) }
        #expect(ladder.index == start)
        _ = ladder.update(estimateKbps: Double(target) * 1.3, at: 23)
        #expect(ladder.index == start - 1)
    }

    @Test func pressureStepsDownEvenWithBandwidth() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        _ = ladder.update(estimateKbps: 40_000, pressured: true, at: 0)
        let result78 = ladder.update(estimateKbps: 40_000, pressured: true, at: 2)
        #expect(result78 != nil)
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

/// The network profiles of plan section 17, run against the ladder with a modelled bandwidth
/// estimate: about 85 percent of the link, with noise that grows with loss and jitter. The
/// nightly workflow runs these, and so does every pull request. Real shaped-network runs use
/// Tools/netprofile.sh.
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

    static func run(_ profile: Profile, mode: QualityMode, seconds: Int = 180, seed: UInt64 = 7) -> AdaptationLadder {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc, mode: mode)
        var noise = Noise(state: seed)
        for t in 0..<seconds {
            // The transport's estimate never exceeds the sender's maximum.
            let estimate = min(profile.bandwidthKbps * 0.85 * (1 + profile.noise * noise.next()), 40_000)
            _ = ladder.update(estimateKbps: estimate, at: Double(t))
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

    @Test func settledLadderDoesNotFlap() {
        var ladder = Self.run(Self.profiles[3], mode: .balanced)
        var moves = 0
        var noise = Noise(state: 99)
        for t in 180..<480 {
            if ladder.update(estimateKbps: 6_000 * 0.85 * (1 + 0.15 * noise.next()), at: Double(t)) != nil { moves += 1 }
        }
        #expect(moves <= 2)
    }

    @Test func handoverRecoversTheRung() {
        var ladder = AdaptationLadder(topLongEdge: 2752, codec: .hevc)
        for t in 0..<3 { _ = ladder.update(estimateKbps: 0, at: Double(t)) }
        let dipped = ladder.index
        for t in 3..<120 { _ = ladder.update(estimateKbps: 40_000, at: Double(t)) }
        #expect(dipped > 0 && ladder.index == 0)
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
