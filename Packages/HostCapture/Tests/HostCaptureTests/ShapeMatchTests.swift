import Testing
@testable import HostCapture

@Suite struct ShapeMatchTests {
    // A 16:10 laptop panel's scaled modes and a 4:3 one, as macOS lists them.
    static let current = DisplayModeOption(id: 1, width: 1512, height: 982, pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120)
    static let modes = [
        current,
        DisplayModeOption(id: 2, width: 1800, height: 1169, pixelWidth: 3600, pixelHeight: 2338, refreshRate: 120),
        DisplayModeOption(id: 3, width: 1024, height: 768, pixelWidth: 2048, pixelHeight: 1536, refreshRate: 120),
        DisplayModeOption(id: 4, width: 1024, height: 768, pixelWidth: 1024, pixelHeight: 768, refreshRate: 120),
        DisplayModeOption(id: 5, width: 1280, height: 960, pixelWidth: 2560, pixelHeight: 1920, refreshRate: 60),
        DisplayModeOption(id: 6, width: 1280, height: 960, pixelWidth: 2560, pixelHeight: 1920, refreshRate: 120),
    ]

    @Test func picksTheClosestShapeKeepingRetinaRateAndSize() {
        // iPad Pro 13-inch: 2752 × 2064, 4:3.
        let choice = ShapeMatch.choose(from: Self.modes, current: Self.current, targetAspect: 2752.0 / 2064)
        #expect(choice?.id == 6)
    }

    @Test func noChangeWhenAlreadyClosest() {
        #expect(ShapeMatch.choose(from: Self.modes, current: Self.current, targetAspect: 1512.0 / 982) == nil)
    }

    @Test func nothingToChooseFrom() {
        #expect(ShapeMatch.choose(from: [], current: Self.current, targetAspect: 4.0 / 3) == nil)
        #expect(ShapeMatch.choose(from: Self.modes, current: Self.current, targetAspect: 0) == nil)
    }
}
