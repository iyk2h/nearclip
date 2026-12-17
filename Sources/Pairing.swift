import Foundation
import Network
import CryptoKit
import os

struct PairingReveal: Codable {
    let hello: Hello
    let publicKey: Data
    func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
    func commitment() throws -> Data { Data(SHA256.hash(data: try encoded())) }
}

// Commit both ephemeral keys and nonces before revealing either. This prevents
// adapting a key to the other side's revealed key while searching for a matching SAS.
final class PairingAgreement {
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    let local: PairingReveal
    init(device: String, name: String, syncPort: UInt16? = nil) {
        local = PairingReveal(hello: Hello.make(device: device, name: name, syncPort: syncPort), publicKey: privateKey.publicKey.rawRepresentation)
    }
    func finish(remote: PairingReveal, commitment: Data) throws -> (code: String, digits: String, cipher: SessionCipher) {
        try remote.hello.validate()
        guard remote.hello.device != local.hello.device, remote.publicKey.count == 32,
              commitment.count == 32, try remote.commitment() == commitment else {
            throw ClipError.invalid(ui("Pairing failed. Try again."))
        }
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: remote.publicKey))
        var transcript = Data("NearClip numeric pairing v1".utf8)
        for reveal in [local, remote].sorted(by: { $0.hello.device < $1.hello.device }) { transcript.append(try reveal.encoded()) }
        let salt = Data(SHA256.hash(data: transcript))
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
            sharedInfo: Data("persistent pairing secret".utf8), outputByteCount: 16)
        let code = PairCode.format(key.withUnsafeBytes { Data($0) }.map { String(format: "%02X", $0) }.joined())
        let sas = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
            sharedInfo: Data("human comparison only".utf8), outputByteCount: 4)
        let number = sas.withUnsafeBytes { Data($0) }.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000
        let digits = String(format: "%06u", number)
        let cipher = try SessionCipher(secret: PairCode.key(code), local: local.hello, remote: remote.hello)
        return (code, digits, cipher)
    }
}

private struct PairingCommit: Codable { let version: Int; let hash: Data }

final class PairingLink {
    let connection: NWConnection
    let agreement: PairingAgreement
    let expected: String?
    private var remoteCommitment: Data?
    private var remote: PairingReveal?
    private var cipher: SessionCipher?
    private var code: String?
    private var localConfirmed = false
    private var confirmationSent = false
    private var remoteConfirmed = false
    private var finished = false
    private var closed = false
    private var preCommitDeadline: Timer?
    private var deadline: Timer?
    var preCommitTimeout: TimeInterval = 10
    var onVerify: ((String, String, @escaping (Bool) -> Void) -> Void)?
    var onIdentity: ((String) -> Void)?
    var onPaired: ((String, String) -> Void)?
    var onStatus: ((String) -> Void)?
    var onClose: ((Bool) -> Void)?
    var onRoute: ((DirectPeer) -> Void)?

    static func normalizeHost(_ raw: String) -> String {
        let noZone = String(raw.split(separator: "%", maxSplits: 1).first ?? "")
        if noZone.lowercased().hasPrefix("::ffff:") {
            return String(noZone.dropFirst(7))
        }
        return noZone
    }

