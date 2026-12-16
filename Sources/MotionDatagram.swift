import CryptoKit
import Darwin
import Foundation
import Network

// Reliable feature numbers include clicks, keys and control boundaries.
// A datagram can only deliver the very next move, never jump a missing event.
struct MotionOrder {
    private(set) var reliable: UInt64 = 0
    private(set) var delivered: UInt64 = 0
    mutating func preview(_ sequence: UInt64) -> Bool {
        guard sequence == delivered + 1, sequence - reliable <= 32 else { return false }
        delivered = sequence
        return true
    }
    mutating func nextReliable() -> Bool {
        reliable += 1
        guard reliable > delivered else { return false }
        delivered = reliable
        return true
    }
}

struct MotionCodec {
    private let key: SymmetricKey
    init(session: SymmetricKey, sender: String) {
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: session, salt: Data("NearClip motion v1".utf8),
                                      info: Data(sender.utf8), outputByteCount: 32)
    }
    func seal(_ data: Data, sequence: UInt64) throws -> Data {
        var body = withUnsafeBytes(of: sequence.bigEndian) { Data($0) }
        body.append(data)
        return try ChaChaPoly.seal(body, using: key).combined
    }
    func open(_ data: Data) -> (UInt64, FeaturePacket)? {
        guard data.count <= 1200,
              let body = try? ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: key),
              body.count > 8, let packet = try? FeaturePacket.decode(Data(body.dropFirst(8))),
              let mouse = packet.mouse, mouse.kind == .input, mouse.action == .move,
              mouse.flags == 0, mouse.motionSentAt != nil else { return nil }
        let number = body.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return (number, packet)
    }
}

// Use the authenticated TCP route's IPv4 endpoints. All other paths keep TCP.
// A connected datagram socket accepts only the negotiated address and port.
final class MotionDatagram {
    private let fd: Int32
    private let outgoing: MotionCodec
    private let incoming: MotionCodec
    private var address: sockaddr_in
    private var source: DispatchSourceRead?
    let port: UInt16
    private(set) var connected = false
    var receive: ((UInt64, FeaturePacket) -> Void)?

    private static func ipv4(_ endpoint: NWEndpoint?) -> sockaddr_in? {
        guard case .hostPort(.ipv4(let ip), _) = endpoint else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        _ = withUnsafeMutableBytes(of: &addr.sin_addr) { ip.rawValue.copyBytes(to: $0) }
        return addr
    }
    init?(path: NWPath?, session: SymmetricKey, local: String, remote: String) {
        guard var here = Self.ipv4(path?.localEndpoint), let there = Self.ipv4(path?.remoteEndpoint) else { return nil }
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return nil }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &here) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, size) == 0 && getsockname(socket, $0, &size) == 0
            }
        }
        guard bound, fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { Darwin.close(socket); return nil }
        fd = socket
        port = UInt16(bigEndian: here.sin_port)
        address = there
        outgoing = MotionCodec(session: session, sender: local)
        incoming = MotionCodec(session: session, sender: remote)
    }
    func connect(port: UInt16) {
        guard source == nil, port >= 1024 else { return }
        address.sin_port = port.bigEndian
        let socket = fd
        let result = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { return }
        let read = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        read.setEventHandler { [weak self] in self?.drain() }
        read.setCancelHandler { Darwin.close(socket) }
        source = read
        connected = true
        read.resume()
    }
    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 1201)
        for _ in 0..<32 {
            let count = Darwin.recv(fd, &buffer, 1201, 0)
            guard count >= 0 else { return }
            if let (sequence, packet) = incoming.open(Data(buffer.prefix(count))) {
                receive?(sequence, packet)
            }
        }
    }
    func send(_ data: Data, sequence: UInt64) {
        guard connected, data.count <= 1164, let bytes = try? outgoing.seal(data, sequence: sequence) else { return }
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }
    deinit {
        if let source { source.cancel() } else { Darwin.close(fd) }
    }
}
