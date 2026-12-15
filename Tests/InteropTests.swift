import Foundation
import CryptoKit

func fileInteropTests() throws {
    struct Vector: Decodable {
        let sender: Hello, recipient: Hello, key: Data, frames: [Data]
    }
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("protocol/file-v1.json")
    let v = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: path))
    let cipher = try SessionCipher(secret: SymmetricKey(data: v.key), local: v.recipient, remote: v.sender)
    let messages = try v.frames.map { frame -> Envelope in
        let length = try Framing.length(frame.prefix(4))
        try Check.that(frame.count == length + 4, "portable frame length")
        return try cipher.open(Data(frame.dropFirst(4)), allowBulk: true)
    }
    try Check.that(messages.count == 4 && messages[0].features == ["files-v1", "binary-bulk-v1", "file-resume-v1"], "file-only peer needs no mouse or keyboard")
    let offer = try FeaturePacket.decode(messages[1].data!).file!
    let block = try BulkBlock.decode(messages[2].data!)
    let finish = try FeaturePacket.decode(messages[3].data!).file!
    guard case .file(let id, 0, false) = block.header else { throw ClipError.invalid("invalid interop file block") }
    try Check.that(offer.id == id && offer.name == "한글.bin" && offer.resumable == true && finish.id == id &&
                   finish.digest == Data(SHA256.hash(data: block.bytes)), "Node encrypted file vector matches Swift including Unicode and digest")
    try Check.rejects("portable fixture replay") { _ = try cipher.open(Data(v.frames[0].dropFirst(4))) }
}

func inviteTests() throws {
    let id = UUID(), invite = SingleFileInvite(transfer: id)
    let challenge = Data(repeating: 0x11, count: 32)
    guard let raw = try invite.encoded() else { throw ClipError.invalid("Missing invitation") }
    let scanned = try JSONDecoder().decode(SingleFileInvite.Payload.self, from: raw)
    let proof = scanned.proof(for: challenge)
    try Check.that(try invite.qrImage() != nil && scanned.version == 1 && scanned.secret.count == 32, "render temporary QR without pairing credentials")
    try Check.that(!invite.consume(transfer: UUID(), challenge: challenge, proof: proof), "QR cannot claim another file")
    try Check.that(!invite.consume(transfer: id, challenge: Data(repeating: 0, count: 32), proof: proof), "QR proof bound to challenge")
    try Check.that(invite.consume(transfer: id, challenge: challenge, proof: proof), "one valid file claim")
    try Check.that(try invite.encoded() == nil && !invite.consume(transfer: id, challenge: challenge, proof: proof), "no QR replay")
    let expired = SingleFileInvite(transfer: id, now: .now.advanced(by: .seconds(-121)))
    try Check.that(try expired.encoded() == nil, "QR expires after two minutes")
    let cancelled = SingleFileInvite(transfer: id)
    cancelled.cancel()
    try Check.that(try cancelled.encoded() == nil, "cancelled QR disappears")
}
