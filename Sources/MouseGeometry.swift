import Foundation
import CoreGraphics

enum ScreenGeometry {
    static let fileEdgeWidth: CGFloat = 16

    static func fileExit(at point: CGPoint, side: ScreenSide, displays: [CGRect]) -> CGRect? {
        exit(at: point, deltaX: side == .left ? -1 : 1, side: side, displays: displays, distance: fileEdgeWidth)
    }
    static func clamp(_ point: CGPoint, to rect: CGRect, inset: CGFloat = 1) -> CGPoint {
        CGPoint(x: min(max(point.x, rect.minX + inset), rect.maxX - inset), y: min(max(point.y, rect.minY + inset), rect.maxY - inset))
    }
    static func fraction(_ y: CGFloat, in rect: CGRect) -> Double { Double(min(1, max(0, (y - rect.minY) / max(1, rect.height)))) }
    static func entry(side: ScreenSide, fraction: Double, displays: [CGRect]) -> (CGPoint, CGRect)? {
        guard let rect = displays.sorted(by: { side == .left ? $0.minX < $1.minX : $0.maxX > $1.maxX }).first else { return nil }
        return (clamp(CGPoint(x: side == .left ? rect.minX + 4 : rect.maxX - 4, y: rect.minY + rect.height * fraction), to: rect), rect)
    }
    static func exit(at p: CGPoint, deltaX: Double, side: ScreenSide, displays: [CGRect], distance: CGFloat = 2) -> CGRect? {
        guard (side == .left ? deltaX < 0 : deltaX > 0), let rect = displays.first(where: { $0.insetBy(dx: -1, dy: -1).contains(p) }) else { return nil }
        let edge = side == .left ? rect.minX : rect.maxX
        guard abs(p.x - edge) <= distance else { return nil }
        let beyond = CGPoint(x: edge + (side == .left ? -3 : 3), y: p.y)
        guard !displays.contains(where: { $0.contains(beyond) }) else { return nil }
        return rect
    }
    static func project(_ p: CGPoint, displays: [CGRect]) -> CGPoint {
        if displays.contains(where: { $0.contains(p) }) { return p }
        return displays.map { clamp(p, to: $0) }.min(by: { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) }) ?? p
    }
}

// Display topology changes independently of input. Keep the same Quartz coordinate
// system as mouse events and invalidate it when AppKit announces a display change.
final class DisplayBoundsCache {
    private let read: () -> [CGRect]
    private var snapshot: [CGRect]?
    init(read: @escaping () -> [CGRect]) { self.read = read }
    func bounds() -> [CGRect] {
        if let snapshot { return snapshot }
        let current = read()
        if !current.isEmpty { snapshot = current }
        return current
    }
    func refresh() -> Bool {
        let previous = snapshot
        snapshot = nil
        let current = bounds()
        guard let previous else { return false }
        return current.isEmpty || previous.count != current.count || !previous.allSatisfy(current.contains)
    }
}

// Count outward movement at the edge, not the impact that brought the cursor there.
struct EdgePush {
    private var began: Date?
    private var previous: Date?
    private var distance = 0.0
    var active: Bool { began != nil }

    mutating func advance(delta: Double, at now: Date) -> Double {
        if let previous, !(0...0.25).contains(now.timeIntervalSince(previous)) { self = EdgePush() }
        self.previous = now
        let start = began ?? now
        began = start
        distance += min(8, abs(delta))
        let elapsed = now.timeIntervalSince(start)
        let quick = min(distance / 24, elapsed / 0.016)
        return min(1, max(elapsed / 0.100, quick))
    }
}