    init(connection: NWConnection, device: String, name: String, expected: String? = nil, syncPort: UInt16? = nil) {
        self.connection = connection; self.expected = expected
        agreement = PairingAgreement(device: device, name: name, syncPort: syncPort)
    }
    func start() {
        let deadline = Timer(timeInterval: 120, repeats: false) { [weak self] _ in self?.close() }
        deadline.tolerance = 1.0
        self.deadline = deadline; RunLoop.main.add(deadline, forMode: .common)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                let preCommit = Timer(timeInterval: preCommitTimeout, repeats: false) { [weak self] _ in
                    guard let self, self.remoteCommitment == nil else { return }
                    self.close()
                }
                preCommit.tolerance = 0.5
                self.preCommitDeadline = preCommit
                RunLoop.main.add(preCommit, forMode: .common)
                do {
                    try self.send(JSONEncoder().encode(PairingCommit(version: 1, hash: self.agreement.local.commitment())))
                    self.readFrame()
                } catch { self.close() }
            case .waiting(let error):
                self.onStatus?(NearbyPairing.failureMessage(error))
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        connection.start(queue: .main)
    }
    func close() {
        guard !closed else { return }; closed = true
        preCommitDeadline?.invalidate(); preCommitDeadline = nil
        deadline?.invalidate(); deadline = nil
        connection.stateUpdateHandler = nil; connection.cancel()
        onClose?(finished); onClose = nil; onVerify = nil; onPaired = nil; onStatus = nil
    }
    private func send(_ body: Data, completion: (() -> Void)? = nil) throws {
        guard body.count <= 4096 else { throw ClipError.invalid(ui("Pairing message exceeds the size limit.")) }
        connection.send(content: try Framing.encode(body), completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.close() } else { completion?() }
        })
    }
    private func read(_ size: Int, partial: Data = Data(), done: @escaping (Data) -> Void) {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: size - partial.count, maximumLength: size - partial.count) { [weak self] bytes, _, complete, error in
            guard let self, !self.closed else { return }
            var all = partial; if let bytes { all.append(bytes) }
            if all.count == size { done(all) }
            else if complete || error != nil { self.close() }
            else { self.read(size, partial: all, done: done) }
        }
    }
    private func readFrame() {
        read(4) { [weak self] header in
            guard let self else { return }
            do {
                let n = try Framing.length(header, limit: 4096)
                self.read(n) { [weak self] body in
                    guard let self else { return }
                    do { try self.handle(body); self.readFrame() } catch { self.close() }
                }
            } catch { self.close() }
        }
    }
    private func handle(_ body: Data) throws {
        if remoteCommitment == nil {
            let commit = try JSONDecoder().decode(PairingCommit.self, from: body)
            guard commit.version == 1, commit.hash.count == 32 else { throw ClipError.invalid(ui("Unsupported connection method.")) }
            preCommitDeadline?.invalidate(); preCommitDeadline = nil
            remoteCommitment = commit.hash
            try send(agreement.local.encoded()); return
        }
        if remote == nil {
            let reveal = try JSONDecoder().decode(PairingReveal.self, from: body)
            if let expected, reveal.hello.device != expected { throw ClipError.invalid(ui("This isn’t the Mac you selected.")) }
            let result = try agreement.finish(remote: reveal, commitment: remoteCommitment!)
            remote = reveal; code = result.code; cipher = result.cipher
            onVerify?(reveal.hello.name, result.digits, { [weak self] accepted in self?.confirm(accepted) })
            return
        }
        guard let cipher, !remoteConfirmed else { throw ClipError.invalid(ui("Invalid pairing confirmation.")) }
        let message = try cipher.open(body)
        guard message.kind == "pair-confirm", message.clip == nil else { throw ClipError.invalid(ui("Invalid pairing confirmation.")) }
        remoteConfirmed = true; completeIfConfirmed()
    }
    private func confirm(_ accepted: Bool) {
        guard !closed, !finished, !localConfirmed, let cipher else { return }
        guard accepted else { close(); return }
        localConfirmed = true
        do {
            try send(cipher.seal(kind: "pair-confirm")) { [weak self] in
                self?.confirmationSent = true; self?.completeIfConfirmed()
            }
        } catch { close() }
    }
    private func completeIfConfirmed() {
        guard !closed, !finished, localConfirmed, confirmationSent, remoteConfirmed, let code, let remote else { return }
        finished = true
        if let port = remote.hello.syncPort, port > 0,
           case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint {
            onRoute?(DirectPeer(host: Self.normalizeHost(String(describing: host)), port: port, device: remote.hello.device))
        }
        onIdentity?(remote.hello.device)
        onPaired?(code, remote.hello.name)
        // Keep the stream alive long enough for the peer to consume our confirmation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.close() }
    }
}

struct NearbyMac { let device: String; let name: String; let endpoint: NWEndpoint? }

