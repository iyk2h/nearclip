import Foundation
import Network
import CryptoKit
import OSLog

enum NetworkNotice: Equatable {
    case localNetworkDenied, unavailable, recovering, waitingForPeer, refused, verificationFailed
    static func classify(_ error: NWError) -> Self {
        // Bonjour PolicyDenied is the explicit privacy denial (TN3179).
        if case .dns(-65570) = error { return .localNetworkDenied }
        if case .posix(let code) = error, code == .ENETDOWN || code == .ENETUNREACH { return .unavailable }
        return .recovering
    }
    var message: String {
        switch self {
        case .localNetworkDenied: return ui("Allow NearClip in System Settings → Privacy & Security → Local Network.")
        case .unavailable: return ui("Waiting for the network. NearClip reconnects when Wi-Fi or Ethernet is available.")
        case .recovering: return ui("Reconnecting. Check the network on both Macs.")
        case .verificationFailed: return ui("Couldn’t verify the other Mac. Check pairing on both Macs.")
        case .refused: return ui("Connection refused. Retrying…")
        case .waitingForPeer: return ui("Waiting for the other Mac. Open NearClip there and join the same network.")
        }
    }
}

final class PeerLink {
    enum HandshakeStage: String, Codable { case connecting, waitingForHello, authenticating, ready }
    enum CloseReason: String, Codable { case stopped, networkFailure, invalidFrame, peerClosed, handshakeTimeout, idleTimeout, duplicate }
    struct InputClosureReport: Codable, Equatable {
        let reason: CloseReason
        let idleMS: Int
        let loopDelayMS: Int
        var stage: HandshakeStage? = nil
        var networkError: Int? = nil
        static func decode(_ data: Data, negotiated: Bool, inputOnly: Bool) throws -> Self {
            guard negotiated, !inputOnly, data.count <= 512 else { throw ClipError.invalid(ui("Invalid input diagnostic message.")) }
            let report = try JSONDecoder().decode(Self.self, from: data)
            guard (0...86_400_000).contains(report.idleMS), (0...86_400_000).contains(report.loopDelayMS),
                  report.networkError.map({ (-100_000...100_000).contains($0) }) ?? true else {
                throw ClipError.invalid(ui("Input diagnostics out of range."))
            }
            return report
        }
    }
    private(set) var lastCloseReason: CloseReason?
    private(set) var lastPeerInputClosure: InputClosureReport?
    private(set) var handshakeStage: HandshakeStage = .connecting
    private(set) var lastNetworkError: Int?
    private var handshakeDeadline: DispatchWorkItem?
    private var handshakeStarted = false
    private var helloSent = false
    private var listenerRetryWork: DispatchWorkItem?
    private var listenerRetry = 0
    var inputHandshakeTimeout: TimeInterval = 3
    var inputConnectionFactory: ((NWEndpoint.Host, NWEndpoint.Port) -> NWConnection)?
    private var lastAuthenticatedInputAt = ProcessInfo.processInfo.systemUptime
    private var lastProbeAt: TimeInterval?
    private var maxProbeLoopDelayMS = 0
    private let logger = Logger(subsystem: "dev.nearclip.mac", category: "transport")
    private let createdAt = ProcessInfo.processInfo.systemUptime
    var connectingFor: TimeInterval { ProcessInfo.processInfo.systemUptime - createdAt }
    private var peakQueueDepth = 0
    private var maxQueueWaitMS = 0.0
    private var lastSlowQueueLog = -Double.infinity
    private let clipboardEncodingQueue = DispatchQueue(label: "dev.nearclip.clipboard-encoding", qos: .userInitiated)
    private let decodingQueue = DispatchQueue(label: "dev.nearclip.frame-decoding", qos: .userInitiated)
    private var ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey?
    private let usePFS: Bool
    private let pinnedDevice: String?
    private var viabilityWork: DispatchWorkItem?
    private var parentHandshakeDeadline: DispatchWorkItem?
    let id = UUID()
    let connection: NWConnection
    let local: Hello
    let secret: SymmetricKey
    let endpointKey: String?
    let expectedDevice: String?
    private(set) var remote: Hello?
    private(set) var authenticated = false
    private(set) var closed = false
    private var cipher: SessionCipher?
    var hasForwardSecrecy: Bool { cipher?.hasForwardSecrecy == true }
    private var inputFrames = InputFrameBuffer()
    private var motionUDP: MotionDatagram?
    private var motionSequence: UInt64 = 0
    private var motionOrder = MotionOrder()
    private(set) var udpReceived = 0
    private(set) var earlyMoves = 0
    var hasMotionUDP: Bool { motionUDP?.connected == true }
    private(set) var inputReadCallbacks = 0
    private(set) var inputFramesReceived = 0
    private let inputOnly: Bool
    private(set) var inputListener: NWListener?
    private(set) var inputLink: PeerLink?
    private var pendingInputConnection: NWConnection?
    private var inputPort: UInt16?
    private var remoteInputPort: UInt16?
    private var retryInputWork: DispatchWorkItem?
    private var inputRetry = 0
    private var peerHandshakeFailures = 0
    private var failedDials = 0
    var legacyFallback: (() -> Void)?
    private func useParentForInput() {
        guard ready, !closed, features.contains(SharingFeature.inputChannel) else { return }
        features.subtract([SharingFeature.inputChannel, SharingFeature.inputMetrics, SharingFeature.motionUDP])
        retryInputWork?.cancel(); retryInputWork = nil
        listenerRetryWork?.cancel(); listenerRetryWork = nil
        inputListener?.stateUpdateHandler = nil; inputListener?.cancel(); inputListener = nil
        inputLink?.onClose = nil; inputLink?.close(.stopped); inputLink = nil
        logger.notice("input_fallback authenticated_parent=true")
        onInputChange?(self)
    }
    private func failedInputDial() -> Bool {
        guard ready, local.device < (remote?.device ?? "") else { return false }
        failedDials += 1
        guard failedDials >= 2 else { return false }
        guard features.contains(SharingFeature.inlineInput) else { legacyFallback?(); return closed }
        // TCP preserves ordering. Queue the transition before any new input frames.
        enqueue(kind: "inline-input", data: Data()) { [weak self] ok in if !ok { self?.close(.networkFailure) } }
        useParentForInput()
        return true
    }
    private(set) var lastInputClosure: InputClosureReport?
    private var lastFailureFromPeer = false
    private var metricsTimer: Timer?
    private var measurements = InputMeasurements()
    private var lastMetricsLog = -Double.infinity
    private(set) var appVersion: AppVersion?
    var onNetworkError: ((NWError) -> Void)?
    var onInputChange: ((PeerLink) -> Void)?
    var onMetrics: ((PeerLink, InputHealth) -> Void)?
    var canRecoverInput: Bool { features.contains(SharingFeature.inputRecovery) }
    var inputReady: Bool { features.contains(SharingFeature.inputChannel) ? hasSeparateInput : ready }
    private(set) var ready = false
    var hasSeparateInput: Bool { ready && inputLink?.ready == true }
    var inputFailureDescription: String? {
        let report = lastFailureFromPeer ? lastPeerInputClosure : lastInputClosure
        guard !inputReady, let report else { return nil }
        let origin = lastFailureFromPeer ? ui("other Mac") : ui("this Mac")
        let stage: String
        switch report.stage {
        case .connecting: stage = ui("opening network connection")
        case .waitingForHello: stage = ui("waiting for the other Mac")
        case .authenticating: stage = ui("authenticating")
        case .ready: stage = ui("sending input")
        case nil: stage = ui("stage unknown")
        }
        return ui("Last input failure · %1$@ · %2$@ · %3$@", "\(origin)", "\(stage)", "\(report.reason.rawValue)")
    }
    // Older builds only exchange the short-lived input port. The optional
    // parent listener port travels inside the authenticated ready frame.
    private struct InputOffer: Codable { let port: UInt16; let syncPort: UInt16? }
    var syncPortProvider: (() -> UInt16?)?
    private var remoteSyncPort: UInt16?
    var verifiedRoute: DirectPeer? {
        guard !inputOnly, ready, authenticated, let remote,
              case .hostPort(let host, let port) = connection.currentPath?.remoteEndpoint else { return nil }
        // On an inbound connection the source port is ephemeral. Only use the
        // listener advertised by this peer. Never accept a host from the wire.
        let target = expectedDevice == nil ? remoteSyncPort : port.rawValue
        guard let target, target != 0 else { return nil }
        return DirectPeer(host: String(describing: host), port: target, device: remote.device)
    }

