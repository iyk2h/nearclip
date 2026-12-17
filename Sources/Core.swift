import Foundation
import CryptoKit
import Security

enum ClipError: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
}

enum PairCode {
    static func create() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ClipError.invalid(ui("Couldn’t create a pairing code."))
        }
        return format(bytes.map { String(format: "%02X", $0) }.joined())
    }
    static func normalize(_ code: String) throws -> String {
        let clean = code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard clean.count == 32, clean.allSatisfy({ "0123456789ABCDEF".contains($0) }) else {
            throw ClipError.invalid(ui("Enter all 32 characters of the pairing code. Hyphens are optional."))
        }
        return clean
    }
    static func format(_ clean: String) -> String {
        stride(from: 0, to: clean.count, by: 4).map { n in
            let a = clean.index(clean.startIndex, offsetBy: n)
            let b = clean.index(a, offsetBy: min(4, clean.count - n))
            return String(clean[a..<b])
        }.joined(separator: "-")
    }
    static func key(_ code: String) throws -> SymmetricKey {
        let clean = try normalize(code)
        return SymmetricKey(data: SHA256.hash(data: Data(("NearClip pairing v1:" + clean).utf8)))
    }
    // A discovery hint, not the secret. A 128-bit random code makes guessing impractical.
    static func group(_ code: String) throws -> String {
        let normalized = try normalize(code)
        return SHA256.hash(data: Data(("NearClip discovery v1:" + normalized).utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

enum KeyStore {
    private static func run(_ operation: String, input: Data? = nil) throws -> (Int32, Data) {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/NearClipKeyStore")
        var own: SecCode?, ownStatic: SecStaticCode?, ownRequirement: SecRequirement?, requirementText: CFString?
        var helper: SecStaticCode?, required: SecRequirement?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &ownStatic) == errSecSuccess, let ownStatic,
              SecCodeCopyDesignatedRequirement(ownStatic, [], &ownRequirement) == errSecSuccess, let ownRequirement,
              SecRequirementCopyString(ownRequirement, [], &requirementText) == errSecSuccess, let requirementText else {
            throw ClipError.invalid(ui("Couldn’t verify the app signature."))
        }
        let text = requirementText as String
        guard text.contains("identifier \"dev.nearclip.mac\""), text.contains("certificate"), !text.contains("cdhash") else {
            throw ClipError.invalid(ui("Saving a pairing requires a stable signing identity."))
        }
        let helperRequirement = text.replacingOccurrences(of: "identifier \"dev.nearclip.mac\"", with: "identifier \"dev.nearclip.keystore\"")
        guard SecRequirementCreateWithString(helperRequirement as CFString, [], &required) == errSecSuccess,
              SecStaticCodeCreateWithPath(url as CFURL, [], &helper) == errSecSuccess, let helper,
              SecStaticCodeCheckValidity(helper, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), required) == errSecSuccess else {
            throw ClipError.invalid(ui("Couldn’t verify the keychain helper. Reinstall NearClip."))
        }
        let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = url; process.arguments = [operation]
        process.environment = [:]
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
        try stdin.fileHandleForWriting.close()
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        _ = try? stderr.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
    static func checkWithoutPrompt() -> Bool {
        guard let (status, _) = try? run("check") else { return false }
        return status == 0
    }
    static func loadCodes() throws -> [String] {
        let (status, data) = try run("load")
        if status == 2 { return [] }
        guard status == 0, let codes = try? PairingKeys.decode(data) else {
            throw ClipError.invalid(ui("Couldn’t read the pairing from Keychain. Error %1$@", "\(status)"))
        }
        return codes
    }
    static func saveCodes(_ codes: [String]) throws {
        let (status, _) = try run("save", input: try PairingKeys.encode(codes))
        guard status == 0 else { throw ClipError.invalid(ui("Couldn’t save the pairing. Error %1$@", "\(status)")) }
    }
}

struct ClipStamp: Codable, Comparable, Equatable {
    let counter: UInt64
    let device: String
    static func < (a: Self, b: Self) -> Bool {
        a.counter == b.counter ? a.device < b.device : a.counter < b.counter
    }
}

struct ClipPayload: Codable, Equatable {
    static let legacyMaxBytes = 20 * 1024 * 1024
    static let automaticLimit = 20 * 1024 * 1024
    static let maxBytes = 128 * 1024 * 1024
    let type: String // public.utf8-plain-text or public.png
    let data: Data
    var label: String { type == "public.png" ? ui("image") : ui("text") }
    func validate() throws {
        guard data.count <= Self.maxBytes, !data.isEmpty else { throw ClipError.invalid(ui("Clipboard items can be up to 128 MiB.")) }
        guard type == "public.png" || type == "public.utf8-plain-text" else { throw ClipError.invalid(ui("This clipboard format isn’t supported.")) }
        if type == "public.utf8-plain-text", String(data: data, encoding: .utf8) == nil {
            throw ClipError.invalid(ui("Couldn’t read the text."))
        }
    }
}

struct ClipMessage: Codable {
    let id: UUID
    let stamp: ClipStamp
    let payload: ClipPayload
}

struct Hello: Codable {
    let version: Int
    let device: String
    let name: String
    let nonce: Data
    var syncPort: UInt16? = nil
    var ephemeralKey: Data? = nil
    static func make(device: String, name: String, syncPort: UInt16? = nil, ephemeralKey: Data? = nil) -> Hello {
        let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        return Hello(version: 1, device: device, name: String(name.prefix(80)), nonce: nonce, syncPort: syncPort, ephemeralKey: ephemeralKey)
    }
    static func makeWithEphemeral(device: String, name: String, syncPort: UInt16? = nil) -> (Hello, Curve25519.KeyAgreement.PrivateKey) {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        return (make(device: device, name: name, syncPort: syncPort, ephemeralKey: ephemeral.publicKey.rawRepresentation), ephemeral)
    }
    func validate() throws {
        guard version == 1, UUID(uuidString: device) != nil, !name.isEmpty, name.utf8.count <= 320, nonce.count == 32 else {
            throw ClipError.invalid(ui("Invalid connection format."))
        }
        if let ephemeralKey {
            guard ephemeralKey.count == 32, (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralKey)) != nil else {
                throw ClipError.invalid(ui("Invalid connection format."))
            }
        }
    }
}

struct Envelope: Codable {
    let sequence: UInt64
    let kind: String // ready, clip, ping
    let clip: ClipMessage?
    let clock: UInt64?
    var features: [String]? = nil
    var osMajor: Int? = nil
    var app: AppVersion? = nil
    var data: Data? = nil
}

// Fresh nonces and optional ephemeral X25519 keys bind every connection to a
// unique session key. Directional keys, deterministic counter nonces, and monotonic
// encrypted sequence numbers prevent reflection, replay, and retroactive decryption.
final class SessionCipher {
    static let maxSessionFrames: UInt64 = 1 << 30
    private let outgoing: SymmetricKey
    private let incoming: SymmetricKey
    private let outgoingNoncePrefix: Data?
    private let incomingNoncePrefix: Data?
    let hasForwardSecrecy: Bool
    let derivedSecret: SymmetricKey
    private var sendSequence: UInt64 = 0
    private var receiveSequence: UInt64 = 0
    private let outboundEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()
    private let inboundDecoder = JSONDecoder()

    init(secret: SymmetricKey, local: Hello, remote: Hello, ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey? = nil) throws {
        try local.validate(); try remote.validate()
        guard local.device != remote.device else { throw ClipError.invalid(ui("Choose a different device to connect.")) }
        let transcriptEncoder = JSONEncoder(); transcriptEncoder.outputFormatting = [.sortedKeys]
        if let ephemeralPrivate, let localKey = local.ephemeralKey, let remoteKey = remote.ephemeralKey,
           localKey == ephemeralPrivate.publicKey.rawRepresentation {
            let peerPublic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteKey)
            let shared = try ephemeralPrivate.sharedSecretFromKeyAgreement(with: peerPublic)
            var ikmData = secret.withUnsafeBytes { Data($0) }
            ikmData.append(shared.withUnsafeBytes { Data($0) })
            let ikm = SymmetricKey(data: ikmData)
            let pair = [local, remote].sorted { $0.device < $1.device }
            var transcript = Data("NearClip session v2".utf8)
            for h in pair { transcript.append(try transcriptEncoder.encode(h)) }
            let salt = Data(SHA256.hash(data: transcript))
            outgoing = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                info: Data(("NearClip sender:" + local.device).utf8), outputByteCount: 32)
            incoming = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                info: Data(("NearClip sender:" + remote.device).utf8), outputByteCount: 32)
            outgoingNoncePrefix = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                info: Data(("NearClip nonce:" + local.device).utf8), outputByteCount: 4).withUnsafeBytes { Data($0) }
            incomingNoncePrefix = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                info: Data(("NearClip nonce:" + remote.device).utf8), outputByteCount: 4).withUnsafeBytes { Data($0) }
            derivedSecret = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                info: Data("NearClip input-base".utf8), outputByteCount: 32)
            hasForwardSecrecy = true
        } else {
            // Legacy Build 79-92 / Windows fallback: strip ephemeralKey so both peers hash identical v1 transcripts.
            var legacyLocal = local; legacyLocal.ephemeralKey = nil
            var legacyRemote = remote; legacyRemote.ephemeralKey = nil
            let pair = [legacyLocal, legacyRemote].sorted { $0.device < $1.device }
            var transcript = Data("NearClip session v1".utf8)
            for h in pair { transcript.append(try transcriptEncoder.encode(h)) }
            let salt = Data(SHA256.hash(data: transcript))
            outgoing = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt,
                info: Data(("NearClip sender:" + local.device).utf8), outputByteCount: 32)
            incoming = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt,
                info: Data(("NearClip sender:" + remote.device).utf8), outputByteCount: 32)
            outgoingNoncePrefix = nil
            incomingNoncePrefix = nil
            derivedSecret = secret
            hasForwardSecrecy = false
        }
    }
    private static func counterNonce(prefix: Data, sequence: UInt64) throws -> AES.GCM.Nonce {
        var bytes = Data(capacity: 12)
        bytes.append(prefix)
        var be = sequence.bigEndian
        withUnsafeBytes(of: &be) { bytes.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: bytes)
    }
    func seal(kind: String, clip: ClipMessage? = nil, clock: UInt64? = nil, features: [String]? = nil, data: Data? = nil, app: AppVersion? = nil) throws -> Data {
        let envelope = Envelope(sequence: sendSequence + 1, kind: kind, clip: clip, clock: clock, features: features, osMajor: kind == "ready" ? DockSwipeAdapter.systemMajor : nil, app: app, data: data)
        let data = try encrypt(envelope)
        sendSequence += 1
        return data
    }
    // PeerLink serializes outbound frames. Consume this sequence only at socket submission.
    func prepareClipboard(_ clip: ClipMessage, offset: Int? = nil) throws -> Data {
        if let offset {
            let body = try BulkBlock.clipboard(clip, offset: offset).encoded()
            return try encrypt(Envelope(sequence: sendSequence + 1, kind: "bulk", clip: nil, clock: nil, data: body))
        }
        return try encrypt(Envelope(sequence: sendSequence + 1, kind: "clip", clip: clip, clock: nil))
    }
    func commitClipboard() { sendSequence += 1 }
    private func encrypt(_ envelope: Envelope) throws -> Data {
        guard envelope.sequence <= Self.maxSessionFrames else { throw ClipError.invalid(ui("Session limit reached. Reconnecting.")) }
        let plain: Data
        if envelope.kind == "bulk", let body = envelope.data {
            // NUL distinguishes this format from JSON inside the authenticated ciphertext.
            var buf = Data(capacity: 9 + body.count)
            buf.append(0)
            withUnsafeBytes(of: envelope.sequence.bigEndian) { buf.append(contentsOf: $0) }
            buf.append(body)
            plain = buf
        } else {
            plain = try outboundEncoder.encode(envelope)
        }
        let sealed: AES.GCM.SealedBox
        if let prefix = outgoingNoncePrefix {
            sealed = try AES.GCM.seal(plain, using: outgoing, nonce: Self.counterNonce(prefix: prefix, sequence: envelope.sequence))
        } else {
            sealed = try AES.GCM.seal(plain, using: outgoing)
        }
        guard let combined = sealed.combined else { throw ClipError.invalid(ui("Encryption failed.")) }
        return combined
    }
    func open(_ data: Data, allowBulk: Bool = false) throws -> Envelope {
        let expectedSequence = receiveSequence + 1
        guard expectedSequence <= Self.maxSessionFrames else { throw ClipError.invalid(ui("Session limit reached. Reconnecting.")) }
        let box = try AES.GCM.SealedBox(combined: data)
        if let prefix = incomingNoncePrefix {
            let expectedNonce = try Self.counterNonce(prefix: prefix, sequence: expectedSequence)
            guard Data(box.nonce) == Data(expectedNonce) else { throw ClipError.invalid(ui("Duplicate or out-of-order message.")) }
        }
        let plain = try AES.GCM.open(box, using: incoming)
        let envelope: Envelope
        if plain.first == 0 {
            guard allowBulk, plain.count > 9, plain.count <= 9 + BulkBlock.maxEncodedSize else {
                throw ClipError.invalid(ui("Invalid sharing message."))
            }
            let sequence = plain.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt64.self).bigEndian }
            envelope = Envelope(sequence: sequence, kind: "bulk", clip: nil, clock: nil, data: plain.dropFirst(9))
        } else {
            envelope = try inboundDecoder.decode(Envelope.self, from: plain)
            guard envelope.kind != "bulk" else { throw ClipError.invalid(ui("Invalid sharing message.")) }
        }
        guard envelope.sequence == expectedSequence else { throw ClipError.invalid(ui("Duplicate or out-of-order message.")) }
        receiveSequence = envelope.sequence
        return envelope
    }
}

