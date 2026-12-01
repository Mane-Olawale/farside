import InputModel

/// The person's input settings (plan section 7, settings; Phase 6): scroll direction, trackpad
/// mode's pointer speed, and the Pencil pressure experiment. Applied to the recognizers' output
/// just before it is sent.
public struct InputPreferences: Sendable, Equatable, Codable {
    /// Natural: content follows the fingers, as on the iPad and a Mac trackpad by default.
    /// Off reverses every scroll, for people who set their Mac that way.
    public var naturalScrolling = true
    /// Trackpad mode's speed, a multiplier on the acceleration curve: 0.5 to 2.
    public var pointerSpeed = 1.0
    /// Pencil pressure on pointer moves while drawing (plan section 9, experiment).
    public var pencilPressure = false

    public init() {}

    public static let speedRange = 0.5...2.0

    public func scroll(dx: Double, dy: Double) -> (dx: Double, dy: Double) {
        naturalScrolling ? (dx, dy) : (-dx, -dy)
    }

    public func pointer(_ delta: Point2) -> Point2 {
        let speed = min(max(pointerSpeed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        return Point2(delta.x * speed, delta.y * speed)
    }
}