final class NearbyPairing {
    private let logger = Logger(subsystem: "dev.nearclip.mac", category: "pairing")
    static let serviceType = LocalTransport.serviceType
    let device: String
    let name: String
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var beacon: PairingBeacon?
    private var macs: [NearbyMac] = []
    private var pcs: [String: (name: String, seen: TimeInterval)] = [:]
    func isPC(_ id: String) -> Bool { pcs[id] != nil }
    private func refreshList() {
        let now = ProcessInfo.processInfo.systemUptime
        pcs = pcs.filter { now - $0.value.seen < 15 }
        candidates = macs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        candidates += pcs.map { NearbyMac(device: $0.key, name: $0.value.name, endpoint: nil) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        onCandidates?(candidates)
    }
    private var timer: Timer?
    private var active: PairingLink?
    private var running = false
    private var lastIncoming = Date.distantPast
    private(set) var candidates: [NearbyMac] = []
    var onCandidates: (([NearbyMac]) -> Void)?
    var onVerify: ((String, String, @escaping (Bool) -> Void) -> Void)?
    var onIdentity: ((String) -> Void)?
    var onPaired: ((String, String) -> Void)?
    var onStatus: ((String) -> Void)?
    var onEnded: (() -> Void)?
    var busy: Bool { active != nil }
    var syncPort: UInt16?
    var invitationDeadline: Date?
    private var accepting: Bool { running && (invitationDeadline.map { Date() < $0 } ?? true) }
    var onListening: ((UInt16) -> Void)?
    var onRoute: ((DirectPeer) -> Void)?
    private let discovery: Bool
    init(device: String, name: String, discovery: Bool = true) { self.device = device; self.name = name; self.discovery = discovery }
    func start() {
        guard !running else { return }; running = true; openServices()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.openServices() }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    func stop() {
        endDiscovery()
        active?.close(); active = nil
    }
    // Close the unauthenticated entry point while allowing an approved handshake to drain.
    func endDiscovery() {
        running = false; timer?.invalidate(); timer = nil
        listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil
        browser?.stateUpdateHandler = nil; browser?.cancel(); browser = nil
        beacon = nil; macs = []; pcs = [:]
        candidates = []; onCandidates?([])
    }
    var listeningPort: UInt16? { listener?.port?.rawValue }
    func refreshDiscovery() {
        guard running, !busy else { return }
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil
        macs = []
        refreshList()
        openServices()
    }
    private func openServices() {
        guard running else { return }
        if listener == nil {
            do {
                let server = try NWListener(using: LocalTransport.parameters()); listener = server
                var shortName = ""
                for c in name { if (shortName + String(c)).utf8.count > 20 { break }; shortName.append(c) }
                if discovery { server.service = NWListener.Service(name: "pair-" + shortName + "#" + device, type: Self.serviceType) }
                server.newConnectionHandler = { [weak self] connection in
                    guard let self, self.accepting, self.active == nil, Date().timeIntervalSince(self.lastIncoming) > 2 else { connection.cancel(); return }
                    self.lastIncoming = Date(); self.attach(connection)
                }
                server.stateUpdateHandler = { [weak self, weak server] state in
                    guard let self, let server, self.listener === server, self.running else { return }
                    if case .ready = state, let port = server.port { self.onListening?(port.rawValue) }
                    if case .failed(let error) = state {
                        self.logger.error("Pairing listener failed: \(String(describing: error), privacy: .public)")
                        self.onStatus?(Self.failureMessage(error)); server.cancel(); self.listener = nil
                    }
                }
                server.start(queue: .main)
            } catch { onStatus?((error as? NWError).map(Self.failureMessage) ?? NetworkNotice.recovering.message) }
        }
        if discovery && beacon == nil {
            beacon = PairingBeacon { [weak self] probe in
                guard let self, self.accepting, let port = self.listener?.port else { return nil }
                let id = "pc-" + probe.session.uuidString
                guard self.pcs.count < 12 || self.pcs[id] != nil else { return nil }
                let changed = self.pcs[id]?.name != probe.name
                self.pcs[id] = (probe.name, ProcessInfo.processInfo.systemUptime)
                if changed {
                    self.logger.info("windows_discovery_received")
                    self.refreshList()
                }
                return .init(nearclip: "pair-mac-v1", nonce: probe.nonce, device: self.device, name: self.name, port: port.rawValue)
            }
        }
        if discovery && beacon == nil { logger.error("windows_discovery_bind_failed") }
        if pcs.values.contains(where: { ProcessInfo.processInfo.systemUptime - $0.seen >= 15 }) { refreshList() }
        if discovery && browser == nil {
            let finder = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."), using: LocalTransport.parameters())
            browser = finder
            finder.browseResultsChangedHandler = { [weak self, weak finder] results, _ in
                guard let self, let finder, self.browser === finder, self.running else { return }
                var found: [String: NearbyMac] = [:]
                for result in results {
                    guard case .service(let service, _, _, _) = result.endpoint, service.hasPrefix("pair-"), service.count > 42 else { continue }
                    let hashIndex = service.index(service.endIndex, offsetBy: -37)
                    guard service[hashIndex] == "#" else { continue }
                    let device = String(service.suffix(36))
                    guard UUID(uuidString: device) != nil, device != self.device else { continue }
                    found[device] = NearbyMac(device: device, name: String(service.dropFirst(5).dropLast(37)), endpoint: result.endpoint)
                }
                self.macs = Array(found.values); self.refreshList()
                self.logger.info("Nearby Mac count: \(self.candidates.count, privacy: .public)")
            }
            finder.stateUpdateHandler = { [weak self, weak finder] state in
                guard let self, let finder, self.browser === finder else { return }
                switch state {
                case .failed(let error):
                    self.logger.error("Pairing browser failed: \(String(describing: error), privacy: .public)")
                    self.onStatus?(Self.failureMessage(error)); finder.cancel(); self.browser = nil
                case .waiting(let error): self.onStatus?(Self.failureMessage(error))
                case .ready: self.onStatus?(ui("Looking for nearby Macs. Open NearClip on the other Mac."))
                default: break
                }
            }
            finder.start(queue: .main)
        }
    }
    static func failureMessage(_ error: NWError) -> String {
        NetworkNotice.classify(error).message
    }
    func connect(device: String) {
        guard accepting, active == nil, let endpoint = candidates.first(where: { $0.device == device })?.endpoint else { return }
        attach(NWConnection(to: endpoint, using: LocalTransport.parameters()), expected: device)
    }
    func connectDirect(host: String, port: UInt16, expected: String? = nil) {
        guard accepting, active == nil, let port = NWEndpoint.Port(rawValue: port), !host.isEmpty else { return }
        attach(NWConnection(host: NWEndpoint.Host(host), port: port, using: LocalTransport.parameters()), expected: expected)
    }
    func cancel() { active?.close() }
    private func attach(_ connection: NWConnection, expected: String? = nil) {
        let link = PairingLink(connection: connection, device: device, name: name, expected: expected, syncPort: syncPort)
        link.onIdentity = { [weak self] in self?.onIdentity?($0) }
        link.onRoute = { [weak self] in self?.onRoute?($0) }
        link.onStatus = { [weak self, weak link] message in
            guard let self, self.active === link else { return }
            self.onStatus?(message)
        }
        active = link; onStatus?(ui("Preparing the code for both Macs."))
        link.onVerify = { [weak self] name, digits, reply in self?.onVerify?(name, digits, reply) }
        link.onPaired = { [weak self] code, name in self?.onPaired?(code, name) }
        link.onClose = { [weak self, weak link] succeeded in
            guard let self, self.active === link else { return }
            self.active = nil; self.onEnded?()
            if !succeeded { self.onStatus?(ui("Pairing cancelled. Try again on both Macs.")) }
        }
        link.start()
    }
}

// Windows initiates TCP. A short-lived UDP exchange also works on LANs
// where the access point filters Bonjour. It never approves a pairing.
final class PairingBeacon {
    static let port: UInt16 = 45873
    private let source: DispatchSourceRead
    struct Probe: Codable { let nearclip: String; let session: UUID; let nonce: UUID; let name: String }
    struct Reply: Encodable { let nearclip: String; let nonce: UUID; let device: String; let name: String; let port: UInt16 }
    init?(port: UInt16 = PairingBeacon.port, loopback: Bool = false,
          respond: @escaping (Probe) -> Reply?) {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = loopback ? inet_addr("127.0.0.1") : INADDR_ANY
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); return nil }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setCancelHandler { close(fd) }
        var reset = ProcessInfo.processInfo.systemUptime
        var budget = 32
        source.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 513)
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &from) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sender in
                    for _ in 0..<16 {
                        let n = recvfrom(fd, &bytes, 513, 0, sender, &length)
                        if n < 0 { break }
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - reset >= 1 { reset = now; budget = 32 }
                        guard n > 0, n <= 512, budget > 0,
                              let probe = try? JSONDecoder().decode(Probe.self, from: Data(bytes.prefix(n))),
                              probe.nearclip == "find-pc-v1", !probe.name.isEmpty, probe.name.utf8.count <= 64,
                              probe.name.rangeOfCharacter(from: .controlCharacters) == nil,
                              let reply = respond(probe), let data = try? JSONEncoder().encode(reply) else { continue }
                        budget -= 1
                        _ = data.withUnsafeBytes { sendto(fd, $0.baseAddress, data.count, 0, sender, length) }
                    }
                }
            }
        }
        source.resume()
    }
    deinit { source.cancel() }
}

// Reserve a different port for each new session. The invitation socket may
// still be draining its final confirmation when Windows dials the sync port.
final class SyncPortReservation {
    private let fd: Int32
    let port: UInt16
    init?() {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return nil }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(length); address.sin_family = sa_family_t(AF_INET)
        let reserved = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, length) == 0 && getsockname(socketFD, $0, &length) == 0
            }
        }
        guard reserved, address.sin_port != 0 else { close(socketFD); return nil }
        fd = socketFD; port = UInt16(bigEndian: address.sin_port)
    }
    deinit { close(fd) }
}
