import InputModel
import Testing
@testable import ClientInput

@Suite struct InputPreferencesTests {
    @Test func scrollDirection() {
        var p = InputPreferences()
        #expect(p.scroll(dx: 3, dy: -4) == (3, -4))
        p.naturalScrolling = false
        #expect(p.scroll(dx: 3, dy: -4) == (-3, 4))
    }

    @Test func pointerSpeedIsClamped() {
        var p = InputPreferences()
        p.pointerSpeed = 1.5
        #expect(p.pointer(Point2(2, -4)) == Point2(3, -6))
        p.pointerSpeed = 9
        #expect(p.pointer(Point2(1, 1)) == Point2(2, 2))
        p.pointerSpeed = 0
        #expect(p.pointer(Point2(2, 2)) == Point2(1, 1))
    }
}
