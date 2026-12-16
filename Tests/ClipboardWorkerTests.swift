import AppKit
import Network
import CryptoKit

// NSPasteboard caches are mutable objects within a process. Test assertions
// must not inspect the same object while its worker is reading or writing it.
private func waitForClipboardIdle(_ syncs: [ClipboardSync]) throws {
    waitFor({ syncs.allSatisfy { $0.isIdle } }, seconds: 10)
    guard syncs.allSatisfy({ $0.isIdle }) else { throw ClipError.invalid("Clipboard fixture did not finish its queued work") }
}

func clipboardWorkerTests() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let worker = DispatchQueue(label: "nearclip.test.clipboard-worker")
    let sync = ClipboardSync(board: board, device: "local", backgroundIO: true, workQueue: worker)
    sync.connected = true
    try waitForClipboardIdle([sync])
    defer { sync.stop(); waitFor({ sync.isIdle }, seconds: 10) }
    var sent: [ClipMessage] = [], activities = 0, callbacksOnMain = true
    sync.onLocal = { callbacksOnMain = callbacksOnMain && Thread.isMainThread; sent.append($0) }
    sync.onActivity = { _ in callbacksOnMain = callbacksOnMain && Thread.isMainThread; activities += 1 }
    board.clearContents(); board.setString("first", forType: .string)
    worker.suspend(); sync.poll()
    board.clearContents(); board.setString("second", forType: .string); sync.poll()
    board.clearContents(); board.setString("latest", forType: .string); sync.poll()
    worker.resume()
    try waitForClipboardIdle([sync])
    try Check.that(sent.count == 1 && sent[0].payload.data == Data("latest".utf8), "clipboard worker coalesces rapid copies and never publishes stale contents")
    // Exercise the production background path without touching the general pasteboard.
    let largeText = String(repeating: "x", count: ClipPayload.automaticLimit + 1)
    board.clearContents(); board.setString(largeText, forType: .string)
    let beforeLarge = sent.count
    sync.poll(); try waitForClipboardIdle([sync])
    try Check.that(sent.count == beforeLarge, "a large copy stays local without Send Now")
    sync.peerLimit = ClipPayload.legacyMaxBytes
    sync.poll(force: true); try waitForClipboardIdle([sync])
    try Check.that(sent.count == beforeLarge, "Send Now respects the older Mac's clipboard limit")
    sync.peerLimit = ClipPayload.maxBytes
    sync.poll(force: true); try waitForClipboardIdle([sync])
    try Check.that(sent.count == beforeLarge + 1 && sent.last?.payload.data == Data(largeText.utf8),
                   "Send Now re-reads and shares the large item once with a capable peer")
    let png = try fixturePNG()
    let incoming = ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: ClipPayload(type: "public.png", data: png))
    _ = sync.receive(incoming)
    try waitForClipboardIdle([sync])
    try Check.that(board.data(forType: .png) == png && board.data(forType: .tiff) != nil, "background image preparation retains native PNG and TIFF paste support")
    let beforeEcho = sent.count; sync.poll()
    try waitForClipboardIdle([sync])
    try Check.that(sent.count == beforeEcho, "background clipboard commit does not echo")

    worker.suspend()
    let stale = ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: ClipPayload(type: "public.utf8-plain-text", data: Data("stale remote".utf8)))
    _ = sync.receive(stale)
    board.clearContents(); board.setString("new local", forType: .string)
    worker.resume()
    try waitForClipboardIdle([sync])
    try Check.that(board.string(forType: .string) == "new local", "copy during background preparation cannot be overwritten by remote completion")
    sync.poll(); try waitForClipboardIdle([sync])
    try Check.that(sent.last?.payload.data == Data("new local".utf8), "newer local copy is still published after rejecting stale remote work")

    for interruption in 0..<3 {
        worker.suspend()
        _ = sync.receive(ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: stale.payload))
        if interruption == 0 { sync.enabled = false; sync.enabled = true }
        if interruption == 1 { sync.connected = false; sync.connected = true }
        if interruption == 2 { sync.stop() }
        worker.resume()
        try waitForClipboardIdle([sync])
        try Check.that(board.string(forType: .string) == "new local", "pause, reconnect, or stop invalidates in-progress clipboard preparation")
    }
    board.clearContents(); board.setString("private", forType: .string)
    board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    let beforePrivate = sent.count
    sync.poll(); try waitForClipboardIdle([sync])
    try Check.that(sent.count == beforePrivate, "background reader retains confidential clipboard filtering")

    worker.suspend()
    for value in ["older remote", "latest remote"] {
        _ = sync.receive(ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: ClipPayload(type: "public.utf8-plain-text", data: Data(value.utf8))))
    }
    worker.resume()
    try waitForClipboardIdle([sync])
    try Check.that(board.string(forType: .string) == "latest remote", "newest pending remote copy wins without an intermediate stale write")
    let beforeError = activities
    _ = sync.receive(ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: ClipPayload(type: "public.png", data: Data("invalid".utf8))))
    try waitForClipboardIdle([sync])
    try Check.that(board.string(forType: .string) == "latest remote" && activities > beforeError && callbacksOnMain, "invalid background image leaves clipboard intact and callbacks remain on main")

    // A malformed local clipboard is reported once until its change count moves.
    board.clearContents(); board.setData(Data("invalid local PNG".utf8), forType: .png)
    let beforeInvalidLocal = activities
    sync.poll(); try waitForClipboardIdle([sync])
    for _ in 0..<10 { sync.poll(); try waitForClipboardIdle([sync]) }
    try Check.that(activities == beforeInvalidLocal + 1, "invalid local image is not decoded and reported again on every poll")
    try ClipboardCodec.write(stale.payload, to: board, id: UUID())
    sync.baseline(); try waitForClipboardIdle([sync])
    let beforeForce = sent.count
    worker.suspend(); sync.poll(); sync.poll(force: true)
    for _ in 0..<20 { sync.poll() }
    worker.resume(); try waitForClipboardIdle([sync])
    try Check.that(sent.count == beforeForce + 1 && sent.last?.payload == stale.payload, "automatic polling cannot replace a queued explicit resend of remote contents")

    // Hold the clipboard worker longer than the old three-second probe deadline.
    // Real TCP probes must continue while this work cannot finish.
    let code = try PairCode.create(), local = UUID().uuidString, remote = UUID().uuidString
    let server = try LocalTransport(code: code, device: local, name: "Worker test receiver", discovery: false)
    let client = try LocalTransport(code: code, device: remote, name: "Worker test sender", discovery: false)
    defer { server.stop(); client.stop() }
    server.onListening = { client.connectLoopback(port: $0, expected: local) }
    var sampleCount = 0, lostInput = false
    server.onMetrics = { _, _ in sampleCount += 1 }
    server.start(); client.start()
    waitFor({ server.separateInputPeerCount == 1 && client.separateInputPeerCount == 1 })
    try Check.that(server.separateInputPeerCount == 1, "clipboard stall test establishes authenticated input")
    server.onPeerDetails = { peers in if peers.first?.inputReady != true { lostInput = true } }
    worker.suspend()
    board.clearContents(); board.setString("delayed provider", forType: .string)
    let start = ProcessInfo.processInfo.systemUptime
    sync.poll()
    let callMS = (ProcessInfo.processInfo.systemUptime - start) * 1000
    RunLoop.main.run(until: Date().addingTimeInterval(4.2))
    worker.resume()
    try waitForClipboardIdle([sync])
    try Check.that(callMS < 100 && sampleCount >= 3 && !lostInput && server.separateInputPeerCount == 1,
                   "clipboard work delayed beyond probe timeout cannot starve TCP input or cause reconnect")
    print("METRIC: clipboard_worker held_ms=4200 poll_return_ms=\(callMS) input_samples=\(sampleCount) lost_input=\(lostInput)")
}

