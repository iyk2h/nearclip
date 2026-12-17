import Foundation
import CryptoKit
import CoreGraphics
import Network

func connectionHealthTests() throws {
    let a = AppVersion(version: "0.4.3", build: 17), old = AppVersion(version: "0.4.3", build: 16)
    try Check.that(old < a && a < AppVersion(version: "0.4.10", build: 1), "version ordering compares numeric versions before build numbers")
    try Check.that(AppVersion.releaseTag("v0.4.3-build18") == AppVersion(version: "0.4.3", build: 18), "release tag carries an explicit same-version build")
    try Check.that(AppVersion.releaseTag("v0.4.3-buildx") == nil && AppVersion.releaseTag("v0.4.3-beta") == nil, "unrecognized release tags cannot offer an update")
    try Check.that(AppVersion(version: "0.4.3\nspoof", build: 1).components == nil && AppVersion(version: "0.4.3", build: -1).components == nil, "peer versions reject control characters and negative builds")
    try Check.that(a.peerNotice(nil).contains("unavailable") && a.peerNotice(old).contains("Different builds") && a.peerNotice(a).contains("Builds match"), "unknown, mismatched, and matched peer versions are distinct")
    let secret = try PairCode.key(PairCode.create()), h1 = Hello.make(device: UUID().uuidString, name: "A"), h2 = Hello.make(device: UUID().uuidString, name: "B")
    let tx = try SessionCipher(secret: secret, local: h1, remote: h2), rx = try SessionCipher(secret: secret, local: h2, remote: h1)
    try Check.that(try rx.open(tx.seal(kind: "ready", app: a)).app == a, "version metadata is inside the authenticated envelope")
    let report = PeerLink.InputClosureReport(reason: .idleTimeout, idleMS: 3200, loopDelayMS: 1700)
    let reportData = try JSONEncoder().encode(report)
    try Check.that(try PeerLink.InputClosureReport.decode(reportData, negotiated: true, inputOnly: false) == report, "peer close diagnostic preserves bounded reason and timing")
    try Check.rejects("close diagnostics require capability negotiation") { _ = try PeerLink.InputClosureReport.decode(reportData, negotiated: false, inputOnly: false) }
    try Check.rejects("close diagnostics cannot enter the input socket") { _ = try PeerLink.InputClosureReport.decode(reportData, negotiated: true, inputOnly: true) }
    for invalid in [Data(repeating: 32, count: 513), Data(#"{"reason":"forged","idleMS":0,"loopDelayMS":0}"#.utf8), Data(#"{"reason":"idleTimeout","idleMS":-1,"loopDelayMS":0}"#.utf8)] {
        try Check.rejects("close diagnostics reject oversized, unknown, or negative fields") { _ = try PeerLink.InputClosureReport.decode(invalid, negotiated: true, inputOnly: false) }
    }
    var m = InputMeasurements()
    func probe(_ now: Double, last: Double = 0, delay: Double = 0) throws -> UUID {
        guard case .send(let id) = m.nextProbe(now: now, lastAuthenticated: last, schedulerDelay: delay) else {
            throw ClipError.invalid("Expected a latency probe")
        }
        return id
    }
    let first = try probe(10)
    try Check.that(!m.receive(UUID(), now: 10.1), "unmatched latency replies cannot create a sample")
    try Check.that(m.receive(first, now: 10.01) && !m.receive(first, now: 10.02), "latency replies are accepted once")
    try Check.that(abs((m.snapshot?.rttMS ?? 0) - 10) < 0.001, "RTT uses local monotonic elapsed time")
    m.queueWait(4); m.queueWait(.nan)
    for n in 0..<70 { let time = Double(n + 20); let id = try probe(time); _ = m.receive(id, now: time + 0.02) }
    try Check.that(m.snapshot?.samples == 60 && abs((m.snapshot?.p95MS ?? 0) - 20) < 0.001 && m.snapshot?.queueMaxMS == 4, "metrics windows are bounded and invalid queue samples are ignored")

    let delayed = try probe(100)
    try Check.that(m.nextProbe(now: 102, lastAuthenticated: 100, schedulerDelay: 0) == .wait, "a pending measurement does not queue extra probes")
    let confirmation = try probe(103)
    try Check.that(m.nextProbe(now: 110, lastAuthenticated: 100, schedulerDelay: 0) == .wait, "a delayed peer keeps its input channel during confirmation")
    try Check.that(m.receive(delayed, now: 111) && m.snapshot?.rttMS == 11000 && !m.receive(confirmation, now: 111.1), "the original reply is still accepted after an eleven-second stall")
    _ = try probe(120)
    let second = try probe(123)
    try Check.that(m.receive(second, now: 124), "a reply to the confirmation also establishes liveness")
    _ = try probe(130); _ = try probe(133)
    _ = try probe(145, last: 144)
    try Check.that(!m.receive(second, now: 146), "authenticated traffic prevents reconnect while stale replies cannot satisfy a fresh probe")
    _ = try probe(148); _ = try probe(170, last: 144, delay: 16)
    _ = try probe(173)
    try Check.that(m.nextProbe(now: 185, lastAuthenticated: 144, schedulerDelay: 0) == .reconnect, "a local scheduler stall gets another check and a persistently silent peer still reconnects")
}

func updateReleaseTests() throws {
    var gate = IdleUpdateGate(now: 100)
    let peer = UUID(), other = UUID()
    try Check.that(!gate.locallyReady(now: 399, idleSeconds: 600, busy: false), "a disconnection starts a fresh local idle interval")
    try Check.that(!gate.locallyReady(now: 400, idleSeconds: 299, busy: false) && !gate.locallyReady(now: 400, idleSeconds: 301, busy: true), "local activity or a transfer defers a staged update")
    try Check.that(gate.locallyReady(now: 400, idleSeconds: 300, busy: false) && gate.peerAllowsRestart(nil, count: 0, now: 400), "a standalone idle Mac can install without a peer")
    let query = gate.request(peer: peer, now: 400)
    let frame = try FeaturePacket(idleUpdate: query).encoded()
    let decoded = try FeaturePacket.decode(frame)
    try Check.that(decoded.idleUpdate?.id == query.id && decoded.idleUpdate?.idle == nil && !decoded.usesInputChannel && decoded.feature == SharingFeature.idleUpdate, "idle queries are negotiated on the authenticated bulk channel")
    try Check.rejects("idle messages cannot carry an input command") { try FeaturePacket(mouse: MousePacket(kind: .availability, enabled: true), idleUpdate: query).validate() }
    let yes = IdleUpdateQuery(id: query.id, idle: true)
    try Check.that(!gate.receive(yes, peer: other, now: 401) && !gate.peerAllowsRestart(peer, count: 1, now: 401), "a different connection cannot grant a restart")
    try Check.that(gate.receive(yes, peer: peer, now: 401) && gate.peerAllowsRestart(peer, count: 1, now: 401), "a fresh matching reply permits one connected idle peer")
    try Check.that(!gate.receive(yes, peer: peer, now: 402) && !gate.peerAllowsRestart(peer, count: 2, now: 402) && !gate.peerAllowsRestart(peer, count: 1, now: 404), "replayed or stale replies and multiple connected peers cannot authorize a restart")
    let finalQuery = gate.request(peer: peer, now: 405)
    try Check.that(!gate.receive(IdleUpdateQuery(id: finalQuery.id, idle: false), peer: peer, now: 406) && !gate.peerAllowsRestart(peer, count: 1, now: 406), "activity just before application termination cancels the earlier grant")
    try Check.that(!gate.locallyReady(now: 406, idleSeconds: 0, busy: false), "new local input also vetoes an approved restart")
    func release(_ tag: String, draft: Bool = false, beta: Bool = false, host: String = "github.com") -> [String: Any] {
        ["tag_name": tag, "html_url": "https://\(host)/iyk2h/nearclip-releases/releases/tag/\(tag)", "draft": draft, "prerelease": beta,
         "assets": [["name": "NearClip-0.4.4-macOS.dmg", "browser_download_url": "https://github.com/iyk2h/nearclip-releases/releases/download/\(tag)/NearClip-0.4.4-macOS.dmg"]]]
    }
    let data = try JSONSerialization.data(withJSONObject: [release("v0.4.4", beta: true), release("v0.4.3"), release("v9.0.0", draft: true), release("v8.0.0", host: "evil.example")])
    try Check.that(try PublicRelease.newest(data, includeBeta: true)?.tag_name == "v0.4.4", "update selection excludes drafts and untrusted release links")
    try Check.that(try PublicRelease.newest(data, includeBeta: false)?.tag_name == "v0.4.3", "stable channel excludes prereleases")
    try Check.that(try PublicRelease.newest(Data("[]".utf8), includeBeta: true) == nil, "empty release feed is not an available update")
    for raw in ["http://github.com/iyk2h/nearclip-releases/releases/download/v1/x.dmg", "https://github.com.evil.example/iyk2h/nearclip-releases/releases/download/v1/x.dmg", "https://user@github.com/iyk2h/nearclip-releases/releases/download/v1/x.dmg", "https://github.com/other/nearclip-releases/releases/download/v1/x.dmg", "https://github.com/iyk2h/nearclip-releases/releases/download/v1/x.dmg?redirect=bad"] {
        try Check.that(!PublicRelease.trustedURL(URL(string: raw)!, download: true), "download links must remain in the official HTTPS repository")
    }
    let latest = try PublicRelease.newest(try JSONSerialization.data(withJSONObject: [release("v0.4.2", beta: true)]), includeBeta: true)!
    try Check.that(!(AppVersion(version: "0.4.3", build: 17) < latest.version!), "older public releases are never offered as an upgrade")
    try Check.rejects("oversized update feeds fail closed") { _ = try PublicRelease.newest(Data(repeating: 32, count: 2 * 1024 * 1024 + 1), includeBeta: true) }
}

// Run the other main loop in a child so only one side stops answering TCP probes.
func runLatencyTestPeer(port: UInt16, code: String, expected: String) throws {
    let transport = try LocalTransport(code: code, device: UUID().uuidString, name: "Latency fixture", discovery: false)
    defer { transport.stop() }
    transport.start()
    transport.connectLoopback(port: NWEndpoint.Port(rawValue: port)!, expected: expected)
    RunLoop.main.run(until: Date().addingTimeInterval(35))
}

func delayedPeerNetworkTest() throws {
    let code = try PairCode.create(), device = UUID().uuidString
    let server = try LocalTransport(code: code, device: device, name: "Latency test", discovery: false)
    var port: NWEndpoint.Port?, session: UUID?, samples = 0
    server.onListening = { port = $0 }
    server.onPeerDetails = { session = $0.first?.inputSession }
    server.onMetrics = { _, _ in samples += 1 }
    server.start()
    defer { server.stop() }
    waitFor { port != nil }
    guard let port else { throw ClipError.invalid("No loopback listener") }
    let child = Process()
    guard let executable = Bundle.main.executableURL else { throw ClipError.invalid("Test executable not found") }
    child.executableURL = executable.standardizedFileURL
    child.arguments = ["--latency-peer", String(port.rawValue), code, device]
    try child.run()
    var suspended = false
    defer {
        if suspended { _ = child.resume() }
        if child.isRunning { child.terminate(); child.waitUntilExit() }
    }
    waitFor({ session != nil && samples > 0 }, seconds: 8)
    guard let original = session, samples > 0, child.suspend() else { throw ClipError.invalid("Latency peer did not start") }
    suspended = true
    RunLoop.main.run(until: Date().addingTimeInterval(7))
    try Check.that(session == original, "seven seconds of remote silence keep the authenticated TCP input socket")
    guard child.resume() else { throw ClipError.invalid("Latency peer did not resume") }
    suspended = false
    let before = samples
    waitFor { samples > before }
    try Check.that(samples > before && session == original, "the same input session receives fresh measurements after the peer resumes")
}

func inputRecoveryNetworkTests() throws {
    let folder = try testFolder(); defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("bulk"), target = folder.appendingPathComponent("received")
    let bytes = Data(repeating: 91, count: 8 * 1024 * 1024 + 3); try bytes.write(to: source)
    let code = try PairCode.create(), secret = try PairCode.key(code), local = UUID().uuidString, other = UUID().uuidString
    let server = try LocalTransport(code: code, device: local, name: "Recovery A", discovery: false)
    var client: PeerLink?, detail: ConnectedPeer?, health: InputHealth?
    let sender = FileTransfer(), receiver = FileTransfer()
    defer { sender.stop(); receiver.stop(); client?.close(); server.stop() }
    var interrupted = false, done = false, clipArrived = false, clipboardDuringRecovery = false, dataDisconnected = false, recoveryClipSent = false
    server.onListening = { port in
        client = PeerLink(connection: NWConnection(host: "127.0.0.1", port: port, using: LocalTransport.parameters()), secret: secret, device: other, name: "Recovery B")
        client?.onFeature = { _, packet in if let file = packet.file { sender.receive(file, from: local) } }
        client?.onMetrics = { _, value in health = value }
        client?.start()
    }
    server.onPeerDetails = { peers in
        detail = peers.first
        if interrupted && peers.isEmpty { dataDisconnected = true }
        // The two sockets deliver callbacks independently. Send only after the
        // receiver has observed the input outage, rather than racing its EOF.
        if interrupted, let detail, !detail.inputReady, !recoveryClipSent {
            recoveryClipSent = true
            client?.send(ClipMessage(id: UUID(), stamp: ClipStamp(counter: 1, device: other), payload: ClipPayload(type: "public.utf8-plain-text", data: Data("during recovery".utf8))))
        }
    }
    sender.send = { _, packet, reply in client?.sendFeature(FeaturePacket(file: packet), completion: reply) }
    receiver.send = { peer, packet, reply in server.sendFeature(FeaturePacket(file: packet), to: peer, completion: reply) }
    receiver.onOffer = { _, offer in receiver.accept(id: offer.id, destination: target) }
    sender.onComplete = { _ in done = true }
    server.onClip = { _ in clipArrived = true; clipboardDuringRecovery = !serverHasInput() }
    func serverHasInput() -> Bool { detail?.inputReady == true }
    server.onFeature = { peer, packet in
        if let file = packet.file {
            if file.kind == .chunk && !interrupted {
                interrupted = true; client?.inputLink?.close()
            }
            receiver.receive(file, from: peer)
        }
    }
    server.start(); waitFor({ client?.hasSeparateInput == true && detail?.inputReady == true })
    let parentID = detail?.connection, inputID = client?.inputLink?.id
    try Check.that(client?.hasSeparateInput == true && detail?.appVersion == AppVersion.current, "recovery peers authenticate version metadata and input socket")
    try sender.offer(url: source, to: local)
    waitFor({ done && clipArrived && client?.hasSeparateInput == true && client?.inputLink?.id != inputID && serverHasInput() }, seconds: 15)
    try Check.that(done && (try Data(contentsOf: target)) == bytes, "8 MiB file completes with verified content despite input socket loss")
    try Check.that(clipArrived && clipboardDuringRecovery && !dataDisconnected && detail?.connection == parentID, "clipboard continues during input recovery without parent disconnect")
    try Check.that(client?.inputLink?.id != inputID && client?.hasSeparateInput == true && serverHasInput(), "both peers reauthenticate a fresh input channel on the same parent")
    waitFor({ client?.lastPeerInputClosure != nil })
    try Check.that(client?.lastPeerInputClosure?.reason == .peerClosed && client?.ready == true, "authenticated parent delivers peer input-close diagnostics while bulk remains connected")
    var inputArrived = false
    server.onFeature = { _, packet in inputArrived = packet.mouse?.kind == .availability }
    client?.sendFeature(FeaturePacket(mouse: MousePacket(kind: .availability, enabled: false))) { _ in }
    waitFor({ inputArrived && health != nil }, seconds: 4)
    try Check.that(inputArrived && health?.samples ?? 0 > 0, "recovered input transports fresh packets and authenticated RTT probes")
    for cycle in 1...5 {
        let previousInput = client?.inputLink?.id
        client?.inputLink?.close()
        waitFor({ client?.hasSeparateInput == true && client?.inputLink?.id != previousInput && serverHasInput() }, seconds: 5)
        inputArrived = false
        client?.sendFeature(FeaturePacket(mouse: MousePacket(kind: .availability, enabled: false))) { _ in }
        waitFor({ inputArrived })
        try Check.that(inputArrived && detail?.connection == parentID && !dataDisconnected,
            "recovery cycle \(cycle) delivers fresh input without replacing the clipboard/file session")
    }
    client?.inputLink?.close(); client?.close(); server.stop()
    RunLoop.main.run(until: Date().addingTimeInterval(0.7))
    try Check.that(client?.inputLink == nil && client?.closed == true && server.peerCount == 0, "shutdown cancels a pending input reconnect")
}

func recoveryWakeTests() throws {
    try Check.that(NetworkNotice.classify(.dns(-65570)) == .localNetworkDenied, "Bonjour policy denial requests local network permission")
    try Check.that(NetworkNotice.classify(.posix(.ENETDOWN)) == .unavailable, "offline network is not reported as a privacy denial")
    try Check.that(NetworkNotice.classify(.posix(.ECONNREFUSED)) == .recovering, "unreachable peer does not claim the app is off or permission denied")
    try Check.that(NetworkNotice.classify(.dns(-65555)) == .recovering, "generic DNS authorization error does not misidentify privacy settings")
    try Check.that(NearbyPairing.failureMessage(.posix(.ETIMEDOUT)) == NetworkNotice.recovering.message, "pairing timeout uses the same factual recovery guidance")
    let code = try PairCode.create()
    try refusedRouteRecovery(code: code)
    try oneWayDiscoveryRecovery(code: code)
    try legacyInboundRecovery(code: code)
    let server = try LocalTransport(code: code, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Wake server", discovery: false)
    let client = try LocalTransport(code: code, device: "00000000-0000-0000-0000-000000000001", name: "Wake client", discovery: false)
    defer { server.stop(); client.stop() }
    var port: UInt16?, connection: UUID?, note: String?
    server.onListening = { port = $0.rawValue }
    client.onPeerDetails = { connection = $0.first?.connection }
    client.onStatus = { note = $0 }
    server.start(); waitFor({ port != nil })
    guard let port else { throw ClipError.invalid("Wake listener unavailable") }
    client.setDirectPeer(DirectPeer(host: "127.0.0.1", port: port, device: server.device))
    client.start(); waitFor({ connection != nil }, seconds: 2)
    try Check.that(connection != nil, "startup immediately dials a saved peer without the four-second retry tick")
    let original = connection
    client.networkPathChanged(available: false)
    client.networkPathChanged(available: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    client.reconnectNow(refreshDiscovery: true)
    try Check.that(connection == original && note == nil, "path changes and manual retry preserve a healthy authenticated connection and clear warnings")
    server.stop(); waitFor({ client.peerCount == 0 })
    client.networkPathChanged(available: false)
    try Check.that(note == NetworkNotice.unavailable.message, "disconnected client explains offline state without a permission prompt")
    server.start(); client.networkPathChanged(available: true)
    waitFor({ client.peerCount == 1 }, seconds: 2)
    try Check.that(client.peerCount == 1 && connection != original && note == nil, "network restoration reconnects and authenticates before the periodic retry")
    for cycle in 1...3 {
        let prior = connection
        server.stop(); waitFor({ client.peerCount == 0 })
        server.start()
        // No synthetic path notification: peer closure itself schedules recovery.
        waitFor({ client.separateInputPeerCount == 1 }, seconds: 3)
        try Check.that(client.separateInputPeerCount == 1 && connection != prior,
                       "peer restart \(cycle) recovers input without waiting for a network-path notification")
    }
    client.networkPathChanged(available: true); client.stop()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    client.networkPathChanged(available: true); client.reconnectNow()
    try Check.that(client.peerCount == 0, "stop cancels queued path recovery and ignores later wake events")
}

// The saved address can actively refuse TCP during startup or a peer restart.
// It must release its connection slot before the 12-second handshake deadline.
private func refusedRouteRecovery(code: String) throws {
    let server = try LocalTransport(code: code, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Starting", discovery: false)
    let client = try LocalTransport(code: code, device: "00000000-0000-0000-0000-000000000001", name: "Retry", discovery: false)
    defer { client.stop(); server.stop() }
    var port: UInt16?, refused = false
    server.onListening = { port = $0.rawValue }
    server.start()
    waitFor { port != nil }
    guard let port else { throw ClipError.invalid("Unavailable retry test port") }
    server.stop()
    client.onStatus = { if $0 == NetworkNotice.refused.message { refused = true } }
    client.setDirectPeer(DirectPeer(host: "127.0.0.1", port: port, device: server.device))
    client.start()
    waitFor({ refused }, seconds: 3)
    try Check.that(refused && client.peerCount == 0, "a refused saved address reports a transport error before authentication")
    server.start()
    waitFor({ client.separateInputPeerCount == 1 && server.separateInputPeerCount == 1 }, seconds: 5)
    try Check.that(client.separateInputPeerCount == 1 && server.separateInputPeerCount == 1,
                   "a refused connection retries and restores input without waiting for handshake timeout")
}

// The saved destination refuses the preferred dialer. Only the other Mac
// sees a valid service. Neither process gets a path change or a manual retry.
private func oneWayDiscoveryRecovery(code: String) throws {
    let primary = try LocalTransport(code: code, device: "00000000-0000-0000-0000-000000000001", name: "Primary", discovery: false)
    let secondary = try LocalTransport(code: code, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Secondary", discovery: false)
    defer { primary.stop(); secondary.stop() }
    var primaryPort: NWEndpoint.Port?, secondaryPort: NWEndpoint.Port?
    var verified: [DirectPeer] = []
    primary.onVerifiedRoute = { verified.append($0) }
    primary.onListening = { primaryPort = $0 }
    secondary.onListening = { secondaryPort = $0 }
    primary.start(); secondary.start()
    waitFor { primaryPort != nil && secondaryPort != nil }
    guard let primaryPort, let secondaryPort else { throw ClipError.invalid("No test listeners") }
    let stale = try NWListener(using: LocalTransport.parameters(), on: .any)
    stale.newConnectionHandler = { $0.cancel() }
    stale.start(queue: .main)
    waitFor { stale.port != nil }
    guard let oldPort = stale.port else { throw ClipError.invalid("No old port") }
    stale.cancel()
    primary.setDirectPeer(DirectPeer(host: "127.0.0.1", port: oldPort.rawValue, device: secondary.device))
    primary.reconnectNow()
    let started = ProcessInfo.processInfo.systemUptime
    secondary.discovered(["only-on-secondary": (.hostPort(host: "127.0.0.1", port: primaryPort), primary.device)])
    try Check.that(verified.isEmpty, "an unverified discovery result cannot replace the saved route")
    waitFor({ secondary.separateInputPeerCount == 1 && primary.separateInputPeerCount == 1 }, seconds: 7)
    try Check.that(secondary.separateInputPeerCount == 1 && primary.separateInputPeerCount == 1,
                   "one-sided discovery restores input even when only the secondary Mac can dial")
    try Check.that(ProcessInfo.processInfo.systemUptime - started < 3,
                   "live discovery skips the 4.5 second saved-address fallback")
    print("MEASURE: one-sided discovery \(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)) ms on local TCP")
    try Check.that(verified.count == 1 && verified.first?.port == secondaryPort.rawValue && verified.first?.device == secondary.device,
                   "an incoming parent learns the authenticated listening port, never the ephemeral source port")
    secondary.stop()
    waitFor { primary.peerCount == 0 }
    let retryStarted = ProcessInfo.processInfo.systemUptime
    secondary.start() // No discovery result or saved address on this side.
    waitFor({ primary.separateInputPeerCount == 1 && secondary.separateInputPeerCount == 1 }, seconds: 3)
    try Check.that(primary.separateInputPeerCount == 1 && secondary.separateInputPeerCount == 1 && verified.count == 1,
                   "the learned port reconnects without discovery or a new pairing")
    print("MEASURE: learned route \(Int((ProcessInfo.processInfo.systemUptime - retryStarted) * 1000)) ms on local TCP")
}

private func legacyInboundRecovery(code: String) throws {
    let id = "00000000-0000-0000-0000-000000000001"
    let host = try LocalTransport(code: code, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Receiving", discovery: false)
    var port: NWEndpoint.Port?, learned: DirectPeer?
    host.onListening = { port = $0 }
    host.onVerifiedRoute = { learned = $0 }
    host.start()
    defer { host.stop() }
    waitFor { port != nil }
    guard let port else { throw ClipError.invalid("No legacy listener") }
    // Simulate build 80. It offers an input port but has no syncPortProvider.
    host.setDirectPeer(DirectPeer(host: "127.0.0.1", port: port.rawValue, device: id))
    let client = PeerLink(connection: NWConnection(host: "127.0.0.1", port: port, using: LocalTransport.parameters()),
                          secret: try PairCode.key(code), device: id, name: "Older Mac", expectedDevice: host.device)
    defer { client.close() }
    client.start()
    waitFor { client.hasSeparateInput && host.separateInputPeerCount == 1 }
    try Check.that(client.hasSeparateInput && host.separateInputPeerCount == 1 && learned == nil,
                   "older inbound peers can share input without changing the saved port")
}

func staleRouteTests() throws {
    let code = try PairCode.create()
    let client = try LocalTransport(code: code, device: "00000000-0000-0000-0000-000000000001", name: "Route client", discovery: false)
    let server = try LocalTransport(code: code, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Route server", discovery: false)
    // The old address accepts TCP but never authenticates, like a stale route
    // pointing at a different service. A live discovery result must win promptly.
    let stalled = try NWListener(using: LocalTransport.parameters(), on: .any)
    var held: [NWConnection] = [], realPort: NWEndpoint.Port?
    stalled.newConnectionHandler = { connection in held.append(connection); connection.start(queue: .main) }
    defer { held.forEach { $0.cancel() }; stalled.cancel(); client.stop(); server.stop() }
    server.onListening = { realPort = $0 }; server.start(); stalled.start(queue: .main)
    waitFor({ realPort != nil && stalled.port != nil })
    guard let realPort, let oldPort = stalled.port else { throw ClipError.invalid("Route fixture unavailable") }
    var learned: DirectPeer?
    client.onVerifiedRoute = { learned = $0 }
    client.setDirectPeer(DirectPeer(host: "127.0.0.1", port: oldPort.rawValue, device: server.device)); client.start()
    waitFor({ !held.isEmpty }, seconds: 2)
    try Check.that(learned == nil, "TCP alone cannot teach the app a new paired address")
    let started = ProcessInfo.processInfo.systemUptime
    client.discovered(["fresh-service": (.hostPort(host: "127.0.0.1", port: realPort), server.device)])
    waitFor({ client.separateInputPeerCount == 1 && server.separateInputPeerCount == 1 }, seconds: 3)
    try Check.that(client.separateInputPeerCount == 1 && server.separateInputPeerCount == 1,
                   "fresh discovery authenticates input despite a stalled saved-address handshake")
    try Check.that(ProcessInfo.processInfo.systemUptime - started < 3, "working route does not wait for the twelve-second handshake deadline")
    try Check.that(learned?.device == server.device && learned?.port == realPort.rawValue,
                   "authenticated discovery replaces the stale direct destination")
    print("MEASURE: stalled-route recovery \(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)) ms on local TCP")
    for _ in 0..<5 { client.discovered(["fresh-service": (.hostPort(host: "127.0.0.1", port: realPort), server.device)]) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.9))
    try Check.that(client.peerCount == 1 && server.peerCount == 1, "repeated discovery retains one authenticated peer")
    client.stop(); server.stop()
    RunLoop.main.run(until: Date().addingTimeInterval(0.9))
    try Check.that(client.peerCount == 0 && server.peerCount == 0, "stop cancels delayed route races and retry attempts")
}

func persistedInputConsentTests() throws {
    let code = try PairCode.create(), id = UUID().uuidString
    let saved = InputConsent(peer: id, group: try PairCode.group(code))
    let restored = try JSONDecoder().decode(InputConsent.self, from: JSONEncoder().encode(saved))
    try Check.that(restored.peer(for: code) == id, "input choice survives serialization for the same pairing")
    try Check.that(restored.peer(for: try PairCode.create()) == nil, "new pairing key rejects the remembered input choice")
    let mouse = MouseSharing(local: UUID().uuidString, native: false)
    var remembered: String? = id
    mouse.onConsentChange = { remembered = $0 }
    mouse.suspend(.screenLock); mouse.restoreConsent(for: id)
    try Check.that(!mouse.enabled && mouse.sharingRequested, "restoring input choice alone never installs capture")
    mouse.setPeer(id, supportsKeyboard: true)
    try Check.that(!mouse.enabled && mouse.sharingRequested, "restored choice remains suspended at a locked launch")
    mouse.resume(.screenLock)
    try Check.that(mouse.enabled && !mouse.remoteEnabled && mouse.mode == .local, "unlock restores same-peer readiness without remote consent or a control session")
    mouse.setPeer(nil)
    try Check.that(remembered == id && !mouse.enabled, "network outage keeps persistent choice without capturing input")
    var advertised: [MousePacket] = []
    mouse.send = { _, packet, done in
        if packet.kind == .availability { advertised.append(packet) }
        done(true)
    }
    mouse.setPeer(id)
    try Check.that(advertised.map(\.enabled) == [true], "reconnect advertises saved readiness without a false off notification")
    let event = CGEvent(source: nil)!
    let token = UUID(), now = Date().addingTimeInterval(2)
    mouse.displays = { [CGRect(x: 0, y: 0, width: 1000, height: 600)] }
    mouse.receive(MousePacket(kind: .availability, enabled: true), from: id)
    mouse.receive(MousePacket(kind: .enter, token: token, side: .left, fraction: 0.5), from: id, now: now)
    var released: Set<Int> = []
    mouse.onRelease = { released = $0 }
    mouse.receive(MousePacket(kind: .input, token: token, action: .down, button: 0), from: id, now: now)
    _ = mouse.handle(.tapDisabledByTimeout, event: event)
    try Check.that(released == [0] && mouse.mode == .local, "capture timeout releases the pressed mouse button and invalidates the control session")
    try Check.that(!mouse.enabled && remembered == id && mouse.sharingRequested && mouse.maintenanceInterval != nil && advertised.last?.offReason == "tapTimeout", "macOS capture timeout keeps same-peer consent and schedules recovery")
    mouse.suspend(.screenLock); mouse.tick()
    try Check.that(!mouse.enabled && mouse.maintenanceInterval == nil, "capture cannot recover through screen lock")
    mouse.resume(.screenLock)
    _ = mouse.handle(.tapDisabledByTimeout, event: event)
    mouse.tick()
    try Check.that(mouse.enabled && mouse.mode == .local && advertised.last?.enabled == true, "a capture timeout restores readiness without restoring remote control")
    _ = mouse.handle(.tapDisabledByUserInput, event: event)
    mouse.tick()
    try Check.that(!mouse.enabled && remembered == nil && mouse.maintenanceInterval == nil, "system-requested stop stays off across retries")
    try mouse.setEnabled(true)
    _ = mouse.handle(.tapDisabledByTimeout, event: event)
    mouse.emergencyStop(); mouse.tick()
    try Check.that(remembered == nil && !mouse.sharingRequested, "emergency stop revokes the persisted choice")
    try mouse.setEnabled(true); mouse.setPeer(UUID().uuidString)
    try Check.that(remembered == nil && !mouse.enabled, "another authenticated device cannot inherit the stored choice")
    mouse.stop()
}

func startupDialElectionTests() throws {
    let code = try PairCode.create()
    let lower = try LocalTransport(code: code, device: "00000000-0000-0000-0000-000000000001", name: "Lower", discovery: false)
    let higher = try LocalTransport(code: code, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Higher", discovery: false)
    defer { lower.stop(); higher.stop() }
    var port: NWEndpoint.Port?
    lower.onListening = { port = $0 }; lower.start(); waitFor({ port != nil })
    guard let port else { throw ClipError.invalid("Election fixture unavailable") }
    higher.setDirectPeer(DirectPeer(host: "127.0.0.1", port: port.rawValue, device: lower.device))
    higher.start()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    try Check.that(higher.peerCount == 0, "secondary dialer gives the preferred peer a startup opportunity")
    waitFor({ higher.separateInputPeerCount == 1 && lower.separateInputPeerCount == 1 }, seconds: 6)
    try Check.that(higher.separateInputPeerCount == 1 && lower.separateInputPeerCount == 1,
                   "secondary direct fallback connects when discovery and primary dialing are unavailable")
    higher.stop(); higher.start(); higher.stop()
    RunLoop.main.run(until: Date().addingTimeInterval(4.7))
    try Check.that(higher.peerCount == 0 && lower.peerCount == 0, "stop cancels the deferred secondary dial")
}

func inputBurstNetworkTests() throws {
    let sample = MousePacket(kind: .input, token: UUID(), action: .move, dx: 0.5, motionSentAt: 1)
    let motionKey = SymmetricKey(size: .bits256)
    let codec = MotionCodec(session: motionKey, sender: "a")
    let sealed = try codec.seal(FeaturePacket(mouse: sample).encoded(), sequence: 1)
    try Check.that(codec.open(sealed)?.1.mouse?.dx == 0.5, "authenticated UDP preserves fractional motion")
    var modified = sealed; modified[20] ^= 1
    try Check.that(codec.open(modified) == nil && MotionCodec(session: motionKey, sender: "b").open(sealed) == nil,
                   "reject tampered and reflected datagrams")
    let click = MousePacket(kind: .input, token: UUID(), action: .down)
    let invalid = try codec.seal(FeaturePacket(mouse: click).encoded(), sequence: 1)
    try Check.that(codec.open(invalid) == nil, "datagrams cannot deliver clicks")
    var order = MotionOrder()
    try Check.that(!order.preview(2) && order.preview(1) && !order.preview(1), "UDP never skips or replays an input")
    try Check.that(!order.nextReliable() && order.nextReliable() && !order.preview(2), "TCP repairs loss and ignores early duplicates")
    try Check.that(PointerPacing.wait(elapsed: 1, period: 1/60) == 0 &&
                   PointerPacing.wait(elapsed: 0.006, period: 1/120) == 0 &&
                   PointerPacing.wait(elapsed: 0.006, period: 1/60) == 0.008, "pacing adapts to refresh and never delays a leading move")

    let code = try PairCode.create(), secret = try PairCode.key(code)
    let local = UUID().uuidString, remote = UUID().uuidString, token = UUID()
    let server = try LocalTransport(code: code, device: local, name: "Burst receiver", discovery: false)
    var echoed: [Data] = []
    var client: PeerLink?, received: [Data] = [], callbacks = 0, failed = 0, clipboardArrived = false
    defer { client?.close(); server.stop() }
    server.onListening = { port in
        client = PeerLink(connection: NWConnection(host: "127.0.0.1", port: port, using: LocalTransport.parameters()),
                          secret: secret, device: remote, name: "Burst sender")
        client?.onFeature = { _, packet in if let data = try? packet.encoded() { echoed.append(data) } }
        client?.start()
    }
    server.onFeature = { _, packet in
        if let data = try? packet.encoded() { received.append(data) }
        server.sendFeature(packet, to: remote)
    }
    server.onClip = { clipboardArrived = $0.payload.data.count == ClipPayload.legacyMaxBytes }
    server.start(); waitFor({ client?.hasSeparateInput == true && server.peerCount == 1 })
    try Check.that(client?.hasSeparateInput == true, "keyboard burst has an authenticated separate input channel")
    let sequence = (0..<4).flatMap { _ in [
        FeaturePacket(mouse: MousePacket(kind: .input, token: token, action: .move, dx: 1)),
        FeaturePacket(keyboard: KeyboardPacket(token: token, action: .modifiers, keyCode: 55, flags: 0x100000)),
        FeaturePacket(keyboard: KeyboardPacket(token: token, action: .down, keyCode: 8, flags: 0x100000)),
        FeaturePacket(keyboard: KeyboardPacket(token: token, action: .down, keyCode: 8, flags: 0x100000, isRepeat: true)),
        FeaturePacket(keyboard: KeyboardPacket(token: token, action: .up, keyCode: 8, flags: 0x100000)),
        FeaturePacket(keyboard: KeyboardPacket(token: token, action: .modifiers, keyCode: 55))
    ] }
    // Bulk encryption and writing must not gate the independently sequenced input window.
    client?.send(ClipMessage(id: UUID(), stamp: ClipStamp(counter: 1, device: remote),
        payload: ClipPayload(type: "public.utf8-plain-text", data: Data(repeating: 65, count: ClipPayload.legacyMaxBytes))))
    let start = ProcessInfo.processInfo.systemUptime
    for packet in sequence { client?.sendFeature(packet) { callbacks += 1; if !$0 { failed += 1 } } }
    client?.tick() // An interleaved keepalive must not race the cipher's sequence.
    waitFor({ received.count == sequence.count && callbacks == sequence.count }, seconds: 3)
    let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
    // Compare decoded packets: JSON object key order is not a wire contract.
    let decoded = try received.map { try FeaturePacket.decode($0) }
    try Check.that(decoded.count == sequence.count && zip(decoded, sequence).allSatisfy {
        $0.keyboard?.action == $1.keyboard?.action && $0.keyboard?.keyCode == $1.keyboard?.keyCode &&
        $0.keyboard?.flags == $1.keyboard?.flags && $0.keyboard?.isRepeat == $1.keyboard?.isRepeat &&
        $0.mouse?.action == $1.mouse?.action
    }, "pipelined mouse, modifiers, repeats, and key releases retain exact order under bulk load")
    try Check.that(callbacks == sequence.count && failed == 0 && client?.hasSeparateInput == true,
                   "every input burst completion succeeds once with an interleaved keepalive")
    print("MEASURE: 24 ordered input frames under 20 MiB clipboard load: \(Int(elapsed)) ms (loopback, not physical Wi-Fi)")
    waitFor({ clipboardArrived }, seconds: 10)
    try Check.that(clipboardArrived, "input burst preserves concurrent large clipboard delivery")
    waitFor({ echoed.count == sequence.count })
    try Check.that(echoed.count == sequence.count, "batched input receive preserves a full-duplex mixed input burst")
    if let input = client?.inputLink {
        print("METRIC: input_receive frames=\(input.inputFramesReceived) callbacks=\(input.inputReadCallbacks); old exact-read path requires two callbacks per frame")
    }
    waitFor { client?.inputLink?.hasMotionUDP == true }
    try Check.that(client?.inputLink?.hasMotionUDP == true, "loopback peers negotiate an authenticated motion path")
    let baseline = echoed.count
    for i in 1...10 {
        var move = sample; move.dx = Double(i)
        client?.sendFeature(FeaturePacket(mouse: move)) { _ in }
    }
    waitFor { echoed.count >= baseline + 10 }
    waitFor { (client?.inputLink?.udpReceived ?? 0) > 0 }
    try Check.that((client?.inputLink?.udpReceived ?? 0) > 0, "authenticated UDP echo arrives over the loopback socket")
    let deltas = try echoed.dropFirst(baseline).map { try FeaturePacket.decode($0).mouse?.dx }
    try Check.that(deltas == (1...10).map { Optional(Double($0)) }, "dual transport delivers movement exactly once and in order")
    // Close while sends are pending: each accepted or rejected submission gets one callback.
    var closeCallbacks = [Int](repeating: 0, count: 40), rejected = 0
    for index in 0..<40 {
        client?.sendFeature(sequence[index % sequence.count]) { success in
            closeCallbacks[index] += 1; if !success { rejected += 1 }
        }
    }
    client?.close()
    waitFor({ closeCallbacks.allSatisfy { $0 == 1 } })
    try Check.that(closeCallbacks.allSatisfy { $0 == 1 } && rejected >= 8,
                   "input window stays bounded and shutdown completes every pending submission exactly once")
}


func delayedInputRouteTests() throws {
    let code = try PairCode.create(), secret = try PairCode.key(code)
    let local = "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", remote = "00000000-0000-0000-0000-000000000001"
    let server = try LocalTransport(code: code, device: local, name: "Delayed route receiver", discovery: false)
    var client: PeerLink?, routeAvailable = false, attempts = 0, delivered = false
    defer { client?.close(); server.stop() }
    server.onListening = { port in
        client = PeerLink(connection: NWConnection(host: "127.0.0.1", port: port, using: LocalTransport.parameters()),
                          secret: secret, device: remote, name: "Delayed route sender")
        client?.inputHostProvider = { attempts += 1; return routeAvailable ? NWEndpoint.Host("127.0.0.1") : nil }
        client?.start()
    }
    server.onFeature = { _, packet in delivered = packet.keyboard?.action == .up }
    server.start(); waitFor({ client?.authenticated == true && attempts > 0 })
    try Check.that(client?.ready == true && client?.hasSeparateInput == false && attempts == 1,
        "bulk authentication can finish while the input route is temporarily unavailable")
    routeAvailable = true
    waitFor({ client?.hasSeparateInput == true && server.separateInputPeerCount == 1 }, seconds: 3)
    try Check.that(attempts >= 2 && client?.hasSeparateInput == true,
        "delayed input route retries automatically without app restart or parent replacement")
    client?.sendFeature(FeaturePacket(keyboard: KeyboardPacket(token: UUID(), action: .up, keyCode: 0))) { _ in }
    waitFor({ delivered })
    try Check.that(delivered, "recovered initial route transports authenticated keyboard frames")
    client?.close(); server.stop()

    routeAvailable = false; attempts = 0
    server.start(); waitFor({ client?.authenticated == true && attempts > 0 })
    client?.close(); server.stop()
    let stoppedAttempts = attempts
    RunLoop.main.run(until: Date().addingTimeInterval(0.65))
    try Check.that(attempts == stoppedAttempts && client?.closed == true,
        "shutdown cancels the initial unresolved-route retry")
}

func inputFramingAndCadenceTests() throws {
    let payloads = [Data([1]), Data(repeating: 2, count: 80), Data(repeating: 3, count: 4096)]
    let wire = try payloads.reduce(into: Data()) { $0.append(try Framing.encode($1)) }
    var batched = InputFrameBuffer()
    try Check.that(try batched.append(wire) == payloads && batched.pendingBytes == 0,
                   "coalesced input frames drain in order in one receive callback")
    for split in [1, 2, 3, 4, 5, 6, 84, 85, 86, 87, wire.count - 1] {
        var parser = InputFrameBuffer()
        let first = try parser.append(Data(wire.prefix(split)))
        let last = try parser.append(Data(wire.dropFirst(split)))
        try Check.that(first + last == payloads && parser.pendingBytes == 0,
                       "fragmented header/body and consecutive frames preserve byte order")
    }
    var bytewise = InputFrameBuffer(), decoded: [Data] = []
    var bounded = true
    for byte in wire {
        decoded += try bytewise.append(Data([byte]))
        bounded = bounded && bytewise.pendingBytes <= InputFrameBuffer.frameLimit + 3
    }
    try Check.that(bounded, "partial input frame remains bounded across every single-byte fragment")
    try Check.that(decoded == payloads, "single-byte TCP delivery reconstructs every input frame")
    for header in [Data([0, 0, 0, 0]), Data([0, 0, 16, 1]), Data([255, 255, 255, 255])] {
        try Check.rejects("input parser rejects zero or oversized lengths before allocating their body") {
            var parser = InputFrameBuffer(); _ = try parser.append(header)
        }
    }
    try Check.rejects("input parser bounds one supplied receive chunk") {
        var parser = InputFrameBuffer(); _ = try parser.append(Data(repeating: 0, count: InputFrameBuffer.chunkLimit + 1))
    }
    var partial = InputFrameBuffer()
    _ = try partial.append(Data([0, 0, 0, 3, 42]))
    try Check.that(partial.pendingBytes == 5, "truncated EOF remains detectable instead of dispatching partial input")

    var steady = MotionCadence(), bursty = MotionCadence()
    for n in 0..<120 {
        let sent = 10000 + Double(n) / 120
        steady.record(sent: sent, arrived: 20000 + Double(n) / 120)
        bursty.record(sent: sent, arrived: 20000 + Double(n / 6) / 20)
    }
    try Check.that(steady.sourceP95 == 8 && steady.arrivalP95 == 8 && steady.excessP95 == 0,
                   "cadence uses clock-independent intervals without mistaking uptime offset for latency")
    try Check.that(bursty.sourceP95 == 8 && bursty.arrivalP95 == 50 && bursty.excessP95 == 42 && bursty.bursts > 0,
                   "same 120Hz input reveals 50ms network batching rather than a slow source device")
    let count = steady.count
    steady.record(sent: 10050, arrived: 20100)
    try Check.that(steady.count == count, "deliberate idle time is excluded from movement cadence")
    steady.record(sent: nil, arrived: 20101)
    steady.record(sent: 10051, arrived: 20102)
    try Check.that(steady.count == count, "legacy peer without timing resets interval comparison")
    for n in 0..<500 { steady.record(sent: 20000 + Double(n) / 120, arrived: 30000 + Double(n) / 120) }
    try Check.that(steady.count == 240, "cadence windows remain bounded during long sessions")
    for n in 0...240 { bursty.record(sent: 30000 + Double(n) / 100, arrived: 40000 + Double(n) / 100) }
    try Check.that(bursty.count == 240 && bursty.sourceP95 == 10 && bursty.arrivalP95 == 10 && bursty.excessP95 == 0,
                   "old bursts age out of all three timing windows together")
    let token = UUID()
    let motion = MousePacket(kind: .input, token: token, action: .move, dx: 3, motionSentAt: 500)
    try Check.that(try FeaturePacket.decode(FeaturePacket(mouse: motion).encoded()).mouse?.motionSentAt == 500,
                   "optional motion timing survives validated wire encoding")
    for packet in [MousePacket(kind: .input, token: token, action: .move, motionSentAt: -1),
                   MousePacket(kind: .input, token: token, action: .move, motionSentAt: .nan),
                   MousePacket(kind: .heartbeat, token: token, motionSentAt: 1)] {
        try Check.rejects("invalid or misplaced motion timing is rejected") { try packet.validate() }
    }
}

// Exercise real sockets without relying on LocalTransport's periodic timer.
func inputHandshakeRecoveryTests() throws {
    let secret = try PairCode.key(PairCode.create())
    let senderID = "00000000-0000-0000-0000-000000000001", receiverID = "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"
    let listener = try NWListener(using: LocalTransport.parameters())
    let blackhole = try NWListener(using: LocalTransport.parameters())
    var server: PeerLink?, client: PeerLink?, held: [NWConnection] = []
    var attempts = 0, clipboardReceived = false
    defer {
        client?.close(); server?.close(); listener.cancel(); blackhole.cancel()
        held.forEach { $0.cancel() }
    }
    blackhole.newConnectionHandler = { connection in held.append(connection); connection.start(queue: .main) }
    blackhole.start(queue: .main)
    listener.newConnectionHandler = { connection in
        server = PeerLink(connection: connection, secret: secret, device: receiverID, name: "Receiver")
        server?.onClip = { _, _ in clipboardReceived = true }
        server?.start()
    }
    listener.start(queue: .main)
    waitFor({
        if case .ready = listener.state, case .ready = blackhole.state { return true }
        return false
    })
    guard let port = listener.port, let stalledPort = blackhole.port else { throw ClipError.invalid("fixture listeners unavailable") }
    client = PeerLink(connection: NWConnection(host: "127.0.0.1", port: port, using: LocalTransport.parameters()), secret: secret, device: senderID, name: "Sender")
    client?.inputHandshakeTimeout = 0.4
    client?.inputConnectionFactory = { host, actualPort in
        attempts += 1
        return NWConnection(host: host, port: attempts == 1 ? stalledPort : actualPort, using: LocalTransport.parameters(interactive: true))
    }
    client?.start()
    waitFor({ client?.inputLink?.handshakeStage == .waitingForHello })
    let parent = client?.id
    client?.send(ClipMessage(id: UUID(), stamp: ClipStamp(counter: 1, device: senderID), payload: ClipPayload(type: "public.utf8-plain-text", data: Data("synthetic stalled input".utf8))))
    waitFor({ clipboardReceived && client?.hasSeparateInput == true && server?.hasSeparateInput == true }, seconds: 4)
    try Check.that(clipboardReceived && attempts == 2 && client?.hasSeparateInput == true && client?.id == parent,
        "silent input handshake times out and redials without a parent tick or clipboard disconnect")
    try Check.that(client?.lastInputClosure?.stage == .waitingForHello && server?.lastPeerInputClosure?.stage == .waitingForHello,
        "authenticated peer diagnostics distinguish a TCP connection from a missing hello")
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    try Check.that(client?.hasSeparateInput == true, "completed handshake cancels its deadline")

    let advertisedPort = server?.inputListener?.port
    server?.inputListener?.stateUpdateHandler?(.ready)
    server?.inputListener?.stateUpdateHandler?(.ready)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    try Check.that(server?.ready == true && client?.ready == true && client?.closed == false,
        "repeated listener-ready notifications never inject plaintext into the authenticated parent")
    server?.inputListener?.cancel()
    client?.inputLink?.close()
    waitFor({ server?.inputListener?.port == advertisedPort && client?.hasSeparateInput == true && server?.hasSeparateInput == true }, seconds: 5)
    try Check.that(server?.inputListener?.port == advertisedPort && client?.hasSeparateInput == true && client?.id == parent,
        "cancelled input listener rebinds its advertised port and recovers without replacing the bulk session")
    var receivedKey = false
    server?.onFeature = { _, packet in receivedKey = packet.keyboard?.keyCode == 9 }
    client?.inputConnectionFactory = { host, _ in
        NWConnection(host: host, port: stalledPort, using: LocalTransport.parameters(interactive: true))
    }
    client?.inputLink?.close()
    waitFor({ client?.inputReady == true && server?.inputReady == true && client?.inputLink == nil && server?.inputLink == nil }, seconds: 6)
    try Check.that(client?.id == parent && client?.inputReady == true && server?.inputReady == true && client?.inputLink == nil,
        "two failed input handshakes restore input on the same authenticated parent")
    client?.sendFeature(FeaturePacket(keyboard: KeyboardPacket(token: UUID(), action: .up, keyCode: 9))) { _ in }
    waitFor({ receivedKey })
    try Check.that(receivedKey, "fallback actually delivers keyboard events on the encrypted connection")
    server?.inputListener?.cancel(); server?.close(); client?.close()
    RunLoop.main.run(until: Date().addingTimeInterval(0.7))
    try Check.that(server?.inputListener == nil && server?.closed == true, "shutdown cancels queued listener recreation")
}

func inputStatusTests() throws {
    func status(_ requested: Bool = true, _ connected: Bool = true, _ ready: Bool = true,
                _ permissions: Bool = true, _ enabled: Bool = true, _ peer: Bool = true, _ paused: Bool = false) -> InputSharingStatus {
        InputSharingStatus.resolve(requested: requested, connected: connected, inputReady: ready,
            permissions: permissions, captureEnabled: enabled, peerEnabled: peer, paused: paused)
    }
    try Check.that(status(false) == .off && status(true, false) == .disconnected, "input status distinguishes explicit off from saved connection waiting")
    try Check.that(status(true, true, false) == .recovering && status(true, true, false, false) == .permission, "input status exposes missing permissions before connection recovery")
    try Check.that(status(true, true, true, true, false) == .suspended && status(true, true, true, true, true, true, true) == .suspended, "input status reports capture and secure-input suspension")
    try Check.that(status(true, true, true, true, true, false) == .peerOff && status() == .ready, "input availability requires consent from both Macs")
    let legacy = Data(#"{"reason":"handshakeTimeout","idleMS":12000,"loopDelayMS":0}"#.utf8)
    try Check.that(try PeerLink.InputClosureReport.decode(legacy, negotiated: true, inputOnly: false).stage == nil, "older diagnostic messages remain compatible without stage metadata")
    let unknown = Data(#"{"reason":"handshakeTimeout","idleMS":12000,"loopDelayMS":0,"stage":"forged"}"#.utf8)
    try Check.rejects("unknown handshake stages fail closed") { _ = try PeerLink.InputClosureReport.decode(unknown, negotiated: true, inputOnly: false) }
}

func windowsInteropHardeningTests() throws {
    try Check.that(PairingLink.normalizeHost("::ffff:192.168.1.10") == "192.168.1.10", "IPv4-mapped IPv6 host normalizes to dotted IPv4")
    try Check.that(PairingLink.normalizeHost("::FFFF:10.0.0.5%en0") == "10.0.0.5", "uppercase IPv4-mapped IPv6 strips zone and prefix")
    try Check.that(PairingLink.normalizeHost("fe80::1%en0") == "fe80::1", "link-local IPv6 strips zone index")
    try Check.that(PairingLink.normalizeHost("192.168.1.10") == "192.168.1.10", "plain IPv4 passes through unchanged")

    // Silent peer that accepts TCP without sending PairingCommit must clear via pre-commit timeout.
    let blackhole = try NWListener(using: LocalTransport.parameters())
    var held: [NWConnection] = []
    defer { blackhole.cancel(); held.forEach { $0.cancel() } }
    blackhole.newConnectionHandler = { c in held.append(c); c.start(queue: .main) }
    blackhole.start(queue: .main)
    waitFor({ if case .ready = blackhole.state { return true }; return false })
    guard let bhPort = blackhole.port else { throw ClipError.invalid("No blackhole port") }
    var closedSucceeded: Bool?
    let pairingLink = PairingLink(
        connection: NWConnection(host: "127.0.0.1", port: bhPort, using: LocalTransport.parameters()),
        device: UUID().uuidString,
        name: "TimeoutCheck"
    )
    pairingLink.preCommitTimeout = 0.2
    pairingLink.onClose = { closedSucceeded = $0 }
    pairingLink.start()
    waitFor({ closedSucceeded != nil }, seconds: 2)
    try Check.that(closedSucceeded == false, "silent peer triggers pre-commit pairing timeout quickly")

    // Rapid restart keeps preferredPort across brief EADDRINUSE before binding.
    let blocker = try NWListener(using: LocalTransport.parameters())
    var blockerPort: NWEndpoint.Port?
    blocker.newConnectionHandler = { $0.cancel() }
    blocker.stateUpdateHandler = { if case .ready = $0 { blockerPort = blocker.port } }
    blocker.start(queue: .main)
    waitFor({ blockerPort != nil })
    guard let preferred = blockerPort else { throw ClipError.invalid("No blocker port") }
    let code = try PairCode.create()
    let t = try LocalTransport(code: code, device: UUID().uuidString, name: "PortReuse", discovery: false, port: preferred.rawValue)
    defer { t.stop(); blocker.cancel() }
    var boundPort: UInt16?
    t.onListening = { boundPort = $0.rawValue }
    t.start()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { blocker.cancel() }
    waitFor({ boundPort != nil }, seconds: 3)
    try Check.that(boundPort == preferred.rawValue, "transport preserves preferred listening port across transient EADDRINUSE")
}

func pfsAndSecurityBoundaryTests() throws {
    let secret = try PairCode.key(PairCode.create())
    let (h1, e1) = Hello.makeWithEphemeral(device: "00000000-0000-0000-0000-000000000001", name: "PFS A")
    let (h2, e2) = Hello.makeWithEphemeral(device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "PFS B")
    let tx = try SessionCipher(secret: secret, local: h1, remote: h2, ephemeralPrivate: e1)
    let rx = try SessionCipher(secret: secret, local: h2, remote: h1, ephemeralPrivate: e2)
    try Check.that(tx.hasForwardSecrecy && rx.hasForwardSecrecy, "ephemeral keys negotiate forward secrecy")
    let sealed = try tx.seal(kind: "ping")
    try Check.that(try rx.open(sealed).kind == "ping", "PFS deterministic counter nonces open cleanly")

    // Different ephemeral keys with identical pairing secret produce distinct session keys.
    let (h2Alt, e2Alt) = Hello.makeWithEphemeral(device: h2.device, name: h2.name)
    let rxAlt = try SessionCipher(secret: secret, local: h2Alt, remote: h1, ephemeralPrivate: e2Alt)
    try Check.rejects("distinct ephemeral keys isolate sessions") { _ = try rxAlt.open(sealed) }

    // Backward compatibility: PFS peer connects seamlessly with a legacy Build 80-92 / Windows peer (no ephemeralKey).
    let pfsKey = try PairCode.key("00112233445566778899AABBCCDDEEFF")
    let pfsHost = try LocalTransport(code: PairCode.format("00112233445566778899AABBCCDDEEFF"), device: "00000000-0000-0000-0000-000000000001", name: "PFS Host", discovery: false)
    var legacyLink: PeerLink?
    var receivedClip = false
    pfsHost.onClip = { if $0.payload.data == Data("hello legacy".utf8) { receivedClip = true } }
    pfsHost.onListening = { port in
        let conn = NWConnection(host: "127.0.0.1", port: port, using: LocalTransport.parameters())
        let link = PeerLink(connection: conn, secret: pfsKey, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Build 80", usePFS: false)
        legacyLink = link
        link.start()
    }
    pfsHost.start()
    defer { legacyLink?.close(); pfsHost.stop() }
    waitFor({ legacyLink?.hasSeparateInput == true && pfsHost.peerCount == 1 })
    try Check.that(legacyLink?.hasForwardSecrecy == false && pfsHost.separateInputPeerCount == 1,
                   "PFS peer preserves full bulk and separate input compatibility with legacy Build 80 peers")
    legacyLink?.send(ClipMessage(id: UUID(), stamp: ClipStamp(counter: 1, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"),
                                 payload: ClipPayload(type: "public.utf8-plain-text", data: Data("hello legacy".utf8))))
    waitFor({ receivedClip })
    try Check.that(receivedClip, "legacy peer sends clipboard to PFS peer seamlessly")

    // Peer UUID pinning rejects an unexpected device using the same pairing code.
    let pinnedKey = try PairCode.key("11112233445566778899AABBCCDDEEFF")
    let pinnedHost = try LocalTransport(code: PairCode.format("11112233445566778899AABBCCDDEEFF"), device: "00000000-0000-0000-0000-000000000001", name: "Pinned Host", discovery: false)
    pinnedHost.expectedPeerDevice = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"
    var rogueLink: PeerLink?
    pinnedHost.onListening = { port in
        let conn = NWConnection(host: "127.0.0.1", port: port, using: LocalTransport.parameters())
        let link = PeerLink(connection: conn, secret: pinnedKey,
                            device: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB", name: "Rogue")
        rogueLink = link
        link.start()
    }
    pinnedHost.start()
    defer { rogueLink?.close(); pinnedHost.stop() }
    waitFor({ rogueLink?.closed == true })
    try Check.that(pinnedHost.peerCount == 0 && rogueLink?.closed == true, "pinned host rejects inbound device UUID mismatch")

    // Unauthenticated inbound TCP connections must not starve outbound dialing.
    let floodCode = PairCode.format("22222233445566778899AABBCCDDEEFF")
    let dialer = try LocalTransport(code: floodCode, device: "00000000-0000-0000-0000-000000000001", name: "Dialer", discovery: false)
    let peerTransport = try LocalTransport(code: floodCode, device: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", name: "Peer", discovery: false)
    var floodSockets: [NWConnection] = []
    var dialerPort: NWEndpoint.Port?
    var peerPort: NWEndpoint.Port?
    dialer.onListening = { dialerPort = $0 }
    peerTransport.onListening = { peerPort = $0 }
    dialer.start(); peerTransport.start()
    defer { floodSockets.forEach { $0.cancel() }; dialer.stop(); peerTransport.stop() }
    waitFor({ dialerPort != nil && peerPort != nil })
    if let dPort = dialerPort {
        for _ in 0..<8 {
            let s = NWConnection(host: "127.0.0.1", port: dPort, using: LocalTransport.parameters())
            floodSockets.append(s)
            s.start(queue: .main)
        }
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    if let pPort = peerPort {
        dialer.connectLoopback(port: pPort, expected: peerTransport.device)
    }
    waitFor({ dialer.peerCount == 1 && peerTransport.peerCount == 1 })
    try Check.that(dialer.peerCount == 1 && peerTransport.peerCount == 1,
                   "unauthenticated inbound sockets do not block outbound authenticated connections")
}
