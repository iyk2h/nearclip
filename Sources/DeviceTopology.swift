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
    func ordered(_ edge: Edge) -> [Node] {
        neighbors.filter { $0.edge == edge }.sorted {
            $0.name == $1.name ? $0.id < $1.id : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
