// Offline prototype. Keep outside the app target until a file-only listener exists.
import Foundation
import CryptoKit
import CoreImage

final class SingleFileInvite {
    struct Payload: Codable {
        let version: Int
        let transfer: UUID
        let secret: Data
        func proof(for challenge: Data) -> Data {
            let input = Data(("NearClip single file v1/" + transfer.uuidString).utf8) + challenge
            return Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: secret)))
        }
    }

    private let lock = NSLock()
    private var payload: Payload?
    private let deadline: ContinuousClock.Instant
    init(transfer: UUID, now: ContinuousClock.Instant = .now) {
        payload = Payload(version: 1, transfer: transfer, secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
        deadline = now.advanced(by: .seconds(120))
    }
    func encoded(now: ContinuousClock.Instant = .now) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard now < deadline, let payload else { self.payload = nil; return nil }
        return try JSONEncoder().encode(payload)
    }
    func qrImage() throws -> CIImage? {
        guard let data = try encoded() else { return nil }
        return CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": data, "inputCorrectionLevel": "M"])?.outputImage
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        payload = nil
    }
    // A future sender must create a fresh random challenge per connection and
    // verify the selected file and the user's confirmation before consuming.
    func consume(transfer: UUID, challenge: Data, proof: Data, now: ContinuousClock.Instant = .now) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard now < deadline else { payload = nil; return false }
        guard let payload, payload.transfer == transfer, challenge.count == 32 else { return false }
        let input = Data(("NearClip single file v1/" + transfer.uuidString).utf8) + challenge
        guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: input, using: SymmetricKey(data: payload.secret)) else { return false }
        self.payload = nil
        return true
    }
}