    // A new key for each parent handshake, distinct from clipboard keys and
    // bound to both authenticated identities/nonces. Never sent on the wire.
    static func inputKey(secret: SymmetricKey, local: Hello, remote: Hello) throws -> SymmetricKey {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var normalizedLocal = local
        var normalizedRemote = remote
        // Legacy peers omit ephemeralKey; strip it when either side does not negotiate PFS.
        if local.ephemeralKey == nil || remote.ephemeralKey == nil {
            normalizedLocal.ephemeralKey = nil
            normalizedRemote.ephemeralKey = nil
        }
        let transcript = try encoder.encode([normalizedLocal, normalizedRemote].sorted { $0.device < $1.device })
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: transcript,
            info: Data("NearClip authenticated input channel v1".utf8), outputByteCount: 32)
    }
    private let advertisedFeatures: [String]
    private var sending = false
    private var inputFramesInFlight = 0
    private var featureQueue: [(String, Data, (Bool) -> Void, TimeInterval, BulkBlock?)] = []
    private var bulkInFlight = 0
    private var compressionPolicy = FileCompressionPolicy()
    private var readingFrame = false
    private var decodingFrames = 0
    private(set) var features: Set<String> = []
    private(set) var peerOSMajor: Int?
    var onInputBatch: ((Bool) -> Void)?
    var onFeature: ((PeerLink, FeaturePacket) -> Void)?
    private var clipboardFrameInFlight = false
    private let bulkReceiver = BulkReceiver()
    private var supportsBulk: Bool { !inputOnly && features.contains(SharingFeature.bulk) }
    private var clipOffset = 0
    private var lastFrameWasFile = false
    private var incomingClipAt: TimeInterval?
    var transferringClipboard: Bool { preparingClipboard || clipboardFrameInFlight || pendingClip != nil || incomingClipAt != nil }
    private var preparingClipboard = false
    private var pendingClip: ClipMessage?
    private var lastReceived = Date()
    private let created = Date()
    var onReady: ((PeerLink) -> Void)?
    var onClip: ((PeerLink, ClipMessage) -> Void)?
    var onClose: ((PeerLink) -> Void)?
    var clockProvider: (() -> UInt64)?
    // Injectable route lookup permits a delayed Network.framework path in tests.
    var inputHostProvider: (() -> NWEndpoint.Host?)?
    var onClock: ((UInt64) -> Void)?

    init(connection: NWConnection, secret: SymmetricKey, device: String, name: String,
         endpointKey: String? = nil, expectedDevice: String? = nil, pinnedDevice: String? = nil, advertisedFeatures: [String] = SharingFeature.supported, inputOnly: Bool = false, usePFS: Bool = true) {
        self.inputOnly = inputOnly
        self.usePFS = usePFS
        self.pinnedDevice = pinnedDevice
        self.advertisedFeatures = advertisedFeatures
        self.connection = connection; self.secret = secret
        if usePFS {
            let (hello, ephemeral) = Hello.makeWithEphemeral(device: device, name: name)
            self.local = hello
            self.ephemeralPrivate = ephemeral
        } else {
            self.local = Hello.make(device: device, name: name)
            self.ephemeralPrivate = nil
        }
        self.endpointKey = endpointKey; self.expectedDevice = expectedDevice
    }
    func start() {
        if inputOnly {
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.closed, !self.ready else { return }
                self.close(.handshakeTimeout)
            }
            handshakeDeadline = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + inputHandshakeTimeout, execute: timeout)
        } else if expectedDevice == nil {
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.closed, !self.authenticated else { return }
                self.close(.handshakeTimeout)
            }
            parentHandshakeDeadline = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: timeout)
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            guard let self, !self.closed else { return }
            self.viabilityWork?.cancel(); self.viabilityWork = nil
            guard !viable, self.ready else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.closed, self.ready else { return }
                self.logger.notice("connection_unviable_timeout input_only=\(self.inputOnly, privacy: .public)")
                self.close(.networkFailure)
            }
            self.viabilityWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                self.beginHandshake()
            case .waiting(let error):
                self.recordNetworkError(error)
                self.onNetworkError?(error)
                // Release held input promptly when an established route is lost.
                // A refused outbound dial cannot handshake. Release it for the
                // existing backoff timer instead of occupying the peer for 12–16 s.
                let staleAddress = error == .posix(.ECONNREFUSED) || error == .posix(.EADDRNOTAVAIL)
                if self.ready || self.inputOnly || (self.expectedDevice != nil && staleAddress) {
                    self.close(.networkFailure)
                }
            case .failed(let error): self.recordNetworkError(error); self.onNetworkError?(error); self.close(.networkFailure)
            case .cancelled: self.close(.networkFailure)
            default: break
            }
        }
        connection.start(queue: .main)
    }
    private func beginHandshake() {
        guard !handshakeStarted else { return }
        handshakeStarted = true
        guard !inputOnly, advertisedFeatures.contains(SharingFeature.inputChannel) else { sendHello(); return }
        startInputListener()
    }
    private static func endpointHost(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        return PairingLink.normalizeHost(String(describing: host))
    }
    private func startInputListener() {
        guard !closed, inputListener == nil else { return }
        do {
            let listener = try NWListener(using: LocalTransport.parameters(interactive: true), on: inputPort.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            inputListener = listener
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.inputListener === listener, !self.closed, self.inputLink == nil, self.pendingInputConnection == nil else { connection.cancel(); return }
                if let expectedHost = Self.endpointHost(self.connection.currentPath?.remoteEndpoint),
                   let incomingHost = Self.endpointHost(connection.endpoint),
                   expectedHost != incomingHost {
                    connection.cancel(); return
                }
                // The independent socket can arrive before its parent's ready
                // frame. Hold one candidate until parent authentication finishes.
                if !self.authenticated {
                    self.pendingInputConnection = connection
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak connection] in
                        guard let self, let connection, self.pendingInputConnection === connection, !self.authenticated else { return }
                        self.pendingInputConnection = nil
                        connection.cancel()
                    }
                    return
                }
                guard self.features.contains(SharingFeature.inputChannel),
                      self.local.device > (self.remote?.device ?? "") else { connection.cancel(); return }
                self.startInput(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.inputListener === listener, !self.closed else { return }
                switch state {
                case .ready:
                    guard let port = listener.port else { self.close(.networkFailure); return }
                    self.inputPort = port.rawValue; self.listenerRetry = 0; self.sendHello()
                case .failed(let error):
                    self.recordNetworkError(error)
                    if case .posix(.EADDRINUSE) = error {
                        self.inputListener?.stateUpdateHandler = nil; self.inputListener?.cancel(); self.inputListener = nil
                        self.inputPort = nil
                        self.close(.networkFailure)
                    } else {
                        self.recoverInputListener()
                    }
                case .cancelled: self.recoverInputListener()
                default: break
                }
            }
            listener.start(queue: .main)
        } catch { recoverInputListener() }
    }
    private func recoverInputListener() {
        guard authenticated, canRecoverInput, local.device > (remote?.device ?? "") else { close(.networkFailure); return }
        guard !closed, listenerRetryWork == nil else { return }
        inputListener?.stateUpdateHandler = nil; inputListener?.cancel(); inputListener = nil
        let delay = listenerRetry == 0 ? 0.08 : min(8, 0.5 * pow(2, Double(min(listenerRetry, 4))))
        listenerRetry += 1
        logger.notice("input_listener_recovery attempt=\(self.listenerRetry, privacy: .public) bulk_preserved=true")
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            self.listenerRetryWork = nil; self.startInputListener()
        }
        listenerRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func sendHello() {
        // A listener can become ready again after a network transition. Sending
        // a second plaintext hello into an encrypted stream corrupts the link.
        guard !helloSent else { return }
        helloSent = true
        handshakeStage = .waitingForHello
        do {
            try sendFrame(JSONEncoder().encode(local))
            if inputOnly { readInputChunk() } else { readFrame() }
        }
        catch { close(.invalidFrame) }
    }
    private func startInput(_ connection: NWConnection) {
        guard let remote, inputLink == nil, !closed else { connection.cancel(); return }
        do {
            let inputSecret = (cipher?.hasForwardSecrecy == true ? cipher?.derivedSecret : nil) ?? secret
            let key = try Self.inputKey(secret: inputSecret, local: local, remote: remote)
            var inputFeatures = [SharingFeature.mouse, SharingFeature.keyboard]
            for feature in [SharingFeature.gestures, SharingFeature.inputMetrics, SharingFeature.motionUDP] where features.contains(feature) {
                inputFeatures.append(feature)
            }
            let child = PeerLink(connection: connection, secret: key, device: local.device, name: local.name,
                expectedDevice: remote.device, advertisedFeatures: inputFeatures, inputOnly: true, usePFS: usePFS)
            inputLink = child
            child.inputHandshakeTimeout = inputHandshakeTimeout
            child.onReady = { [weak self] _ in
                guard let self, !self.closed else { return }
                if !self.canRecoverInput || self.local.device < remote.device {
                    self.inputListener?.cancel(); self.inputListener = nil
                }
                self.retryInputWork?.cancel(); self.retryInputWork = nil; self.inputRetry = 0
                self.peerHandshakeFailures = 0; self.failedDials = 0
                let wasReady = self.ready; self.ready = true
                self.logger.notice("input_channel_ready elapsed_ms=\(Int((ProcessInfo.processInfo.systemUptime - self.createdAt) * 1000), privacy: .public)")
                if wasReady { self.onInputChange?(self) } else { self.onReady?(self) }
            }
            child.onInputBatch = onInputBatch
            child.onFeature = { [weak self, weak child] _, packet in
                guard let self, self.inputLink === child, self.ready, !self.closed, self.features.contains(packet.feature) else { return }
                self.onFeature?(self, packet)
            }
            child.onMetrics = { [weak self, weak child] _, health in
                guard let self, self.inputLink === child, self.inputReady else { return }
                self.onMetrics?(self, health)
            }
            // Recovery is negotiated. Older split-channel peers retain the
            // build-16 whole-session teardown behavior.
            child.onClose = { [weak self] child in
                guard let self, !self.closed, self.inputLink === child else { return }
                self.inputLink = nil
                if self.features.contains(SharingFeature.inputDiagnostics), let reason = child.lastCloseReason {
                    let idle = min(86_400_000, max(0, Int((ProcessInfo.processInfo.systemUptime - child.lastAuthenticatedInputAt) * 1000)))
                    let report = InputClosureReport(reason: reason, idleMS: idle, loopDelayMS: child.maxProbeLoopDelayMS,
                                                    stage: child.handshakeStage, networkError: child.lastNetworkError)
                    self.lastInputClosure = report
                    self.lastFailureFromPeer = false
                    if let data = try? JSONEncoder().encode(report) {
                        self.enqueue(kind: "input-closed", data: data) { _ in }
                    }
                }
                if self.canRecoverInput {
                    self.logger.notice("input_channel_lost bulk_preserved=true")
                    self.onInputChange?(self)
                    if child.handshakeStage != .ready && self.failedInputDial() { return }
                    self.scheduleInputRetry()
                } else if self.ready || self.local.device < remote.device { self.close(.networkFailure) }
            }
            child.start()
        } catch { connection.cancel(); close(.invalidFrame) }
    }
    private func dialInput() {
        guard !closed, authenticated, features.contains(SharingFeature.inputChannel), inputLink == nil, local.device < (remote?.device ?? ""),
              let raw = remoteInputPort, let port = NWEndpoint.Port(rawValue: raw) else { return }
        let host: NWEndpoint.Host?
        if let inputHostProvider { host = inputHostProvider() }
        else if case .hostPort(let value, _) = connection.currentPath?.remoteEndpoint { host = value }
        else if case .hostPort(let value, _) = connection.endpoint { host = value }
        else { host = nil }
        // Bonjour can authenticate before its resolved path is available.
        // Do not leave an authenticated parent waiting forever for input.
        guard let host else { if !failedInputDial() { scheduleInputRetry() }; return }
        startInput(inputConnectionFactory?(host, port) ?? NWConnection(host: host, port: port, using: LocalTransport.parameters(interactive: true)))
    }
    private func recordNetworkError(_ error: NWError) {
        switch error {
        case .posix(let code): lastNetworkError = Int(code.rawValue)
        case .dns(let code): lastNetworkError = Int(code)
        case .tls(let code): lastNetworkError = Int(code)
        default: lastNetworkError = nil
        }
        logger.notice("connection_network_error input_only=\(self.inputOnly, privacy: .public) stage=\(self.handshakeStage.rawValue, privacy: .public) code=\(self.lastNetworkError ?? 0, privacy: .public)")
    }
    func reconnectInputNow() {
        guard ready, canRecoverInput, !inputReady, !closed else { return }
        if let child = inputLink, !child.ready { child.close(.networkFailure) }
        retryInputWork?.cancel(); retryInputWork = nil; inputRetry = 0
        if local.device > (remote?.device ?? ""), inputListener == nil { startInputListener() }
        dialInput()
    }
    private func scheduleInputRetry() {
        guard canRecoverInput, !closed, retryInputWork == nil, local.device < (remote?.device ?? "") else { return }
        let delay = min(4.0, 0.2 * pow(2, Double(min(inputRetry, 6))))
        inputRetry += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            self.retryInputWork = nil; self.dialInput()
        }
        retryInputWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func startMetrics() {
        guard inputOnly, features.contains(SharingFeature.inputMetrics), metricsTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.probe() }
        timer.tolerance = 0.1
        metricsTimer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func probe() {
        guard ready, !closed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let schedulerDelay = lastProbeAt.map { max(0, now - $0 - 1) } ?? 0
        maxProbeLoopDelayMS = max(maxProbeLoopDelayMS, min(86_400_000, Int(schedulerDelay * 1000)))
        lastProbeAt = now
        switch measurements.nextProbe(now: now, lastAuthenticated: lastAuthenticatedInputAt, schedulerDelay: schedulerDelay) {
        case .wait: return
        case .reconnect:
            logger.notice("input_probe_timeout authenticated_idle_ms=\(Int((now - self.lastAuthenticatedInputAt) * 1000), privacy: .public)")
            close(.idleTimeout)
        case .send(let id):
            // A full local queue can drop a diagnostic. Socket send errors are
            // handled by flushInput, and a silent peer still reaches the deadline.
            enqueue(kind: "probe", data: Data(id.uuidString.utf8)) { _ in }
        }
    }
    private func publishMeasurements() {
        guard let health = measurements.snapshot else { return }
        onMetrics?(self, health)
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastMetricsLog >= 10 {
            lastMetricsLog = now
            logger.notice("input_latency udp_received=\(self.udpReceived, privacy: .public) udp_first=\(self.earlyMoves, privacy: .public) samples=\(health.samples, privacy: .public) rtt_ms=\(Int(health.rttMS), privacy: .public) p95_ms=\(Int(health.p95MS), privacy: .public) jitter_ms=\(Int(health.jitterMS), privacy: .public) queue_max_ms=\(Int(health.queueMaxMS), privacy: .public)")
        }
    }
    func close(_ reason: CloseReason = .stopped) {
        guard !closed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let loopDelay = inputOnly ? lastProbeAt.map { max(0, Int((now - $0 - 1) * 1000)) } ?? 0 : 0
        maxProbeLoopDelayMS = max(maxProbeLoopDelayMS, min(86_400_000, loopDelay))
        logger.notice("connection_close reason=\(reason.rawValue, privacy: .public) authenticated=\(self.authenticated, privacy: .public) peak_queue=\(self.peakQueueDepth, privacy: .public) max_queue_wait_ms=\(Int(self.maxQueueWaitMS), privacy: .public) input_only=\(self.inputOnly, privacy: .public) local_loop_delay_ms=\(loopDelay, privacy: .public) stage=\(self.handshakeStage.rawValue, privacy: .public)")
        lastCloseReason = reason
        motionUDP = nil
        closed = true; authenticated = false; ready = false; pendingClip = nil
        decodingQueue.async { [bulkReceiver] in bulkReceiver.discard() }
        handshakeDeadline?.cancel(); handshakeDeadline = nil
        parentHandshakeDeadline?.cancel(); parentHandshakeDeadline = nil
        viabilityWork?.cancel(); viabilityWork = nil
        listenerRetryWork?.cancel(); listenerRetryWork = nil
        retryInputWork?.cancel(); retryInputWork = nil; metricsTimer?.invalidate(); metricsTimer = nil
        inputListener?.stateUpdateHandler = nil; inputListener?.cancel(); inputListener = nil
        inputLink?.onClose = nil; inputLink?.close(reason); inputLink = nil
        pendingInputConnection?.cancel(); pendingInputConnection = nil
        let queued = featureQueue; featureQueue = []
        queued.forEach { $0.2(false) }
        connection.viabilityUpdateHandler = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose?(self)
        onReady = nil; onClip = nil; onClose = nil
    }
    private func sendFrame(_ body: Data, completion: (() -> Void)? = nil) throws {
        let data = try Framing.encode(body)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.close(.networkFailure) } else { completion?() }
        })
    }
    private func readInputChunk() {
        guard !closed else { return }
        // A minimum of one byte never waits for a full chunk. Parse all complete
        // input frames already available; retain only a bounded partial frame.
        connection.receive(minimumIncompleteLength: 1, maximumLength: InputFrameBuffer.chunkLimit) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            self.inputReadCallbacks += 1
            do {
                let frames = try self.inputFrames.append(data ?? Data())
                // A single read can contain a backlog of authenticated events.
                // Scope presentation to this read, with no timer or extra socket wait.
                let batch = frames.count > 1 ? self.onInputBatch : nil
                batch?(true)
                defer { batch?(false) }
                for frame in frames {
                    guard !self.closed else { return }
                    try self.handle(frame)
                    if self.authenticated { self.lastAuthenticatedInputAt = ProcessInfo.processInfo.systemUptime }
                    self.inputFramesReceived += 1
                    self.lastReceived = Date()
                }
                if complete || error != nil {
                    self.close(error != nil ? .networkFailure : self.inputFrames.pendingBytes > 0 ? .invalidFrame : .peerClosed)
                } else { self.readInputChunk() }
            } catch { self.close(.invalidFrame) }
        }
    }
    private func readExactly(_ size: Int, partial: Data = Data(), completion: @escaping (Data) -> Void) {
        guard !closed else { return }
        let remaining = size - partial.count
        connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if partial.isEmpty, let data, data.count == size { completion(data); return }
            var all = partial.isEmpty && size > 4096 ? Data(capacity: size) : partial
            if let data { all.append(data) }
            if all.count == size { completion(all) }
            else if error != nil || complete { self.close(error == nil ? .peerClosed : .networkFailure) }
            else { self.readExactly(size, partial: all, completion: completion) }
        }
    }
    private func readFrame() {
        guard !closed, !readingFrame, decodingFrames < 2 else { return }
        readingFrame = true
        readExactly(4) { [weak self] header in
            guard let self else { return }
            do {
                let count = try Framing.length(header, limit: self.authenticated && !self.inputOnly ? Framing.maxFrame : 4096)
                self.readExactly(count) { [weak self] body in
                    self?.readingFrame = false
                    self?.processFrame(body)
                }
            } catch { self.close(.invalidFrame) }
        }
    }
    private func deliver(_ delivery: BulkReceiver.Delivery) throws {
        switch delivery {
        case .message(let envelope): try handleMessage(envelope)
        case .feature(let packet): try deliverFeature(packet)
        case .clipboard(let clip):
            incomingClipAt = nil
            onClip?(self, clip)
        case .pending: incomingClipAt = ProcessInfo.processInfo.systemUptime
        }
    }
    private func processFrame(_ data: Data) {
        // Small input frames keep their direct path. Only one frame is decoded
        // at a time, so async bulk decoding cannot reorder receive sequences.
        guard authenticated, supportsBulk || data.count > 256 * 1024, let cipher, let remote else {
            do { try handle(data); lastReceived = Date(); readFrame() }
            catch { close(.invalidFrame) }
            return
        }
        let allowBulk = supportsBulk
        let compressed = features.contains(SharingFeature.compressedFiles)
        // Overlap one socket read with the serial decoder. Never read ahead
        // across the handshake or while decoding a large legacy clipboard.
        decodingFrames += 1
        if allowBulk && data.count <= BulkBlock.maxEncodedSize + 64 { readFrame() }
        decodingQueue.async { [weak self, bulkReceiver] in
            let start = ProcessInfo.processInfo.systemUptime
            let result = autoreleasepool {
                Result { () throws -> BulkReceiver.Delivery in
                    let envelope = try cipher.open(data, allowBulk: allowBulk)
                    if envelope.kind == "bulk", let data = envelope.data {
                        return try bulkReceiver.receive(BulkBlock.decode(data, allowCompression: compressed), from: remote.device)
                    }
                    if envelope.kind == "clip" || envelope.kind == "clip-cancel" { bulkReceiver.discard() }
                    return .message(envelope)
                }
            }
            let elapsedMS = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.decodingFrames -= 1
                if elapsedMS >= 16 { self.logger.notice("frame_decode_slow elapsed_ms=\(elapsedMS, privacy: .public)") }
                do {
                    try self.deliver(try result.get())
                    self.lastReceived = Date(); self.readFrame()
                } catch { self.close(.invalidFrame) }
            }
        }
    }
    private func handle(_ data: Data) throws {
        if remote == nil {
            let hello = try JSONDecoder().decode(Hello.self, from: data)
            try hello.validate()
            if let expected = expectedDevice ?? pinnedDevice, hello.device != expected { throw ClipError.invalid(ui("Device mismatch.")) }
            remote = hello
            handshakeStage = .authenticating
            let cipher = try SessionCipher(secret: secret, local: local, remote: hello, ephemeralPrivate: usePFS ? ephemeralPrivate : nil)
            self.cipher = cipher
            let offer = try inputPort.map { try JSONEncoder().encode(InputOffer(port: $0, syncPort: syncPortProvider?())) }
            try sendFrame(cipher.seal(kind: "ready", clock: clockProvider?() ?? 0, features: advertisedFeatures, data: offer, app: AppVersion.current))
            return
        }
        guard let cipher else { throw ClipError.invalid(ui("Couldn’t verify the connection.")) }
        let message = try cipher.open(data)
        if !authenticated {
            guard message.kind == "ready", message.clip == nil else { throw ClipError.invalid(ui("Connection authentication failed.")) }
            if let version = message.app {
                guard version.components != nil else { throw ClipError.invalid(ui("Invalid version information.")) }
                appVersion = version
            }
            if let major = message.osMajor {
                guard (10...99).contains(major) else { throw ClipError.invalid(ui("Invalid operating system version.")) }
                peerOSMajor = major
            }
            if let clock = message.clock { onClock?(clock) }
            features = Set((message.features ?? []).prefix(32)).intersection(advertisedFeatures)
            if message.features?.contains("windows-keys-v1") == true { features.insert("windows-keys-v1") }
            logger.notice("peer_input_build build=\(self.appVersion?.build ?? 0, privacy: .public) browser_keyboard=\(self.features.contains(SharingFeature.browserKeyboard), privacy: .public) remote_secure_keyboard=\(self.features.contains(SharingFeature.remoteSecureKeyboard), privacy: .public) pfs=\(cipher.hasForwardSecrecy, privacy: .public)")
            logger.notice("input_capabilities input_only=\(self.inputOnly, privacy: .public) gesture_local=\(self.advertisedFeatures.contains(SharingFeature.gestures), privacy: .public) gesture_peer=\((message.features ?? []).contains(SharingFeature.gestures), privacy: .public) gesture_ready=\(self.features.contains(SharingFeature.gestures), privacy: .public) os_major=\(DockSwipeAdapter.systemMajor, privacy: .public) reported_major=\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion, privacy: .public) peer_os_major=\(message.osMajor ?? 0, privacy: .public)")
            authenticated = true
            handshakeStage = .ready
            handshakeDeadline?.cancel(); handshakeDeadline = nil
            parentHandshakeDeadline?.cancel(); parentHandshakeDeadline = nil
            if features.contains(SharingFeature.inputChannel) {
                guard let data = message.data, let offer = try? JSONDecoder().decode(InputOffer.self, from: data),
                      offer.port != 0 else { throw ClipError.invalid(ui("Couldn’t verify the input connection.")) }
                remoteInputPort = offer.port
                remoteSyncPort = offer.syncPort
                if canRecoverInput { ready = true; onReady?(self) }
                if local.device < (remote?.device ?? "") {
                    pendingInputConnection?.cancel(); pendingInputConnection = nil
                    dialInput()
                } else if let pending = pendingInputConnection {
                    pendingInputConnection = nil; startInput(pending)
                }
            } else {
                pendingInputConnection?.cancel(); pendingInputConnection = nil
                inputListener?.cancel(); inputListener = nil
                ready = true; startMetrics(); onReady?(self)
                if inputOnly, !closed, features.contains(SharingFeature.motionUDP), let remote,
                   let key = try? Self.inputKey(secret: secret, local: local, remote: remote),
                   let udp = MotionDatagram(path: connection.currentPath, session: key, local: local.device, remote: remote.device) {
                    motionUDP = udp
                    udp.receive = { [weak self] sequence, packet in
                        guard let self, self.ready, !self.closed, self.features.contains(SharingFeature.mouse) else { return }
                        self.udpReceived += 1
                        guard self.motionOrder.preview(sequence) else { return }
                        self.earlyMoves += 1
                        self.onFeature?(self, packet)
                    }
                    enqueue(kind: "motion-port", data: Data(String(udp.port).utf8)) { _ in }
                }
            }
            logger.notice("connection_ready input_only=\(self.inputOnly, privacy: .public) elapsed_ms=\(Int((ProcessInfo.processInfo.systemUptime - self.createdAt) * 1000), privacy: .public)")
            return
        }
        try handleMessage(message)
    }
    private func deliverFeature(_ packet: FeaturePacket) throws {
        guard features.contains(packet.feature), !packet.requiresBulk || supportsBulk,
              packet.file?.resumable == nil || features.contains(SharingFeature.resume),
              !(features.contains(SharingFeature.inputChannel) && packet.usesInputChannel),
              !inputOnly || packet.usesInputChannel else { throw ClipError.invalid(ui("Unsupported sharing feature.")) }
        onFeature?(self, packet)
    }
    private func handleMessage(_ message: Envelope) throws {
        switch message.kind {
        case "clip":
            guard !inputOnly else { throw ClipError.invalid(ui("Clipboard data cannot use the input channel.")) }
            incomingClipAt = nil
            guard let clip = message.clip, clip.stamp.device == remote?.device, clip.payload.data.count <= ClipPayload.legacyMaxBytes else { throw ClipError.invalid(ui("Couldn’t verify the sender.")) }
            try clip.payload.validate()
            onClip?(self, clip)
        case "feature":
            guard let data = message.data else { throw ClipError.invalid(ui("Missing shared data.")) }
            let packet = try FeaturePacket.decode(data)
            if !inputOnly || motionOrder.nextReliable() { try deliverFeature(packet) }
        case "motion-port":
            guard inputOnly, features.contains(SharingFeature.motionUDP), let data = message.data,
                  data.count <= 5, let port = UInt16(String(decoding: data, as: UTF8.self)) else { return }
            motionUDP?.connect(port: port)
            logger.notice("motion_udp connected=\(self.hasMotionUDP, privacy: .public)")
        case "clip-cancel":
            guard supportsBulk else { throw ClipError.invalid(ui("Unsupported sharing feature.")) }
            incomingClipAt = nil
        case "probe", "probe-reply":
            guard inputOnly, features.contains(SharingFeature.inputMetrics), let data = message.data,
                  data.count == 36, let text = String(data: data, encoding: .utf8), let id = UUID(uuidString: text) else {
                throw ClipError.invalid(ui("Invalid latency measurement."))
            }
            if message.kind == "probe" { enqueue(kind: "probe-reply", data: data) { _ in } }
            else if measurements.receive(id, now: ProcessInfo.processInfo.systemUptime) { publishMeasurements() }
        case "inline-input":
            guard !inputOnly, ready, canRecoverInput, features.contains(SharingFeature.inlineInput),
                  features.contains(SharingFeature.inputChannel), local.device > (remote?.device ?? "") else {
                throw ClipError.invalid(ui("Unsupported message."))
            }
            useParentForInput()
        case "input-closed":
            guard let data = message.data else { throw ClipError.invalid(ui("Missing input diagnostics.")) }
            let report = try InputClosureReport.decode(data, negotiated: features.contains(SharingFeature.inputDiagnostics), inputOnly: inputOnly)
            lastPeerInputClosure = report
            lastFailureFromPeer = true
            logger.notice("peer_input_close reason=\(report.reason.rawValue, privacy: .public) idle_ms=\(report.idleMS, privacy: .public) loop_delay_ms=\(report.loopDelayMS, privacy: .public) stage=\(report.stage?.rawValue ?? "unknown", privacy: .public) network_error=\(report.networkError ?? 0, privacy: .public)")
            onInputChange?(self)
            if report.reason == .handshakeTimeout, !inputReady, inputLink == nil,
               canRecoverInput, local.device > (remote?.device ?? "") {
                peerHandshakeFailures += 1
                if peerHandshakeFailures >= 2 {
                    peerHandshakeFailures = 0
                    if !features.contains(SharingFeature.inlineInput) { legacyFallback?() }
                    if !closed { recoverInputListener() }
                }
            }
        case "ping": break
        default: throw ClipError.invalid(ui("Unsupported message."))
        }
    }
    func cancelClipboard() {
        let partial = clipOffset > 0
        pendingClip = nil
        clipOffset = 0
        preparingClipboard = false
        if partial { enqueue(kind: "clip-cancel", data: Data()) { _ in } }
    }
    func send(_ message: ClipMessage) {
        guard ready, !inputOnly, !closed,
              (1...(supportsBulk ? ClipPayload.maxBytes : ClipPayload.legacyMaxBytes)).contains(message.payload.data.count) else { return }
        preparingClipboard = false
        clipOffset = 0
        pendingClip = message
        flush()
    }
    func sendFeature(_ packet: FeaturePacket, completion: @escaping (Bool) -> Void) {
        if features.contains(SharingFeature.inputChannel), packet.usesInputChannel {
            guard ready, features.contains(packet.feature), let inputLink, inputLink.ready else { completion(false); return }
            inputLink.sendFeature(packet, completion: completion); return
        }
        if featureQueue.count >= 32 { logger.error("send_queue_full depth=32") }
        guard ready, !closed, features.contains(packet.feature), featureQueue.count + inputFramesInFlight + bulkInFlight < 32,
              !packet.requiresBulk || supportsBulk else { completion(false); return }
        do {
            if let file = packet.file ?? packet.dragImage, file.kind == .chunk, file.bulk == true,
               let offset = file.offset, let bytes = file.bytes {
                try packet.validate()
                let block = BulkBlock(header: .file(id: file.id, offset: offset, dragImage: packet.dragImage != nil), bytes: bytes)
                enqueue(kind: "bulk", data: Data(), block: block, completion: completion)
            } else {
                let encoded = try packet.encoded()
                if inputOnly {
                    motionSequence += 1
                    if let mouse = packet.mouse, mouse.kind == .input, mouse.action == .move, mouse.flags == 0, mouse.motionSentAt != nil {
                        motionUDP?.send(encoded, sequence: motionSequence)
                    }
                }
                enqueue(kind: "feature", data: encoded, completion: completion)
            }
        } catch { completion(false) }
    }
    private func enqueue(kind: String, data: Data, block: BulkBlock? = nil, completion: @escaping (Bool) -> Void) {
        guard ready, !closed, featureQueue.count + inputFramesInFlight + bulkInFlight < 32 else { completion(false); return }
        featureQueue.append((kind, data, completion, ProcessInfo.processInfo.systemUptime, block))
        peakQueueDepth = max(peakQueueDepth, featureQueue.count); flush()
    }
    private func flush() {
        if inputOnly { flushInput(); return }
        guard !sending, bulkInFlight < 2, !closed, authenticated, let cipher else { return }
        // Interleave copies with a long file stream. Control frames keep their place.
        if !featureQueue.isEmpty && !(lastFrameWasFile && pendingClip != nil && (featureQueue.first?.0 == "bulk" || (featureQueue.first?.1.count ?? 0) > 4096)) {
            let (kind, data, reply, queuedAt, block) = featureQueue.removeFirst(); sending = true
            lastFrameWasFile = kind == "bulk" || data.count > 4096
            let uptime = ProcessInfo.processInfo.systemUptime
            let waitMS = (uptime - queuedAt) * 1000
            maxQueueWaitMS = max(maxQueueWaitMS, waitMS)
            if waitMS >= 50, uptime - lastSlowQueueLog >= 5 {
                lastSlowQueueLog = uptime
                logger.notice("send_queue_slow wait_ms=\(Int(waitMS), privacy: .public) remaining=\(self.featureQueue.count, privacy: .public)")
            }
            if let block, case let .file(id, offset, _) = block.header,
               features.contains(SharingFeature.compressedFiles), compressionPolicy.shouldTry(id, offset: offset) {
                // Reserve the outbound sequence until this frame is submitted.
                // Encode the next block while the socket drains its predecessor.
                clipboardEncodingQueue.async { [weak self] in
                    let result = autoreleasepool {
                        Result { () throws -> (Data, Bool) in
                            let payload = try block.encoded(compressFiles: true)
                            return (try Framing.encode(cipher.seal(kind: kind, data: payload)), payload.first! & 0x80 != 0)
                        }
                    }
                    DispatchQueue.main.async {
                        guard let self, !self.closed else { reply(false); return }
                        self.sending = false
                        guard case .success(let (frame, packed)) = result else { reply(false); self.close(.invalidFrame); return }
                        self.compressionPolicy.record(id, compressed: packed)
                        self.submitBulk(frame, reply: reply)
                    }
                }
                return
            }
            do {
                if let block {
                    let frame = try Framing.encode(cipher.seal(kind: kind, data: block.encoded()))
                    sending = false
                    submitBulk(frame, reply: reply)
                    return
                }
                let frame = try Framing.encode(cipher.seal(kind: kind, data: data))
                connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                    guard let self else { reply(false); return }
                    self.sending = false; reply(error == nil && !self.closed)
                    if error != nil { self.close(.networkFailure) } else { self.flush() }
                })
            } catch { sending = false; reply(false); close(.invalidFrame) }
            return
        }
        guard let clip = pendingClip else { return }
        let offset = supportsBulk ? clipOffset : nil
        lastFrameWasFile = false
        sending = true; preparingClipboard = true
        // 'sending' remains true until delivery completes. No other outbound
        // cipher operation can run during preparation, preserving sequence order.
        clipboardEncodingQueue.async { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            let result = autoreleasepool { Result { try Framing.encode(cipher.prepareClipboard(clip, offset: offset)) } }
            let elapsedMS = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                guard self.preparingClipboard else { self.sending = false; self.flush(); return }
                self.preparingClipboard = false
                if elapsedMS >= 16 { self.logger.notice("clipboard_prepare_slow elapsed_ms=\(elapsedMS, privacy: .public)") }
                switch result {
                case .success(let frame):
                    if let offset, clip.payload.data.count - offset > BulkBlock.capacity {
                        self.clipOffset = offset + BulkBlock.capacity
                    } else {
                        self.pendingClip = nil; self.clipOffset = 0
                    }
                    cipher.commitClipboard()
                    self.clipboardFrameInFlight = true
                    self.connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                        guard let self, !self.closed else { return }
                        self.clipboardFrameInFlight = false; self.sending = false
                        if error != nil { self.close(.networkFailure) } else { self.flush() }
                    })
                case .failure: self.sending = false; self.close(.invalidFrame)
                }
            }
        }
    }
    private func submitBulk(_ frame: Data, reply: @escaping (Bool) -> Void) {
        bulkInFlight += 1
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { reply(false); return }
            self.bulkInFlight -= 1
            if error != nil { self.close(.networkFailure) }
            reply(error == nil && !self.closed)
            self.flush()
        })
        flush()
    }

    private func flushInput() {
        // Submit small frames in sequence without waiting for each socket-send
        // completion. Bound both the window and total queue; never reorder a
        // modifier, click, key release, gesture boundary, or session transition.
        guard ready, !closed, let cipher else { return }
        while inputFramesInFlight < 4, !featureQueue.isEmpty, !closed {
            let (kind, data, reply, queuedAt, _) = featureQueue.removeFirst()
            let waitMS = (ProcessInfo.processInfo.systemUptime - queuedAt) * 1000
            maxQueueWaitMS = max(maxQueueWaitMS, waitMS)
            if kind == "feature" { measurements.queueWait(waitMS) }
            do {
                let frame = try Framing.encode(cipher.seal(kind: kind, data: data))
                inputFramesInFlight += 1
                connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                    guard let self else { reply(false); return }
                    self.inputFramesInFlight -= 1
                    if error != nil { self.close(.networkFailure) }
                    reply(error == nil && !self.closed)
                    self.flushInput()
                })
            } catch { reply(false); close(.invalidFrame) }
        }
    }
    func tick() {
        guard !closed else { return }
        inputLink?.tick()
        let now = ProcessInfo.processInfo.systemUptime
        if let last = incomingClipAt, now - last > 90 {
            incomingClipAt = nil
            decodingQueue.async { [bulkReceiver] in bulkReceiver.expire(now: now) }
        }
        let handshakeLimit: TimeInterval = expectedDevice == nil && !authenticated ? 4 : 12
        if (!ready && Date().timeIntervalSince(created) > handshakeLimit) || Date().timeIntervalSince(lastReceived) > 90 {
            close(ready ? .idleTimeout : .handshakeTimeout); return
        }
        if inputOnly {
            if ready { enqueue(kind: "ping", data: Data()) { _ in } }
            return
        }
        guard authenticated, !sending, let cipher else { return }
        sending = true
        do {
            try sendFrame(cipher.seal(kind: "ping")) { [weak self] in
                guard let self else { return }; self.sending = false; self.flush()
            }
        } catch { close(.invalidFrame) }
    }
}

