import Foundation

// Local view of directly authenticated neighbors. A route is never inferred
// from a device name, another device's trust list or clipboard membership.
struct DeviceTopology {
    enum Edge { case left, top, right }
    enum Platform { case mac, windows, android }
    struct Node {
        let id: String
        let name: String
        let platform: Platform
        let edge: Edge
        let displays: [CGRect]
        let connected: Bool
        let allowsInput: Bool
    }
    let neighbors: [Node]
    func destination(on edge: Edge, preferred: String? = nil) -> Node? {
        let ready = neighbors.filter { $0.edge == edge && $0.connected && $0.allowsInput }
        if let preferred, let selected = ready.first(where: { $0.id == preferred }) { return selected }
        return ready.count == 1 ? ready[0] : nil
    }
    // Prefer a recently used direct connection. Never infer a route through
    // an absent computer, or pick a target using its display name.
    func replacement(for lost: String, recent: [String]) -> Node? {
        let live = neighbors.filter { $0.id != lost && $0.platform != .android && $0.connected && $0.allowsInput }
        for id in recent {
            if let node = live.first(where: { $0.id == id }) { return node }
        }
        return live.count == 1 ? live.first : nil
    }
    func ordered(_ edge: Edge) -> [Node] {
        neighbors.filter { $0.edge == edge }.sorted {
            $0.name == $1.name ? $0.id < $1.id : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

// Quartz coordinates. Reserve the middle third of the selected outside edge.
enum PhoneEdge: String, CaseIterable {
    case top, bottom, left, right, off
    func push(at p: CGPoint, dx:Double, dy:Double, screen r:CGRect, screens:[CGRect]) -> Double? {
        let distance, delta, offset, length: Double
        let outside: CGPoint
        switch self {
        case .top, .bottom:
            let top = self == .top
            distance = top ? p.y-r.minY : r.maxY-p.y
            delta = top ? -dy : dy
            offset = abs(p.x-r.midX); length = r.width
            outside = CGPoint(x:p.x,y:top ? r.minY-1 : r.maxY+1)
        case .left, .right:
            let left = self == .left
            distance = left ? p.x-r.minX : r.maxX-p.x
            delta = left ? -dx : dx
            offset = abs(p.y-r.midY); length = r.height
            outside = CGPoint(x:left ? r.minX-1 : r.maxX+1,y:p.y)
        case .off: return nil
        }
        guard delta > 0, (-0.5...2).contains(distance), offset <= length/6,
              !screens.contains(where: { $0.contains(outside) }) else { return nil }
        return delta
    }
}