// Models blocking pasteboard IPC itself, rather than merely suspending a queue.
private final class BlockingClipboardAccess: ClipboardAccess {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var hold: String?
    private var waiting = false
    private var mainAccess = false
    private var operations = 0
    private var count = 0
    private var payload: ClipPayload?
    var blocked: Bool { lock.lock(); defer { lock.unlock() }; return waiting }
    var accessedOnMain: Bool { lock.lock(); defer { lock.unlock() }; return mainAccess }
    var operationCount: Int { lock.lock(); defer { lock.unlock() }; return operations }
    func holdNext(_ operation: String) { lock.lock(); hold = operation; lock.unlock() }
    func unblock() { release.signal() }
    private func before(_ operation: String) {
        lock.lock()
        operations += 1; mainAccess = mainAccess || Thread.isMainThread
        let block = hold == operation
        if block { hold = nil; waiting = true }
        lock.unlock()
        if block {
            _ = release.wait(timeout: .now() + 8)
            lock.lock(); waiting = false; lock.unlock()
        }
    }
    var changeCount: Int { before("count"); lock.lock(); defer { lock.unlock() }; return count }
    func read(allowRemote: Bool) throws -> ClipPayload? { before("read"); lock.lock(); defer { lock.unlock() }; return payload }
    func commit(_ prepared: ClipboardCodec.Prepared, id: UUID, preventAppleRelay: Bool) throws {
        before("write"); lock.lock(); count += 1; payload = nil; lock.unlock()
    }
}