final class LocalTransport {
    static let serviceType = "_nearclip._tcp"
    let device: String
    let name: String
    private let code: String
    private let secret: SymmetricKey
    private let prefix: String
    private let discovery: Bool
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var links: [UUID: PeerLink] = [:]
    private var endpoints: [String: (NWEndpoint, String)] = [:]
    private var timer: Timer?
    private var running = false
    private var pathMonitor: NWPathMonitor?
    private var recoveryWork: DispatchWorkItem?
    private var routeRaceWork: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var retryCount = 0
    private var pathAvailable: Bool?
    private var lastInterfaceSignature: [String]?
    private var listenerIssue: NetworkNotice?
    private var browserIssue: NetworkNotice?
    private var connectionIssue: NetworkNotice?
    private let logger = Logger(subsystem: "dev.nearclip.mac", category: "transport")
    private var preferredPort: UInt16
    private var preferredPortRetries = 0
    private var listenerRetryWork: DispatchWorkItem?
    private var directPeer: DirectPeer?
    private var directAttempts = 0
    // A live discovery result is stronger than a possibly obsolete saved
    // address. Keep the old direct-only grace period for legacy dialers.
    private static let discoveryGrace: TimeInterval = 0.4
    private var discoveryFallbackAt: TimeInterval = 0
    private var directFallbackAt: TimeInterval = 0
    private var directFallbackWork: DispatchWorkItem?
    private var nextDiscoveryRefresh: TimeInterval = 0
    private var discoveryRefreshDelay: TimeInterval = 12
    var expectedPeerDevice: String?
    var onPeers: (([String]) -> Void)?
    var onPeerDetails: (([ConnectedPeer]) -> Void)?
    private(set) var currentPeers: [ConnectedPeer] = []
    private(set) var availability: MousePacket?
    private(set) var remoteLayout: MousePacket?
    var selected = true
    var groupClipboard = false
    var mayRestartLegacy: () -> Bool = { false }
    private var inlineUntil: TimeInterval = 0
    var onEntry: (() -> Void)?
    var onStandbyMouse: ((MousePacket) -> Void)?
    func relayInput(_ packet: FeaturePacket, connection: UUID, completion: @escaping (Bool) -> Void) {
        guard !selected, packet.usesInputChannel, packet.keyboard != nil ||
                [.enter, .input, .heartbeat, .leave].contains(packet.mouse?.kind),
              let link = links.values.first(where: { $0.inputReady && $0.id == connection })
        else { completion(false); return }
        link.sendFeature(packet, completion: completion)
    }
    func advertiseStandby(_ packet: MousePacket) {
        guard !selected, packet.kind == .availability, let link = links.values.first(where: { $0.inputReady }) else { return }
        link.sendFeature(FeaturePacket(mouse: packet)) { _ in }
    }
    func replayPeerState() {
        guard selected else { return }
        onPeers?(currentPeers.map(\.name)); onPeerDetails?(currentPeers)
        guard let peer = currentPeers.first else { return }
        for mouse in [availability, remoteLayout].compactMap({ $0 }) {
            onFeature?(peer.device, FeaturePacket(mouse: mouse))
        }
    }

