import Foundation

enum InputSharingStatus: String {
    case off = "Off", disconnected = "Waiting for connection", recovering = "Reconnecting"
    case permission = "Permission needed", suspended = "Paused", peerOff = "Waiting for peer", ready = "Ready"
    static func resolve(requested: Bool, connected: Bool, inputReady: Bool, permissions: Bool,
                        captureEnabled: Bool, peerEnabled: Bool, paused: Bool) -> Self {
        guard requested else { return .off }
        guard connected else { return .disconnected }
        guard permissions else { return .permission }
        guard inputReady else { return .recovering }
        guard captureEnabled, !paused else { return .suspended }
        return peerEnabled ? .ready : .peerOff
    }
}

struct AppVersion: Codable, Equatable, Comparable {
    let version: String
    let build: Int
    var components: [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              build >= 0 && build <= 1_000_000 else { return nil }
        return parts.compactMap { Int($0) }
    }
    var label: String { "\(version) · build \(build)" }
    static var current: Self {
        Self(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.2",
             build: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0)
    }
    static func < (lhs: Self, rhs: Self) -> Bool {
        guard let a = lhs.components, let b = rhs.components else { return false }
        return a == b ? lhs.build < rhs.build : a.lexicographicallyPrecedes(b)
    }
    static func releaseTag(_ tag: String) -> Self? {
        let raw = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let pieces = raw.components(separatedBy: "-build")
        guard pieces.count <= 2 else { return nil }
        let build = pieces.count == 2 ? Int(pieces[1]) : 0
        guard let build else { return nil }
        let value = Self(version: pieces[0], build: build)
        return value.components == nil ? nil : value
    }
    func peerNotice(_ peer: Self?) -> String {
        guard let peer else { return ui("This Mac %1$@ · Peer version unavailable\nUpdate the other Mac to see its version.", "\(label)") }
        if self == peer { return ui("Builds match · %1$@", "\(label)") }
        return ui("Different builds · This Mac %1$@ / other Mac %2$@\nUpdate both Macs to use the same features.", "\(label)", "\(peer.label)")
    }
}

struct InputHealth: Equatable {
    let samples: Int
    let rttMS: Double
    let p95MS: Double
    let jitterMS: Double
    let queueMaxMS: Double
    var label: String {
        ui("Round trip %1$@ ms · p95 %2$@ ms · jitter %3$@ ms · peak queue wait %4$@ ms", "\(Int(rttMS.rounded()))", "\(Int(p95MS.rounded()))", "\(Int(jitterMS.rounded()))", "\(Int(queueMaxMS.rounded()))")
    }
}

struct InputMeasurements {
    enum ProbeAction: Equatable { case send(UUID), wait, reconnect }
    private var pending: (UUID, TimeInterval)?
    private var confirmation: (UUID, TimeInterval)?
    private var samples: [Double] = []
    private var queueSamples: [Double] = []
    mutating func nextProbe(now: TimeInterval, lastAuthenticated: TimeInterval, schedulerDelay: TimeInterval) -> ProbeAction {
        if let (_, sent) = confirmation {
            guard now - sent >= 12 else { return .wait }
            // An authenticated frame or a delayed local callback warrants a fresh
            // measurement. Active control has its own shorter held-input timeout.
            if lastAuthenticated <= sent && schedulerDelay < 2 { return .reconnect }
            confirmation = nil
        } else if let (_, sent) = pending {
            guard now - sent >= 3 else { return .wait }
            let id = UUID()
            confirmation = (id, now)
            return .send(id)
        }
        let id = UUID()
        pending = (id, now)
        return .send(id)
    }
    mutating func receive(_ id: UUID, now: TimeInterval) -> Bool {
        let probe = pending?.0 == id ? pending : confirmation
        guard let (expected, started) = probe, expected == id, now >= started else { return false }
        pending = nil
        confirmation = nil
        samples.append((now - started) * 1000)
        if samples.count > 60 { samples.removeFirst() }
        return true
    }
    mutating func queueWait(_ ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        queueSamples.append(ms); if queueSamples.count > 120 { queueSamples.removeFirst() }
    }
    var snapshot: InputHealth? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let jitter = zip(samples, samples.dropFirst()).map { abs($0 - $1) }
        return InputHealth(samples: samples.count, rttMS: samples.last!,
            p95MS: sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)],
            jitterMS: jitter.isEmpty ? 0 : jitter.reduce(0, +) / Double(jitter.count), queueMaxMS: queueSamples.max() ?? 0)
    }
}

struct MotionCadence {
    private var previous: (sent: Double, arrived: Double)?
    private var cursor = 0
    private var sentIntervals: [Double] = []
    private var arrivalIntervals: [Double] = []
    private var excessIntervals: [Double] = []
    private(set) var bursts = 0
    var count: Int { sentIntervals.count }
    // Compare intervals on each Mac's own monotonic clock. Clock origins need
    // not agree. This measures delivery jitter, never absolute one-way latency.
    mutating func record(sent: Double?, arrived: Double) {
        guard let sent, sent.isFinite, sent >= 0, arrived.isFinite else { previous = nil; return }
        defer { previous = (sent, arrived) }
        guard let previous else { return }
        let source = sent - previous.sent, arrival = arrived - previous.arrived
        // Ignore deliberate pauses, changed clock origins, and invalid ordering.
        guard source > 0, source <= 0.1, arrival >= 0 else { return }
        let excess = max(0, arrival - source) * 1000
        if source >= 0.004 && arrival < 0.002 { bursts += 1 }
        // Percentiles only need the most recent samples, in any order.
        if count < 240 {
            sentIntervals.append(source * 1000)
            arrivalIntervals.append(arrival * 1000)
            excessIntervals.append(excess)
        } else {
            sentIntervals[cursor] = source * 1000
            arrivalIntervals[cursor] = arrival * 1000
            excessIntervals[cursor] = excess
            cursor = (cursor + 1) % 240
        }
    }
    private func p95(_ values: [Double]) -> Int {
        guard !values.isEmpty else { return 0 }
        return Int(values.sorted()[max(0, Int(ceil(Double(values.count) * 0.95)) - 1)].rounded())
    }
    var sourceP95: Int { p95(sentIntervals) }
    var arrivalP95: Int { p95(arrivalIntervals) }
    var excessP95: Int { p95(excessIntervals) }
    var label: String? {
        guard count >= 10 else { return nil }
        return ui("Pointer interval p95 · sent %1$@ ms / received %2$@ ms · added jitter %3$@ ms", "\(sourceP95)", "\(arrivalP95)", "\(excessP95)")
    }
}
