import CoreGraphics

/// Turns scrolling of any length into touches on the TV's limited touch surface. At an edge the finger
/// lifts, and it comes back down in the middle if the scrolling goes on.
public struct Swipe {
    public struct Step: Equatable {
        public var phase: TouchPhase
        public var point: CGPoint
        public init(_ phase: TouchPhase, _ point: CGPoint) { self.phase = phase; self.point = point }
    }

    public static let center = CGPoint(x: RemoteConnection.touchSize / 2, y: RemoteConnection.touchSize / 2)
    public private(set) var point = Swipe.center
    private var touching = false

    public init() {}

    public mutating func move(dx: Double, dy: Double) -> [Step] {
        guard dx != 0 || dy != 0 else { return [] }
        var steps: [Step] = []
        if !touching {
            point = Self.center
            touching = true
            steps.append(Step(.began, point))
        }
        let target = CGPoint(x: point.x + dx, y: point.y + dy)
        let limit = 0...RemoteConnection.touchSize
        point = CGPoint(x: min(max(target.x, limit.lowerBound), limit.upperBound), y: min(max(target.y, limit.lowerBound), limit.upperBound))
        steps.append(Step(.moved, point))
        return point == target ? steps : steps + end()
    }

    public mutating func end() -> [Step] {
        guard touching else { return [] }
        touching = false
        return [Step(.ended, point)]
    }
}