    var onMetrics: ((String, InputHealth) -> Void)?
    var onInputBatch: ((Bool) -> Void)?
    var onFeature: ((String, FeaturePacket) -> Void)?
    var onClip: ((ClipMessage) -> Void)?
    var onStatus: ((String?) -> Void)?
    var onListening: ((NWEndpoint.Port) -> Void)?
    var onVerifiedRoute: ((DirectPeer) -> Void)?
    var clockProvider: (() -> UInt64)?
    var onClock: ((UInt64) -> Void)?
    var transferringClipboard: Bool { links.values.contains { $0.transferringClipboard } }
    var separateInputPeerCount: Int { links.values.filter(\.hasSeparateInput).count }
    var peerCount: Int { links.values.filter(\.ready).count }

    init(code: String, device: String, name: String, discovery: Bool = true, port: UInt16 = 0) throws {
        self.preferredPort = port
        self.code = code; self.device = device; self.name = name; self.discovery = discovery
        secret = try PairCode.key(code)
        prefix = "nc-" + (try PairCode.group(code)) + "-"
    }
    static func parameters(interactive: Bool = false) -> NWParameters {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        tcp.disableAckStretching = interactive
        tcp.enableKeepalive = true; tcp.keepaliveIdle = 15; tcp.keepaliveInterval = 5; tcp.keepaliveCount = 3
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = false
        if interactive { p.serviceClass = .responsiveData }
        return p
    }
    func start() {
        guard !running else { return }; running = true
        resetDiscoveryRefresh()
        // The lower identity owns startup dialing, just as it owns Bonjour and
        // input dialing. Let legacy peers finish their four-second retry before
        // the other side falls back to a direct connection.
        let started = ProcessInfo.processInfo.systemUptime
        discoveryFallbackAt = started + Self.discoveryGrace
        directFallbackAt = started + 4.5
        let fallback = DispatchWorkItem { [weak self] in
            self?.directFallbackWork = nil
            self?.connectDiscovered()
            self?.connectDirectPeer(immediate: true)
        }
        directFallbackWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: fallback)
        startListener()
        if discovery {
            startBrowser()
            let monitor = NWPathMonitor(); pathMonitor = monitor
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                guard let self, let monitor, self.pathMonitor === monitor, self.running else { return }
                let interfaces = path.availableInterfaces.map(\.name).sorted()
                let interfaceChanged = self.lastInterfaceSignature != nil && self.lastInterfaceSignature != interfaces
                self.lastInterfaceSignature = interfaces
                self.networkPathChanged(available: path.status == .satisfied, interfaceChanged: interfaceChanged)
            }
            monitor.start(queue: .main)
        }
        reconnectNow()
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in
            guard let self else { return }
            for link in Array(self.links.values) { link.tick() }
            if self.peerCount == 0, self.directPeer != nil, self.discovery,
               self.pathAvailable != false, self.browserIssue != .localNetworkDenied,
               self.listenerIssue != .localNetworkDenied,
               ProcessInfo.processInfo.systemUptime >= self.nextDiscoveryRefresh {
                self.refreshNetworkServices()
            }
            if self.listener == nil { self.startListener() }
            if self.discovery && self.browser == nil { self.startBrowser() }
            self.connectDiscovered(); self.connectDirectPeer()
        }
        timer.tolerance = 0.5
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    deinit {
        timer?.invalidate()
        pathMonitor?.cancel()
    }
    func stop() {
        running = false; timer?.invalidate(); timer = nil
        recoveryWork?.cancel(); recoveryWork = nil
        routeRaceWork?.cancel(); routeRaceWork = nil
        retryWork?.cancel(); retryWork = nil; retryCount = 0
        listenerRetryWork?.cancel(); listenerRetryWork = nil; preferredPortRetries = 0
        directFallbackWork?.cancel(); directFallbackWork = nil
        pathMonitor?.pathUpdateHandler = nil; pathMonitor?.cancel(); pathMonitor = nil
        pathAvailable = nil; listenerIssue = nil; browserIssue = nil; connectionIssue = nil
        listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil
        browser?.stateUpdateHandler = nil; browser?.cancel(); browser = nil
        endpoints.removeAll()
        for link in Array(links.values) { link.close() }
        links.removeAll(); publishPeers()
    }
    // Path events accelerate recovery; they never gate LAN traffic on internet
    // reachability or tear down an authenticated connection that still works.
    func networkPathChanged(available: Bool, interfaceChanged: Bool = false) {
        guard running else { return }
        let changed = pathAvailable != available || interfaceChanged
        pathAvailable = available
        // Duplicate satisfied callbacks must not cancel a pending recovery.
        guard changed else { return }
        recoveryWork?.cancel(); recoveryWork = nil
        if available {
            connectionIssue = nil
            let work = DispatchWorkItem { [weak self] in self?.reconnectNow() }
            recoveryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
        }
        publishStatus()
    }
    func reconnectNow(refreshDiscovery: Bool = false) {
        guard running else { return }
        recoveryWork?.cancel(); recoveryWork = nil
        if refreshDiscovery && peerCount == 0 {
            discoveryFallbackAt = 0
            directFallbackAt = 0
            refreshNetworkServices()
        }
        // Failed connection attempts can otherwise occupy the peer until the
        // handshake timeout. Keep in-progress handshakes and healthy sessions.
        for link in Array(links.values) where !link.ready {
            if case .waiting = link.connection.state { link.close(.networkFailure) }
        }
        if listener == nil { startListener() }
        if discovery && browser == nil { startBrowser() }
        for link in links.values where link.ready { link.reconnectInputNow() }
        connectDiscovered(); connectDirectPeer(immediate: true)
        logger.notice("network_recovery_attempt")
        publishStatus()
    }
    private func resetDiscoveryRefresh() {
        discoveryRefreshDelay = 12
        nextDiscoveryRefresh = ProcessInfo.processInfo.systemUptime + discoveryRefreshDelay
    }
    private func refreshNetworkServices() {
        guard running, peerCount == 0 else { return }
        // A waiting listener can survive a network change without accepting
        // connections. Preserve a healthy listener and its advertised port.
        if let listener, case .waiting = listener.state {
            listener.stateUpdateHandler = nil
            listener.cancel(); self.listener = nil
        }
        if discovery {
            browser?.stateUpdateHandler = nil
            browser?.browseResultsChangedHandler = nil
            browser?.cancel(); browser = nil
            endpoints.removeAll()
        }
        discoveryRefreshDelay = min(60, discoveryRefreshDelay * 2)
        nextDiscoveryRefresh = ProcessInfo.processInfo.systemUptime + discoveryRefreshDelay
        logger.notice("offline_service_refresh")
    }
    private func publishStatus() {
        guard running else { return }
        let issues = [listenerIssue, browserIssue, connectionIssue].compactMap { $0 }
        let notice: NetworkNotice
        if peerCount > 0 { onStatus?(nil); return }
        if issues.contains(.localNetworkDenied) { notice = .localNetworkDenied }
        else if pathAvailable == false || issues.contains(.unavailable) { notice = .unavailable }
        else if connectionIssue == .verificationFailed { notice = .verificationFailed }
        else if connectionIssue == .refused { notice = .refused }
        else if !issues.isEmpty { notice = .recovering }
        else { notice = .waitingForPeer }
        onStatus?(notice.message)
    }
    private func startListener() {
        guard running, listener == nil else { return }
        do {
            let listener = try NWListener(using: Self.parameters(), on: NWEndpoint.Port(rawValue: preferredPort) ?? .any)
            self.listener = listener
            if discovery { listener.service = NWListener.Service(name: prefix + device, type: Self.serviceType) }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener, self.running else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener, self.running else { return }
                switch state {
                case .ready:
                    self.preferredPortRetries = 0
                    self.listenerIssue = nil; self.publishStatus()
                    if let port = listener.port { self.preferredPort = port.rawValue; self.onListening?(port) }
                case .waiting(let error):
                    self.listenerIssue = NetworkNotice.classify(error); self.publishStatus()
                case .failed(let error):
                    if case .posix(.EADDRINUSE) = error, self.preferredPort != 0, self.preferredPortRetries < 2 {
                        self.preferredPortRetries += 1
                        listener.stateUpdateHandler = nil; listener.cancel(); self.listener = nil
                        self.listenerRetryWork?.cancel()
                        let work = DispatchWorkItem { [weak self] in
                            guard let self, self.running else { return }
                            self.listenerRetryWork = nil; self.startListener()
                        }
                        self.listenerRetryWork = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
                        return
                    }
                    if case .posix(.EADDRINUSE) = error { self.preferredPort = 0 }
                    self.listenerIssue = NetworkNotice.classify(error); self.publishStatus()
                    listener.cancel(); self.listener = nil
                case .cancelled: self.listener = nil
                default: break
                }
            }
            listener.start(queue: .main)
        } catch {
            listenerIssue = (error as? NWError).map(NetworkNotice.classify) ?? .recovering
            publishStatus()
        }
    }
    private func startBrowser() {
        guard running, browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."), using: Self.parameters())
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser, self.running else { return }
            var found: [String: (NWEndpoint, String)] = [:]
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint, name.hasPrefix(self.prefix) {
                    let peer = String(name.dropFirst(self.prefix.count))
                    guard UUID(uuidString: peer) != nil, peer != self.device else { continue }
                    found[name] = (result.endpoint, peer)
                }
            }
            self.discovered(found)
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser, self.running else { return }
            switch state {
            case .ready: self.browserIssue = nil; self.publishStatus()
            case .waiting(let error): self.browserIssue = NetworkNotice.classify(error); self.publishStatus()
            case .failed(let error):
                self.browserIssue = NetworkNotice.classify(error); self.publishStatus()
                browser.cancel(); self.browser = nil
            case .cancelled: self.browser = nil
            default: break
            }
        }
        browser.start(queue: .main)
    }
    private var unauthenticatedInboundCount: Int {
        links.values.filter { !$0.authenticated && $0.expectedDevice == nil }.count
    }
    private var outboundOrAuthenticatedCount: Int {
        links.values.filter { $0.expectedDevice != nil || $0.authenticated }.count
    }
    private func connectDiscovered() {
        guard running else { return }
        for (key, (endpoint, peer)) in endpoints {
            // Discovery can be one-sided. After the startup grace period the
            // other Mac may also dial. onReady resolves simultaneous dials.
            guard device < peer || ProcessInfo.processInfo.systemUptime >= discoveryFallbackAt,
                  !links.values.contains(where: {
                $0.endpointKey == key || ($0.ready && $0.remote?.device == peer) ||
                ($0.expectedDevice == peer && $0.connectingFor < Self.discoveryGrace - 0.05)
            }), outboundOrAuthenticatedCount < 8 else { continue }
            // Replace only the stale outbound direct attempt. Two concurrent
            // outgoing sessions would defeat the legacy direction-based election.
            for stale in Array(links.values) where !stale.ready && stale.endpointKey == nil && stale.expectedDevice == peer {
                stale.close(.stopped)
            }
            accept(NWConnection(to: endpoint, using: Self.parameters()), key: key, expected: peer)
        }
    }
    // Bonjour may advertise a working route while a saved address stalls.
    // Give the direct attempt a short head start, then use the service route.
    // The replacement still authenticates the expected identity.
    func discovered(_ found: [String: (NWEndpoint, String)]) {
        guard running else { return }
        endpoints = found; connectDiscovered()
        guard routeRaceWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.routeRaceWork = nil; self?.connectDiscovered()
        }
        routeRaceWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + Self.discoveryGrace, execute: work)
    }
    private func retrySoon(preferSaved: Bool) {
        guard running, peerCount == 0, retryWork == nil else { return }
        // One quick retry for a peer restarting or roaming, then the previous backoff.
        let delay = retryCount == 0 ? 0.08 : min(4.0, 0.5 * pow(2, Double(min(retryCount, 3))))
        retryCount += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.retryWork = nil
            // A stale Bonjour record must not starve a working saved address.
            if preferSaved { self.connectDirectPeer(immediate: true) }
            self.connectDiscovered(); self.connectDirectPeer(immediate: true)
        }
        retryWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    func setDirectPeer(_ peer: DirectPeer?) {
        directPeer = peer; directAttempts = 0; connectDirectPeer()
    }
    private func connectDirectPeer(immediate: Bool = false) {
        guard running, let peer = directPeer, peerCount == 0,
              !links.values.contains(where: { $0.expectedDevice == peer.device }), outboundOrAuthenticatedCount < 8,
              let port = NWEndpoint.Port(rawValue: peer.port) else { return }
        // Give Bonjour a chance first, then let either side recover a broken connection.
        directAttempts += 1
        guard device < peer.device || ProcessInfo.processInfo.systemUptime >= directFallbackAt else { return }
        guard immediate || directAttempts >= 2 else { return }
        accept(NWConnection(host: .init(peer.host), port: port, using: Self.parameters()), expected: peer.device)
    }
    func connectLoopback(port: NWEndpoint.Port, expected: String) {
        accept(NWConnection(host: "127.0.0.1", port: port, using: Self.parameters()), expected: expected)
    }
    private func accept(_ connection: NWConnection, key: String? = nil, expected: String? = nil) {
        guard running else { connection.cancel(); return }
        if expected == nil {
            guard unauthenticatedInboundCount < 8 else { connection.cancel(); return }
        } else {
            guard outboundOrAuthenticatedCount < 8 else { connection.cancel(); return }
        }
        let link = PeerLink(connection: connection, secret: secret, device: device, name: name,
                            endpointKey: key, expectedDevice: expected, pinnedDevice: expectedPeerDevice,
                            advertisedFeatures: ProcessInfo.processInfo.systemUptime < inlineUntil
                                ? SharingFeature.supported.filter { ![SharingFeature.inputChannel, SharingFeature.inputMetrics, SharingFeature.motionUDP].contains($0) }
                                : SharingFeature.supported)
        link.legacyFallback = { [weak self, weak link] in
            guard let self, let link, self.mayRestartLegacy(), !self.transferringClipboard else { return }
            self.inlineUntil = ProcessInfo.processInfo.systemUptime + 300
            link.close(.networkFailure)
        }
        links[link.id] = link
        link.syncPortProvider = { [weak self] in
            guard let listener = self?.listener, case .ready = listener.state else { return nil }
            return listener.port?.rawValue
        }
        link.clockProvider = { [weak self] in self?.clockProvider?() ?? 0 }
        link.onClock = { [weak self] in self?.onClock?($0) }
        link.onNetworkError = { [weak self] error in
            self?.connectionIssue = error == .posix(.ECONNREFUSED) ? .refused : NetworkNotice.classify(error)
            self?.publishStatus()
        }
        link.onReady = { [weak self] link in
            guard let self else { return }
            if let pinned = self.expectedPeerDevice, link.remote?.device != pinned {
                link.close(.duplicate); return
            }
            if self.links.values.contains(where: { $0.id != link.id && $0.ready && $0.remote?.device != link.remote?.device }) {
                link.close(.duplicate); return
            }
            self.connectionIssue = nil
            self.retryWork?.cancel(); self.retryWork = nil; self.retryCount = 0
            self.resetDiscoveryRefresh()
            if let existing = self.links.values.first(where: { $0.id != link.id && $0.ready && $0.remote?.device == link.remote?.device }) {
                // Both devices select the same physical connection when they dial at once.
                let preferOutgoing = self.device < (link.remote?.device ?? "")
                if (link.expectedDevice != nil) == preferOutgoing { existing.close(.duplicate) }
                else { link.close(.duplicate); return }
            }
            let direction = link.expectedDevice == nil ? "incoming" : (link.endpointKey == nil ? "saved" : "discovered")
            self.logger.notice("parent_authenticated route=\(direction, privacy: .public)")
            if let previous = self.directPeer, let route = link.verifiedRoute,
               route.device == previous.device, route != previous {
                self.directPeer = route
                self.onVerifiedRoute?(route)
                self.logger.notice("paired_route_refreshed port_changed=\(route.port != previous.port, privacy: .public)")
            }
            // A reverse dial can win while the saved address is still waiting
            // on TCP. Do not let that old attempt block the next reconnect.
            if let id = link.remote?.device {
                for pending in Array(self.links.values) where pending.id != link.id &&
                    pending.expectedDevice == id && pending.handshakeStage == .connecting {
                    pending.close(.duplicate)
                }
            }
            self.publishPeers()
        }
        link.onInputBatch = { [weak self] active in if self?.selected == true { self?.onInputBatch?(active) } }
        link.onInputChange = { [weak self] _ in self?.publishPeers() }
        link.onMetrics = { [weak self] link, health in
            if let peer = link.remote?.device { self?.onMetrics?(peer, health) }
        }
        link.onFeature = { [weak self] link, packet in
            guard let self, let peer = link.remote?.device, self.currentPeers.first?.connection == link.id else { return }
            if packet.mouse?.kind == .availability { self.availability = packet.mouse }
            if packet.mouse?.kind == .layout { self.remoteLayout = packet.mouse }
            if !self.selected, let mouse = packet.mouse { self.onStandbyMouse?(mouse) }
            if !self.selected && packet.mouse?.kind == .enter && packet.mouse?.draggedFileName == nil { self.onEntry?() }
            if self.selected { self.onFeature?(peer, packet); return }
            // Standby peers retain control metadata only. Never queue content for later delivery.
            if let file = packet.file, file.kind == .offer {
                link.sendFeature(FeaturePacket(file: FilePacket(kind: .cancel, id: file.id))) { _ in }
            }
            if let mouse = packet.mouse, mouse.kind == .enter {
                link.sendFeature(FeaturePacket(mouse: MousePacket(kind: .deny, token: mouse.token))) { _ in }
            }
        }
        link.onClip = { [weak self] link, clip in if (self?.selected == true || self?.groupClipboard == true) && self?.currentPeers.first?.connection == link.id { self?.onClip?(clip) } }
        link.onClose = { [weak self] link in
            guard let self else { return }
            self.links.removeValue(forKey: link.id)
            if link.expectedDevice != nil && link.handshakeStage == .authenticating && link.lastCloseReason == .invalidFrame {
                self.connectionIssue = .verificationFailed
            }
            if link.handshakeStage == .ready && self.peerCount == 0 { self.resetDiscoveryRefresh() }
            self.publishPeers()
            self.retrySoon(preferSaved: link.endpointKey != nil)
        }
        link.start()
    }
    private func publishPeers() {
        let peers = links.values.filter(\.ready).compactMap { link -> ConnectedPeer? in
            guard let remote = link.remote else { return nil }
            return ConnectedPeer(device: remote.device, name: remote.name, connection: link.id, features: link.features, appVersion: link.appVersion, osMajor: link.peerOSMajor, inputReady: link.inputReady, inputSession: link.inputLink?.ready == true ? link.inputLink?.id : nil, inputFailure: link.inputFailureDescription)
        }
        if currentPeers.first?.connection != peers.first?.connection || currentPeers.first?.inputSession != peers.first?.inputSession {
            availability = nil; remoteLayout = nil
        }
        currentPeers = peers
        onPeers?(peers.map(\.name).sorted()); onPeerDetails?(peers)
        publishStatus()
    }
    func sendFeature(_ packet: FeaturePacket, to peer: String, completion: @escaping (Bool) -> Void = { _ in }) {
        guard selected, let link = links.values.first(where: { $0.ready && $0.remote?.device == peer }) else { completion(false); return }
        link.sendFeature(packet, completion: completion)
    }
    func cancelClipboard() { for link in links.values { link.cancelClipboard() } }
    func send(_ message: ClipMessage) { guard selected || groupClipboard else { return }; for link in links.values where link.ready { link.send(message) } }
}
