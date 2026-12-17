import Foundation
import Network

// Isolated peer for the .NET client. Never opens the user's pairing store.
@main struct InteropResponder {
    static func main() throws {
        let parameters = LocalTransport.parameters()
        parameters.requiredInterfaceType = .loopback
        let server = try NWListener(using: parameters)
        let device = UUID().uuidString
        let name = "테스트 / MacBook\u{00a0}Pro 🖥"
        var pair: PairingLink?
        var transport: LocalTransport?
        func line(_ text: String) { print(text); fflush(stdout) }
        let beacon = PairingBeacon(loopback: true) { probe in
            guard let port = server.port else { return nil }
            return .init(nearclip: "pair-mac-v1", nonce: probe.nonce, device: device, name: name, port: port.rawValue)
        }
        precondition(beacon != nil)
        server.stateUpdateHandler = { state in
            if case .ready = state, let port = server.port { withExtendedLifetime(beacon) { line(String(port.rawValue)) } }
        }
        server.newConnectionHandler = { connection in
            guard pair == nil else { connection.cancel(); return }
            server.cancel()
            let link = PairingLink(connection: connection, device: device, name: name, syncPort: 12345)
            pair = link
            link.onVerify = { _, digits, reply in line(digits); reply(true) }
            link.onPaired = { code, _ in
                let t = try! LocalTransport(code: code, device: device, name: name, discovery: false)
                transport = t
                // The OS chooses a free test port after pairing.
                t.onListening = { line(String($0.rawValue)) }
                let worker = FileTransferWorker()
                let file = URL(fileURLWithPath: CommandLine.arguments[1])
                worker.send = { id, f, done in t.sendFeature(FeaturePacket(file: f), to: id, completion: done) }
                worker.onOffer = { id, f in
                    guard f.size == 345678 else { exit(2) }
                    worker.onComplete = { url in
                        if url != nil {
                            DispatchQueue.main.async { try! worker.offer(url: file, to: id) }
                        } else { line("verified") }
                    }
                    worker.accept(id: f.id, destination: file)
                }
                t.onFeature = { id, packet in
                    if let f = packet.file { worker.receive(f, from: id) }
                    else { t.sendFeature(packet, to: id) }
                }
                t.onClip = { msg in
                    t.send(ClipMessage(id: UUID(), stamp: ClipStamp(counter: msg.stamp.counter+1, device: device), payload: msg.payload))
                }
                t.start()
            }
            link.start()
        }
        server.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now()+45) { transport?.stop(); exit(1) }
        dispatchMain()
    }
}