func clipboardIPCIsolationTests() throws {
    let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
    let io = BlockingClipboardAccess()
    let sync = ClipboardSync(board: board, device: "local", backgroundIO: true, backgroundAccess: { io })
    sync.connected = true; try waitForClipboardIdle([sync]); defer { sync.stop(); waitFor({ sync.isIdle }, seconds: 10) }
    let code = try PairCode.create(), local = UUID().uuidString, remote = UUID().uuidString
    let server = try LocalTransport(code: code, device: local, name: "IPC test receiver", discovery: false)
    let client = try LocalTransport(code: code, device: remote, name: "IPC test sender", discovery: false)
    defer { server.stop(); client.stop() }
    server.onListening = { client.connectLoopback(port: $0, expected: local) }
    var samples = 0, lostInput = false
    server.onMetrics = { _, _ in samples += 1 }
    server.start(); client.start()
    waitFor({ server.separateInputPeerCount == 1 && client.separateInputPeerCount == 1 })
    try Check.that(server.separateInputPeerCount == 1, "blocking clipboard IPC test establishes independent input channel")
    server.onPeerDetails = { if $0.first?.inputReady != true { lostInput = true } }
    for operation in ["count", "write"] {
        io.holdNext(operation)
        let before = samples, calls = io.operationCount, start = ProcessInfo.processInfo.systemUptime
        if operation == "count" { sync.poll() }
        else {
            _ = sync.receive(ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: ClipPayload(type: "public.utf8-plain-text", data: Data("IPC test".utf8))))
        }
        let callMS = (ProcessInfo.processInfo.systemUptime - start) * 1000
        waitFor({ io.blocked })
        try Check.that(io.blocked && callMS < 100, "blocking \(operation) IPC starts on worker without blocking caller")
        for _ in 0..<100 { sync.poll() }
        RunLoop.main.run(until: Date().addingTimeInterval(4.2))
        io.unblock(); try waitForClipboardIdle([sync])
        try Check.that(samples - before >= 3 && !lostInput && server.separateInputPeerCount == 1,
                       "real TCP input survives \(operation) IPC blocked longer than probe deadline")
        try Check.that(io.operationCount - calls < 15, "repeated polls stay bounded while \(operation) IPC is blocked")
        print("METRIC: clipboard_ipc operation=\(operation) held_ms=4200 call_ms=\(callMS) probe_replies=\(samples - before)")
    }
    io.holdNext("count"); sync.baseline(); waitFor({ io.blocked })
    var activity = ""; sync.onActivity = { activity = $0 }
    _ = sync.receive(ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: ClipPayload(type: "public.utf8-plain-text", data: Data("after baseline".utf8))))
    io.unblock(); try waitForClipboardIdle([sync])
    try Check.that(activity.contains("Received"), "receive during asynchronous baseline is retained until baseline finishes")
    io.holdNext("count"); sync.poll(); waitFor({ io.blocked })
    let start = ProcessInfo.processInfo.systemUptime
    sync.enabled = false; sync.connected = false; sync.stop()
    let stopMS = (ProcessInfo.processInfo.systemUptime - start) * 1000
    io.unblock(); try waitForClipboardIdle([sync])
    try Check.that(stopMS < 100 && !io.accessedOnMain, "pause, disconnect, and stop never wait for pasteboard IPC on main")
    sync.enabled = true; sync.connected = true; try waitForClipboardIdle([sync])
    io.holdNext("count"); sync.baseline(); waitFor({ io.blocked })
    sync.stop(); sync.start(); io.unblock(); try waitForClipboardIdle([sync])
    activity = ""
    _ = sync.receive(ClipMessage(id: UUID(), stamp: ClipStamp(counter: sync.clock + 1, device: "remote"), payload: ClipPayload(type: "public.utf8-plain-text", data: Data("after restart".utf8))))
    waitFor({ activity.contains("Received") })
    try Check.that(activity.contains("Received"), "restart replaces a cancelled pending baseline and resumes incoming clipboard writes")
}

