import AppKit

// Replay decoded moves without posting to WindowServer or touching the pointer.
// Run with bash test.sh build --pointer-benchmark.
@main
struct PointerBenchmark {
    static func main() throws {
        let receiver = MouseSharing(local: "rx", native: false)
        let id = UUID(), now = Date().addingTimeInterval(5)
        receiver.displays = { [CGRect(x: 0, y: 0, width: 1600, height: 900)] }
        receiver.send = { _, _, reply in reply(true) }
        receiver.setPeer("tx")
        receiver.setSide(.left)
        try receiver.setEnabled(true)
        receiver.receive(MousePacket(kind: .availability, enabled: true), from: "tx", now: now)
        receiver.receive(MousePacket(kind: .enter, token: id, side: .left, fraction: 0.5), from: "tx", now: now)
        let source = CGEventSource(stateID: .privateState)
        var last = CGPoint.zero, events = 0
        receiver.onInput = { packet, point in
            guard let event = MouseSharing.makeEvent(packet, at: point, pressed: [], source: source) else {
                fatalError("Invalid move")
            }
            last = event.location
            events += 1
        }
        let moves = (0..<128).map { i in
            MousePacket(kind: .input, token: id, action: .move, dx: i < 64 ? 2.25 : -2.25)
        }
        // Stay clear of the edge that returns control.
        receiver.receive(MousePacket(kind: .input, token: id, action: .move, dx: 400), from: "tx", now: now)
        precondition(last.x == 404)
        var baseline = 0.0
        for size in [1, 4, 8] {
            var timings = [Double]()
            for _ in 0..<7 {
                events = 0
                let start = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<64 {
                    for i in stride(from: 0, to: moves.count, by: size) {
                        if size > 1 { receiver.setInputBatch(true) }
                        for j in i..<(i + size) { receiver.receive(moves[j], from: "tx", now: now) }
                        if size > 1 { receiver.setInputBatch(false) }
                    }
                }
                timings.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                precondition(last == CGPoint(x: 404, y: 450))
                precondition(events == 8192 / size, "Unexpected presentation count")
            }
            let median = timings.sorted()[3]
            if size == 1 { baseline = median }
            if size == 8 && median > baseline * 1.2 {
                print("::warning::Batched pointer processing took over 120% of the single event baseline")
            }
            print("read_size=\(size) moves=8192 events=\(events) median_ms=\(timings.sorted()[3])")
        }
        receiver.stop()
    }
}
