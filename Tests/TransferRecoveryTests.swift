import Foundation
import CryptoKit

func transferRecoveryTests() throws {
    var window = ReceiptWindow()
    for _ in 0..<32 { window.observe(0.4) }
    try Check.that(window.limit == 16, "stable high RTT does not reduce throughput")
    window.observe(0.02)
    for _ in 0..<16 { window.observe(0.45) }
    try Check.that(window.limit == 8, "sustained file receipt slowdown bounds in-flight bytes")
    for _ in 0..<128 { window.observe(0.02) }
    try Check.that(window.limit == 16, "receipt window recovers without exceeding negotiated ceiling")
    var fastLink = ReceiptWindow()
    for ms in [8.0, 70, 9, 65] { fastLink.observeInput(ms) }
    try Check.that(fastLink.inputLimit == 16, "isolated latency spikes do not throttle file transfer")
    fastLink.observeInput(69)
    try Check.that(fastLink.inputLimit == 8, "react to sustained extra latency on a fast network before 120 ms")
    fastLink.observeInput(12)
    try Check.that(fastLink.inputLimit == 9, "ease file traffic back up when input recovers")
    window.observeInput(130)
    try Check.that(window.inputLimit == 16, "one moderate input spike keeps the file window")
    window.observeInput(145)
    try Check.that(window.inputLimit == 8, "sustained input congestion halves the file window")
    for _ in 0..<6 { window.observeInput(320) }
    try Check.that(window.inputLimit == 4, "congestion still allows file progress")
    for _ in 0..<20 { window.observeInput(24) }
    try Check.that(window.inputLimit == 16, "responsive input restores full throughput")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let src = root.appendingPathComponent("source.bin"), dst = root.appendingPathComponent("target.bin")
    let bytes = Data(repeating: 0x18, count: 6 * BulkBlock.capacity + 13)
    try bytes.write(to: src)
    let tx = FileTransferWorker(), rx = FileTransferWorker()
    var toRx = [FilePacket](), toTx = [FilePacket](), progress = [Double]()
    tx.send = { _, packet, reply in toRx.append(packet); reply(true) }
    rx.send = { _, packet, reply in toTx.append(packet); reply(true) }
    tx.onStatus = { _, value, _ in if let value { progress.append(value) } }
    func start() throws {
        toRx = []; toTx = []; progress = []
        try tx.sendSelection([src], to: "B", bulk: true, resume: true)
        guard let first = toRx.first else { throw ClipError.invalid("missing offer") }
        rx.receive(toRx.removeFirst(), from: "A")
        rx.accept(id: first.id, destination: dst, allowResume: true)
        tx.receive(toTx.removeFirst(), from: "B")
        try Check.that(progress == [0] && toRx.count == 7, "reading all blocks is not delivery")
        rx.receive(toRx.removeFirst(), from: "A")
        tx.receive(toTx.removeFirst(), from: "B")
        try Check.that(progress.last == Double(BulkBlock.capacity)/Double(bytes.count), "only acknowledged bytes advance sender progress")
        rx.receive(toRx.removeFirst(), from: "A")
        let stalled = Date().addingTimeInterval(35)
        tx.checkTimeout(now: stalled); rx.checkTimeout(now: stalled)
        try Check.that(tx.busy && rx.busy, "a slow connection does not discard a negotiated checkpoint after 30 seconds")
        // Discard the second ACK and five in-flight blocks.
        tx.disconnected(); rx.disconnected(); toRx = []; toTx = []
    }
    try start()
    tx.reconnected(to: "B", supportsResume: true)
    rx.reconnected(to: "A", supportsResume: true)
    rx.receive(toRx.removeFirst(), from: "A")
    tx.receive(toTx.removeFirst(), from: "B")
    try Check.that(toRx.first?.offset == 2 * Int64(BulkBlock.capacity) && toRx.count == 5, "resume skips received block even when its ACK was lost")
    while !toRx.isEmpty && toRx.first?.kind == .chunk {
        rx.receive(toRx.removeFirst(), from: "A"); tx.receive(toTx.removeFirst(), from: "B")
    }
    try Check.that(!progress.contains(1) && toRx.first?.kind == .finish, "no full bar before destination commit")
    rx.receive(toRx.removeFirst(), from: "A"); tx.receive(toTx.removeFirst(), from: "B")
    try Check.that(try Data(contentsOf: dst) == bytes && progress.last == 1 && !tx.busy && !rx.busy, "resumed transfer verifies and commits once")
    try fm.removeItem(at: dst)
    try start()
    tx.reconnected(to: "different", supportsResume: true)
    rx.checkTimeout(now: Date().addingTimeInterval(601))
    try Check.that(!tx.busy && !rx.busy && toRx.isEmpty && (try fm.contentsOfDirectory(atPath: root.path)).count == 1, "different peer and expiry clear pending transfer")
    try start()
    tx.reconnected(to: "B", supportsResume: true)
    rx.receive(toRx.removeFirst(), from: "A")
    var response = toTx.removeFirst(); response.digest = Data(repeating: 0xff, count: 32)
    tx.receive(response, from: "B")
    try Check.that(!tx.busy && toRx.first?.kind == .cancel, "mismatched prefix cannot resume")
    rx.cancel()
    try start()
    try Data("changed".utf8).write(to: src)
    tx.reconnected(to: "B", supportsResume: true)
    rx.receive(toRx.removeFirst(), from: "A")
    tx.receive(toTx.removeFirst(), from: "B")
    try Check.that(!tx.busy && toRx.first?.kind == .cancel, "modified original cannot resume")
    rx.cancel()
    try Check.rejects("resume without negotiated binary format") {
        try FilePacket(kind: .offer, id: UUID(), name: "x", size: 1, resumable: true).validate()
    }
    try Check.rejects("malformed resume receipt") {
        try FilePacket(kind: .accept, id: UUID(), bulk: true, resumable: true, continuation: true).validate()
    }

    let folder = root.appendingPathComponent("Example", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try bytes.write(to: folder.appendingPathComponent("한글.bin"))
    var failures: [URL] = []
    tx.onFailedItems = { _, failed in failures = failed }
    toRx = []; toTx = []
    let missing = root.appendingPathComponent("missing")
    try tx.sendSelection([src, missing, folder], to: "B", bulk: true, resume: true)
    var names: [String] = []
    for _ in 0..<100 where !toRx.isEmpty || !toTx.isEmpty {
        if !toRx.isEmpty {
            let packet = toRx.removeFirst()
            rx.receive(packet, from: "A")
            if let name = packet.name {
                names.append(name)
                rx.accept(id: packet.id, destination: root.appendingPathComponent("received-" + name), allowResume: true)
            }
        }
        if !toTx.isEmpty { tx.receive(toTx.removeFirst(), from: "B") }
    }
    try Check.that(names == ["source.bin", "Example.zip"] && failures == [missing] && !tx.busy, "selection sends in order and retries exclude completed items")
    let archive = try Data(contentsOf: root.appendingPathComponent("received-Example.zip"))
    try Check.that(archive.starts(with: [80,75,3,4]), "folder travels as a ZIP without automatic extraction")
}

// Two authenticated TCP sessions and the actual asynchronous worker bridge.
// Stop the listener during the first window, then reconnect on a new port.
func recoveryLoopbackTest() throws {
    try runInterruptedTransfer(drop: false)
    try runInterruptedTransfer(drop: true)
}

private func runInterruptedTransfer(drop: Bool) throws {
    let root = try testFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("a.bin"), dest = root.appendingPathComponent("b.bin")
    let bytes = Data(repeating: 0xa5, count: 20 * BulkBlock.capacity + 9)
    try bytes.write(to: source)
    let secret = try PairCode.create(), idA = UUID().uuidString, idB = UUID().uuidString
    let a = try LocalTransport(code: secret, device: idA, name: "A", discovery: false)
    let b = try LocalTransport(code: secret, device: idB, name: "B", discovery: false)
    let tx = FileTransfer(), rx = FileTransfer()
    defer { a.stop(); b.stop(); tx.stop(); rx.stop() }
    var target: ConnectedPeer?, origin: ConnectedPeer?
    var interrupted = false, done = false, approvals = 0
    var restartOffset: Int64?
    a.onPeerDetails = { peers in
        guard peers.first?.connection != target?.connection else { return }
        target = peers.first
        tx.disconnected()
        if let target { tx.reconnected(target) }
    }
    b.onPeerDetails = { peers in
        guard peers.first?.connection != origin?.connection else { return }
        origin = peers.first
        rx.disconnected()
        if let origin { rx.reconnected(origin) }
    }
    b.onListening = { a.connectLoopback(port: $0, expected: idB) }
    tx.send = { peer, packet, reply in a.sendFeature(.init(file: packet), to: peer, completion: reply) }
    rx.send = { peer, packet, reply in b.sendFeature(.init(file: packet), to: peer, completion: reply) }
    let directory = try ReceiveDirectory(root)
    rx.onOffer = { _, file in
        approvals += 1
        rx.accept(id: file.id, destination: dest, directory: drop ? directory : nil, keepBoth: drop, allowResume: true)
    }
    tx.onComplete = { _ in done = true }
    a.onFeature = { peer, packet in
        if let file = packet.file {
            if file.continuation == true { restartOffset = file.offset }
            tx.receive(file, from: peer)
        }
    }
    b.onFeature = { peer, packet in
        guard let file = packet.file else { return }
        rx.receive(file, from: peer)
        if file.kind == .chunk && !interrupted {
            interrupted = true
            b.stop()
        }
    }
    a.start(); b.start()
    waitFor { target != nil && origin != nil }
    guard let first = target else { throw ClipError.invalid("no initial connection") }
    if drop {
        try tx.offer(url: source, to: first.device, id: UUID(), bulk: true, resumable: true)
    } else { tx.sendSelection([source], to: first) }
    waitFor { interrupted && target == nil && origin == nil }
    try Check.that(interrupted && target == nil && origin == nil && !done, "parent connection drops during file transfer")
    if drop { try Data([7]).write(to: dest) }
    b.start()
    waitFor({ done }, seconds: 12)
    try Check.that(done && approvals == 1 && (restartOffset ?? 0) > 0, "new encrypted connection resumes accepted file without prompting twice")
    if drop {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        print("Drop fixture entries: \(names)")
        try Check.that(try Data(contentsOf: dest) == Data([7]), "resumed Finder drop preserves a destination created while offline")
        try Check.that(names == ["a.bin", "b 2.bin", "b.bin"] && (try Data(contentsOf: root.appendingPathComponent("b 2.bin"))) == bytes, "resumed drop commits exactly one verified copy")
    } else {
        try Check.that(try Data(contentsOf: dest) == bytes, "loopback resumed file is byte-for-byte identical")
    }
}