func asynchronousClipboardConvergenceTests() throws {
    let boardA = NSPasteboard.withUniqueName(), boardB = NSPasteboard.withUniqueName()
    defer { boardA.releaseGlobally(); boardB.releaseGlobally() }
    // Two simulated Macs share one process here. Serialize AppKit calls;
    // physical Macs have independent AppKit caches in independent processes.
    let fixtureQueue = DispatchQueue(label: "nearclip.test.two-clipboard-fixtures")
    let a = ClipboardSync(board: boardA, device: "A", backgroundIO: true, workQueue: fixtureQueue)
    let b = ClipboardSync(board: boardB, device: "B", backgroundIO: true, workQueue: fixtureQueue)
    defer { a.stop(); b.stop(); waitFor({ a.isIdle && b.isIdle }, seconds: 10) }
    a.connected = true; b.connected = true
    try waitForClipboardIdle([a, b])
    var forwards = 0
    a.onLocal = { forwards += 1; b.receive($0) }
    b.onLocal = { forwards += 1; a.receive($0) }
    boardA.clearContents(); boardA.setString("copy A", forType: .string)
    boardB.clearContents(); boardB.setString("copy B", forType: .string)
    a.poll(); b.poll()
    try waitForClipboardIdle([a, b])
    let result = boardA.string(forType: .string)
    try Check.that(result == boardB.string(forType: .string) && ["copy A", "copy B"].contains(result ?? ""), "asynchronous simultaneous copies converge without overwriting an unobserved local copy")
    let before = forwards
    for _ in 0..<5 { a.poll(); b.poll(); try waitForClipboardIdle([a, b]) }
    try Check.that(forwards == before && forwards <= 3, "asynchronous remote writes do not create an echo loop")

    // Disconnected or paused ClipboardSync must not spam pasteboard IPC on poll ticks.
    var idleReads = 0
    let countingSync = ClipboardSync(board: boardA, device: "A", backgroundIO: true, backgroundAccess: {
        CountingClipboardAccess { idleReads += 1 }
    })
    countingSync.connected = false
    countingSync.start()
    try waitForClipboardIdle([countingSync])
    let baselineReads = idleReads
    for _ in 0..<5 { countingSync.poll() }
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    try Check.that(idleReads == baselineReads, "disconnected clipboard sync avoids idle pasteboard polling")
    countingSync.stop()

    // Confidential pasteboard marker is skipped across item types.
    boardA.clearContents()
    boardA.setString("secret", forType: .string)
    boardA.setData(Data(), forType: .init("org.nspasteboard.ConfidentialType"))
    try Check.that(try ClipboardCodec.read(boardA) == nil, "confidential pasteboard marker is excluded")

    // Small PNGs still include TIFF for native editors; large PNGs (>4 MP) skip uncompressed TIFF.
    let smallPNG = makeSolidPNG(width: 16, height: 16)
    let smallPrepared = try ClipboardCodec.prepare(ClipPayload(type: "public.png", data: smallPNG))
    try Check.that(smallPrepared.tiff != nil, "small PNG preserves TIFF compatibility")
    let largePNG = makeSolidPNG(width: 2500, height: 2000)
    let largePrepared = try ClipboardCodec.prepare(ClipPayload(type: "public.png", data: largePNG))
    try Check.that(largePrepared.tiff == nil, "large PNG (>4 MP) skips uncompressed TIFF to avoid memory spike")
}

private struct CountingClipboardAccess: ClipboardAccess {
    let onCount: () -> Void
    var changeCount: Int { onCount(); return 1 }
    func read(allowRemote: Bool) throws -> ClipPayload? { nil }
    func commit(_ prepared: ClipboardCodec.Prepared, id: UUID, preventAppleRelay: Bool) throws {}
}

private func makeSolidPNG(width: Int, height: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    return rep.representation(using: .png, properties: [:])!
}
