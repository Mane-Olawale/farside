import Foundation

/// Match iPad shape (plan section 10, displays): pick the Mac display mode whose shape is closest
/// to the iPad's, so the picture fills the iPad instead of being letterboxed. Pure, so the choice
/// is a unit test; the host applies it with the public display mode API.
public struct DisplayModeOption: Sendable, Equatable {
    public var id: Int32
    /// Points.
    public var width: Int
    public var height: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var refreshRate: Double

    public init(id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double) {
        self.id = id
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
    }

    public var aspect: Double { height > 0 ? Double(width) / Double(height) : 0 }
    public var isHiDPI: Bool { pixelWidth > width }
}

public enum ShapeMatch {
    /// The mode to switch to, or nil when the current one is already the closest shape. Among
    /// modes of the closest shape it keeps the current mode's Retina-ness and refresh rate, then
    /// takes the one nearest the current size, so text stays as readable as it was.
    public static func choose(from modes: [DisplayModeOption], current: DisplayModeOption, targetAspect: Double) -> DisplayModeOption? {
        guard targetAspect > 0, !modes.isEmpty else { return nil }
        func shapeError(_ mode: DisplayModeOption) -> Double { abs(log(mode.aspect / targetAspect)) }
        let best = modes.map(shapeError).min() ?? .infinity
        // Within 1 percent of the best shape counts as the same shape.
        let shaped = modes.filter { shapeError($0) <= best + 0.01 }
        guard shapeError(current) > best + 0.01 else { return nil }
        let candidates = shaped.filter { $0.isHiDPI == current.isHiDPI }.nonEmpty ?? shaped
        let sameRate = candidates.filter { abs($0.refreshRate - current.refreshRate) < 1 }.nonEmpty ?? candidates
        return sameRate.min { a, b in
            abs(a.width * a.height - current.width * current.height) < abs(b.width * b.height - current.width * current.height)
        }
    }
}

extension Array {
    var nonEmpty: Self? { isEmpty ? nil : self }
}