enum Framing {
    static let maxFrame = 29 * 1024 * 1024
    static func encode(_ body: Data) throws -> Data {
        guard !body.isEmpty, body.count <= maxFrame else { throw ClipError.invalid(ui("Transfer exceeds the size limit.")) }
        var length = UInt32(body.count).bigEndian
        var frame = Data(capacity: 4 + body.count)
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }
    static func length(_ header: Data, limit: Int = maxFrame) throws -> Int {
        guard header.count == 4 else { throw ClipError.invalid(ui("Invalid transfer header.")) }
        let n = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard n > 0, n <= limit else { throw ClipError.invalid(ui("Transfer exceeds the size limit.")) }
        return Int(n)
    }
}

// Input frames have a much smaller limit than clipboard frames. One receive
// callback can hold several frames, but never an unbounded peer-supplied buffer.
struct InputFrameBuffer {
    static let frameLimit = 4096
    static let chunkLimit = 64 * 1024
    private var bytes = Data()
    var pendingBytes: Int { bytes.count }
    mutating func append(_ chunk: Data) throws -> [Data] {
        guard chunk.count <= Self.chunkLimit else { throw ClipError.invalid(ui("Input packet exceeds the size limit.")) }
        bytes.append(chunk)
        var offset = 0
        var frames: [Data] = []
        while bytes.count - offset >= 4 {
            let size = try Framing.length(bytes.subdata(in: offset..<(offset + 4)), limit: Self.frameLimit)
            guard bytes.count - offset - 4 >= size else { break }
            frames.append(bytes.subdata(in: (offset + 4)..<(offset + 4 + size)))
            offset += 4 + size
        }
        if offset == bytes.count { bytes.removeAll(keepingCapacity: true) }
        else if offset > 0 { bytes = Data(bytes.dropFirst(offset)) }
        return frames
    }
}

// Legacy Keychain data is exactly one 32-byte record. Updating the single
// item atomically keeps secrets out of preferences, logs and disk caches.
enum PairingKeys {
    static func encode(_ codes: [String]) throws -> Data {
        guard (1...64).contains(codes.count) else { throw ClipError.invalid(ui("Save up to 64 devices. Forget a device to add another.")) }
        let values = try codes.map(PairCode.normalize)
        guard Set(values).count == values.count else { throw CocoaError(.fileWriteUnknown) }
        return Data(values.joined().utf8)
    }
    static func decode(_ data: Data) throws -> [String] {
        guard !data.isEmpty, data.count <= 2048, data.count % 32 == 0 else { throw CocoaError(.fileReadCorruptFile) }
        let values = try stride(from: 0, to: data.count, by: 32).map {
            PairCode.format(try PairCode.normalize(String(decoding: data[$0..<$0+32], as: UTF8.self)))
        }
        guard try encode(values) == data else { throw CocoaError(.fileReadCorruptFile) }
        return values
    }
}

struct SavedComputer: Codable {
    var name: String
    var device: String?
    var route: DirectPeer?
    var port: UInt16
    var mapping: Int?
    var windows: Bool?
    var consent: Data?
    var layout: Data?
}
