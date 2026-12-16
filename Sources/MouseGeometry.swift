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
        if distance <= 2 && rect.height >= 200 {
            guard p.y >= rect.minY + 28 && p.y <= rect.maxY - 28 else { return nil }
        }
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

// Quartz coordinates have their origin at the top left of the main display.
extension ScreenGeometry {
    static func validDisplay(_ r: CGRect) -> Bool {
        (16...65536).contains(r.size.width) && (16...65536).contains(r.size.height)
            && abs(r.origin.x) <= 524288 && abs(r.origin.y) <= 524288
    }

    static func validMap(_ frames: [CGRect]) -> Bool {
        (1...16).contains(frames.count) && frames.enumerated().allSatisfy { i, frame in
            validDisplay(frame) && !frames.prefix(i).contains(frame)
        }
    }

    struct Crossing {
        let screen: CGRect
        let band: CGRect
        func accepts(_ point: CGPoint, on rect: CGRect) -> Bool {
            rect == screen && point.y >= band.minY && point.y < band.maxY
        }
    }

    // Never take a seam that macOS uses to reach another local display.
    // For a partially covered edge, mark and use its longest free span.
    static func crossing(_ frames: [CGRect], toward side: ScreenSide, preferred: CGRect?) -> Crossing? {
        let ordered = frames.sorted { a, b in
            let x = side == .left ? a.minX : -a.maxX
            let y = side == .left ? b.minX : -b.maxX
            return x == y ? a.minY < b.minY : x < y
        }
        for r in (preferred.flatMap { frames.contains($0) ? [$0] : nil } ?? []) + ordered {
            let x = side == .left ? r.minX - 3 : r.maxX + 3
            var spans = [r.minY..<r.maxY]
            for other in frames where x >= other.minX && x < other.maxX {
                var free = [Range<CGFloat>]()
                for span in spans {
                    if !span.overlaps(other.minY..<other.maxY) { free.append(span); continue }
                    if span.lowerBound < other.minY { free.append(span.lowerBound..<other.minY) }
                    if span.upperBound > other.maxY { free.append(other.maxY..<span.upperBound) }
                }
                spans = free
            }
            if let best = spans.max(by: { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }),
               best.upperBound - best.lowerBound >= 16 {
                return Crossing(screen: r, band: CGRect(x: r.minX, y: best.lowerBound, width: r.width, height: best.upperBound - best.lowerBound))
            }
        }
        return nil
    }
}

extension ScreenGeometry {
    // Offset is the right edge's center relative to the left, in Quartz points.
    struct Alignment {
        let left: Crossing
        let right: Crossing
        let offset: CGFloat
        let rightOriginY: CGFloat

        init?(left frames: [CGRect], right other: [CGRect], layout: ScreenLayout?, offset requested: CGFloat) {
            guard let a = ScreenGeometry.crossing(frames, toward: .right, preferred: layout?.leftDisplay),
                  let b = ScreenGeometry.crossing(other, toward: .left, preferred: layout?.rightDisplay),
                  requested.isFinite else { return nil }
            let minimum = min(64, a.band.height, b.band.height)
            let limit = (a.band.height + b.band.height) / 2 - minimum
            let delta = min(limit, max(-limit, requested))
            let origin = a.band.midY + delta - b.band.midY
            let start = max(a.band.minY, b.band.minY + origin)
            let end = min(a.band.maxY, b.band.maxY + origin)
            func clipped(_ edge: Crossing, _ y: CGFloat) -> Crossing {
                var band = edge.band
                band.origin.y = y
                band.size.height = end - start
                return Crossing(screen: edge.screen, band: band)
            }
            left = clipped(a, start)
            right = clipped(b, start - origin)
            offset = delta
            rightOriginY = origin
        }
    }
}
