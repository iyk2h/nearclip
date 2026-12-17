import Carbon
import Compression
import Foundation

struct ConnectedPeer {
    let device: String
    let name: String
    let connection: UUID
    let features: Set<String>
    var appVersion: AppVersion? = nil
    var osMajor: Int? = nil
    var inputReady: Bool = true
    var inputSession: UUID? = nil
    var inputFailure: String? = nil
}

enum SharingFeature {
    static let compressedFiles = "file-lz4-raw-v1"
    static let resume = "file-resume-v1"
    static let files = "files-v1"
    static let bulk = "binary-bulk-v1"
    static let dragImage = "drag-image-v1"
    static let returnFileDrag = "return-file-drag-v1"
    static let fileDrag = "finder-drag-v1"
    static let mouse = "mouse-v1"
    static let keyboard = "keyboard-v1"
    static let securePointerEntry = "secure-pointer-entry-v1"
    static let keyboardResume = "keyboard-resume-v1"
    static let browserKeyboard = "browser-keyboard-v1"
    static let remoteSecureKeyboard = "remote-secure-keyboard-v1"
    static let secureDockSwipe = "secure-dock-swipe-v1"
    static let gestures = "dock-swipe-v1"
    static let inputChannel = "input-channel-v1"
    static let inputRecovery = "input-recovery-v1"
    static let motionUDP = "motion-udp-v1"
    static let inputMetrics = "input-metrics-v1"
    static let inputDiagnostics = "input-diagnostics-v1"
    static let idleUpdate = "idle-update-v1"
    static let dropReceipt = "drop-receipt-v1"
    static let inlineInput = "inline-input-v1"
    static let supported = [inlineInput, files, mouse, keyboard, inputChannel, inputRecovery, inputMetrics, inputDiagnostics, keyboardResume, securePointerEntry] + (DockSwipeAdapter.available ? [gestures, secureDockSwipe] : []) + [fileDrag, dragImage, returnFileDrag, browserKeyboard, remoteSecureKeyboard, idleUpdate, dropReceipt, bulk, resume, compressedFiles, motionUDP]
    static let maxPacket = 128 * 1024
}

struct DropReceipt: Codable {
    enum Outcome: String, Codable { case appAccepted, appDeclined, noTarget, savedToFolder, transferFailed, unconfirmed }
    let id: UUID
    let outcome: Outcome
}

// A delayed or duplicate receipt must not describe a different drop or a new peer.
struct PendingDropReceipts {
    private(set) var ids: [UUID] = []
    mutating func begin(_ id: UUID) {
        guard !ids.contains(id) else { return }
        if ids.count == 32 { ids.removeFirst() }
        ids.append(id)
    }
    mutating func finish(_ id: UUID) -> Bool {
        guard let i = ids.firstIndex(of: id) else { return false }
        ids.remove(at: i)
        return true
    }
}

struct FeaturePacket: Codable {
    var file: FilePacket? = nil
    var mouse: MousePacket? = nil
    var keyboard: KeyboardPacket? = nil
    var gesture: DockSwipePacket? = nil
    var dragImage: FilePacket? = nil
    var idleUpdate: IdleUpdateQuery? = nil
    var dropReceipt: DropReceipt? = nil
    var requiresBulk: Bool { file?.requiresBulk == true || dragImage?.requiresBulk == true }
    var usesInputChannel: Bool { file == nil && dragImage == nil && idleUpdate == nil && dropReceipt == nil }
    var feature: String {
        if dropReceipt != nil { return SharingFeature.dropReceipt }
        return idleUpdate != nil ? SharingFeature.idleUpdate : dragImage != nil ? SharingFeature.dragImage : gesture != nil ? SharingFeature.gestures : file != nil ? SharingFeature.files : keyboard != nil ? SharingFeature.keyboard : SharingFeature.mouse
    }
    func validate() throws {
        guard [dropReceipt != nil, idleUpdate != nil, dragImage != nil, file != nil, mouse != nil, keyboard != nil, gesture != nil].filter({ $0 }).count == 1 else { throw ClipError.invalid(ui("Invalid sharing message.")) }
        if let dragImage {
            guard dragImage.resumable == nil else { throw ClipError.invalid(ui("Invalid file message.")) }
            try dragImage.validate()
            if dragImage.kind == .offer, !FilePacket.canPrepareImage(name: dragImage.name, size: dragImage.size) {
                throw ClipError.invalid(ui("Invalid file message."))
            }
        }
        if file?.previewPNG != nil { throw ClipError.invalid(ui("Invalid file message.")) }
        try file?.validate(); try mouse?.validate(); try keyboard?.validate(); try gesture?.validate()
    }
    func encoded() throws -> Data {
        try validate()
        let data = try JSONEncoder().encode(self)
        guard data.count <= SharingFeature.maxPacket else { throw ClipError.invalid(ui("Sharing message exceeds the size limit.")) }
        return data
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= SharingFeature.maxPacket else { throw ClipError.invalid(ui("Sharing message exceeds the size limit.")) }
        let result = try JSONDecoder().decode(Self.self, from: data)
        try result.validate(); return result
    }
}

struct FilePacket: Codable {
    enum Kind: String, Codable { case offer, accept, chunk, ack, finish, complete, cancel }
    static let maxChunkWindow = 3
    static let chunkSize = 48 * 1024
    static let legacyMaxSize: Int64 = 2 * 1024 * 1024 * 1024
    static let bulkWindow = 16
    static let maxPreviewSourceBytes = 20 * 1024 * 1024
    static func sizeLimit(bulk: Bool) -> Int64 { bulk ? Int64.max : legacyMaxSize }
    let kind: Kind
    let id: UUID
    var name: String? = nil
    var size: Int64? = nil
    var offset: Int64? = nil
    var bytes: Data? = nil
    var digest: Data? = nil
    var chunkWindow: Int? = nil
    var previewPNG: Data? = nil
    var bulk: Bool? = nil
    // Only negotiated transfers with an accepted destination can resume.
    var resumable: Bool? = nil
    var continuation: Bool? = nil
    var requiresBulk: Bool { bulk == true || (size ?? 0) > Self.legacyMaxSize || (offset ?? 0) > Self.legacyMaxSize }
    static let maxPreviewBytes = 24 * 1024
    func validate() throws {
        if resumable != nil || continuation != nil {
            guard resumable == true, bulk == true, previewPNG == nil, bytes == nil,
                  kind == .offer || kind == .accept,
                  continuation == nil || continuation == true else { throw ClipError.invalid(ui("Invalid file message.")) }
            if continuation == true && kind == .accept {
                guard offset != nil, digest?.count == 32 else { throw ClipError.invalid(ui("Invalid file receipt.")) }
            } else if offset != nil || digest != nil { throw ClipError.invalid(ui("Invalid file message.")) }
        }
        if let previewPNG, kind != .offer || previewPNG.count > Self.maxPreviewBytes { throw ClipError.invalid(ui("Invalid file message.")) }
        let window = bulk == true ? Self.bulkWindow : Self.maxChunkWindow
        if let chunkWindow, kind != .accept || !(1...window).contains(chunkWindow) {
            throw ClipError.invalid(ui("Invalid file message."))
        }
        if let offset, offset < 0 { throw ClipError.invalid(ui("Invalid file offset.")) }
        switch kind {
        case .offer:
            guard let name, Self.safeName(name), let size, size >= 0, size <= Self.sizeLimit(bulk: bulk == true),
                  bytes == nil else { throw ClipError.invalid(ui("Choose a regular file.")) }
        case .chunk:
            guard let bytes, !bytes.isEmpty, bytes.count <= (bulk == true ? BulkBlock.capacity : Self.chunkSize),
                  let offset, offset <= Self.sizeLimit(bulk: bulk == true) - Int64(bytes.count) else { throw ClipError.invalid(ui("Invalid file chunk.")) }
        case .ack: guard offset != nil else { throw ClipError.invalid(ui("Missing acknowledgement offset.")) }
        case .finish: guard digest?.count == 32 else { throw ClipError.invalid(ui("Missing file checksum.")) }
        default: guard bytes == nil else { throw ClipError.invalid(ui("Invalid file message.")) }
        }
    }
    static func canPrepareImage(name: String?, size: Int64?) -> Bool {
        guard let name, safeName(name), let size, size > 0, size <= Self.maxPreviewSourceBytes else { return false }
        return ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tif", "tiff"].contains((name as NSString).pathExtension.lowercased())
    }
    static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." &&
        !name.contains(where: { "/\\:".contains($0) }) &&
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
}

enum ScreenSide: String, Codable { case left, right
    var slot: Int { self == .left ? 1 : 2 }
    var opposite: Self { self == .left ? .right : .left }
}

// Both peers converge on the latest layout. Equal revisions use a stable device-ID order.
struct ScreenLayout: Codable, Equatable {
    let revision: UInt64
    let author: String
    let left: String
    let right: String
    var leftDisplay: CGRect? = nil
    var rightDisplay: CGRect? = nil
    var verticalOffset: CGFloat? = nil
    func selected(_ slot: ScreenSide) -> CGRect? { slot == .left ? leftDisplay : rightDisplay }
    func isValid(local: String, peer: String) -> Bool {
        abs(verticalOffset ?? 0) <= 65536 &&
        [leftDisplay, rightDisplay].compactMap { $0 }.allSatisfy(ScreenGeometry.validDisplay) &&
        revision < UInt64.max - 100 && Set([left, right]) == Set([local, peer]) && left != right && (author == local || author == peer)
    }
    func isNewer(than old: Self) -> Bool { revision == old.revision ? author > old.author : revision > old.revision }
    func peerSide(for device: String) -> ScreenSide { device == left ? .right : .left }
}

// Only fixed reason codes cross the wire. No keys, pointer coordinates, or
// clipboard contents are included in handoff diagnostics.
enum MouseEndReason: String {
    case stopped, connectionChanged, layoutChanged, disabled, peerEnded, notReady
    case localMotion, localButton, localKeyboard, localScroll, handoffCancelled
    case timeout, returnEdge, returnShortcut, sendFailed, secureInput, cursorCaptureFailed
    var explanation: String {
        switch self {
        case .stopped: return ui("Control ended")
        case .connectionChanged: return ui("Connection changed")
        case .layoutChanged: return ui("Screen layout changed")
        case .disabled: return ui("Mouse sharing turned off")
        case .peerEnded: return ui("The other Mac ended control. Check that Mac for details.")
        case .notReady: return ui("Handoff declined. Try again shortly.")
        case .localMotion: return ui("Local pointer movement")
        case .localButton: return ui("Local mouse button pressed")
        case .localKeyboard: return ui("Local keyboard input")
        case .localScroll: return ui("Local scrolling")
        case .handoffCancelled: return ui("Pointer left the edge or a button was pressed during handoff")
        case .timeout: return ui("Mouse control timed out")
        case .returnShortcut: return ui("Returned with a keyboard shortcut")
        case .returnEdge: return ui("Pointer reached the return edge")
        case .cursorCaptureFailed: return ui("Couldn’t hold the pointer on the controlling Mac")
        case .sendFailed: return ui("Couldn’t send mouse control message")
        case .secureInput: return ui("Secure Input active. Type directly on the affected Mac.")
        }
    }
}

enum InputOffReason: String {
    case userOff, emergencyStop, systemStop, tapTimeout, permissions, suspended, connectionChanged
}

struct MousePacket: Codable {
    enum Kind: String, Codable { case availability, layout, enter, accepted, input, leave, heartbeat, deny, dropFile, dropReady, returnFile, returnAccepted, keyboardReady, switchDesktop }
    enum Action: String, Codable { case move, down, up, scroll }
    let kind: Kind
    var token: UUID? = nil
    var enabled: Bool? = nil
    var offReason: String? = nil
    var layout: ScreenLayout? = nil
    var side: ScreenSide? = nil
    var fraction: Double? = nil
    var action: Action? = nil
    var dx: Double = 0
    var dy: Double = 0
    var button: Int = 0
    var clicks: Int = 1
    var flags: UInt64 = 0
    // Optional for compatibility with mouse-v1 peers released before 0.4.3.
    var endReason: String? = nil
    var keyboardEnabled: Bool? = nil
    var scrollPhase: Int? = nil
    var momentumPhase: Int? = nil
    var secureInputActive: Bool? = nil
    var acceptsBrowserKeyboard: Bool? = nil
    var desktopShortcuts: [ScreenSide]? = nil
    // Each Mac chooses a fresh keyboard token after a protected interval.
    var keyboardOffer: UUID? = nil
    var keyboardEcho: UUID? = nil
    var pointerOnlyEntry: Bool? = nil
    var preparedImage: Bool? = nil
    var draggedFileName: String? = nil
    var motionSentAt: Double? = nil
    // Advertised on availability and requested on an enter without an edge position.
    var switchAtPointer: Bool? = nil
    var displayFrames: [CGRect]? = nil
    var alignedEdges: Bool? = nil
    func validate() throws {
        if alignedEdges != nil && (kind != .layout || displayFrames == nil) {
            throw ClipError.invalid(ui("Invalid mouse input."))
        }
        if let displayFrames, kind != .layout || !ScreenGeometry.validMap(displayFrames) {
            throw ClipError.invalid(ui("Invalid mouse input."))
        }
        if let switchAtPointer {
            guard switchAtPointer, kind == .availability || (kind == .enter && fraction == nil && draggedFileName == nil && pointerOnlyEntry == nil) else {
                throw ClipError.invalid(ui("Invalid mouse input."))
            }
        }
        if let offReason, kind != .availability || enabled != false || offReason.utf8.count > 32 {
            throw ClipError.invalid(ui("Invalid mouse input."))
        }
        if pointerOnlyEntry != nil && !([.enter, .accepted].contains(kind) && pointerOnlyEntry == true && draggedFileName == nil) {
            throw ClipError.invalid(ui("Invalid mouse input."))
        }
        if kind == .keyboardReady {
            guard let token, let keyboardOffer, keyboardOffer != token else { throw ClipError.invalid(ui("Invalid keyboard input.")) }
        } else if keyboardOffer != nil || keyboardEcho != nil { throw ClipError.invalid(ui("Invalid keyboard input.")) }
        if preparedImage != nil && kind != .dropReady { throw ClipError.invalid(ui("Invalid file message.")) }
        if let draggedFileName, (kind != .enter && kind != .returnFile) || !FilePacket.safeName(draggedFileName) { throw ClipError.invalid(ui("Invalid file message.")) }
        if let motionSentAt {
            guard kind == .input, action == .move, motionSentAt.isFinite, motionSentAt >= 0 else { throw ClipError.invalid(ui("Invalid movement timestamp.")) }
        }
        if let desktopShortcuts {
            guard kind == .availability, enabled == true, keyboardEnabled == true,
                  desktopShortcuts.count <= 2, Set(desktopShortcuts).count == desktopShortcuts.count else {
                throw ClipError.invalid(ui("Invalid mouse input."))
            }
        }
        if acceptsBrowserKeyboard != nil && (kind != .availability || secureInputActive != true || acceptsBrowserKeyboard != true) { throw ClipError.invalid(ui("Invalid Secure Input state.")) }
        if secureInputActive != nil && kind != .availability { throw ClipError.invalid(ui("Invalid Secure Input state.")) }
        if scrollPhase != nil || momentumPhase != nil {
            guard kind == .input, action == .scroll,
                  [0, 1, 2, 4, 8, 128].contains(scrollPhase ?? 0),
                  (0...3).contains(momentumPhase ?? 0) else { throw ClipError.invalid(ui("Invalid scroll state.")) }
        }
        if let endReason, kind != .leave || endReason.utf8.count > 64 {
            throw ClipError.invalid(ui("Invalid reason for ending control."))
        }
        guard dx.isFinite, dy.isFinite, abs(dx) <= 4096, abs(dy) <= 4096,
              (0...2).contains(button), (1...3).contains(clicks), flags & ~UInt64(0x1E0000) == 0 else { throw ClipError.invalid(ui("Invalid mouse input.")) }
        if let fraction, !fraction.isFinite || !(0...1).contains(fraction) { throw ClipError.invalid(ui("Invalid screen position.")) }
        switch kind {
        case .availability: guard enabled != nil else { throw ClipError.invalid(ui("Missing input-sharing state.")) }
        case .layout: guard layout != nil else { throw ClipError.invalid(ui("Missing screen layout.")) }
        case .switchDesktop: guard token != nil, side != nil else { throw ClipError.invalid(ui("Invalid mouse input.")) }
        case .returnFile: guard token != nil, fraction != nil, draggedFileName != nil else { throw ClipError.invalid(ui("Invalid file message.")) }
        case .enter: guard token != nil, side != nil, fraction != nil || switchAtPointer == true else { throw ClipError.invalid(ui("Missing entry position.")) }
        case .input: guard token != nil, action != nil else { throw ClipError.invalid(ui("Missing input session.")) }
        default: guard token != nil else { throw ClipError.invalid(ui("Missing input session.")) }
        }
    }
}

struct KeyboardPacket: Codable {
    enum Action: String, Codable { case down, up, modifiers }
    static let allowedFlags: UInt64 = 0xBF0000 // Caps, Shift, Control, Option, Command, keypad, Fn.
    static let modifierMasks: [Int: UInt64] = [
        54: 0x100000, 55: 0x100000, 56: 0x20000, 60: 0x20000,
        58: 0x80000, 61: 0x80000, 59: 0x40000, 62: 0x40000,
        57: 0x10000, 63: 0x800000
    ]
    let token: UUID
    let action: Action
    let keyCode: Int
    var flags: UInt64 = 0
    var isRepeat: Bool = false
    // Only a new, exact Control-arrow press can also express a desktop step.
    var allowsDesktopFallback: Bool? = nil
    static func desktopDirection(keyCode: Int, flags: UInt64) -> ScreenSide? {
        let modifiers: CGEventFlags = [.maskControl, .maskShift, .maskAlternate, .maskCommand]
        guard CGEventFlags(rawValue: flags).intersection(modifiers) == .maskControl else { return nil }
        switch keyCode {
        case kVK_LeftArrow: return .left
        case kVK_RightArrow: return .right
        default: return nil
        }
    }
    func validate() throws {
        guard (0...127).contains(keyCode), flags & ~Self.allowedFlags == 0,
              !isRepeat || action == .down else { throw ClipError.invalid(ui("Invalid keyboard input.")) }
        if allowsDesktopFallback != nil {
            guard allowsDesktopFallback == true, action == .down, !isRepeat,
                  Self.desktopDirection(keyCode: keyCode, flags: flags) != nil else { throw ClipError.invalid(ui("Invalid keyboard input.")) }
        }
        if action == .modifiers {
            guard Self.modifierMasks[keyCode] != nil else { throw ClipError.invalid(ui("Invalid modifier key.")) }
        } else if Self.modifierMasks[keyCode] != nil {
            throw ClipError.invalid(ui("Invalid modifier event."))
        }
    }
}


// Binary blocks share the parent session's authentication and sequence. Keep
// metadata small and portable while sending the actual bytes without Base64.
struct FileCompressionPolicy {
    private var incompressible: UUID?
    mutating func record(_ id: UUID, compressed: Bool) {
        incompressible = compressed ? nil : id
    }
    func shouldTry(_ id: UUID, offset: Int64) -> Bool {
        // Probe again every 8 MiB in case the content type changes.
        id != incompressible || offset % Int64(32 * BulkBlock.capacity) == 0
    }
}

struct BulkBlock {
    static let capacity = 256 * 1024
    static let maxHeader = 512
    static let maxEncodedSize = 2 + maxHeader + capacity

    enum Header: Codable {
        case file(id: UUID, offset: Int64, dragImage: Bool)
        case clipboard(id: UUID, stamp: ClipStamp, type: String, total: Int, offset: Int)
    }
    let header: Header
    let bytes: Data

    static func clipboard(_ message: ClipMessage, offset: Int) throws -> Self {
        let payload = message.payload, total = payload.data.count
        guard total <= ClipPayload.maxBytes, (0..<total).contains(offset) else {
            throw ClipError.invalid(ui("Invalid sharing message."))
        }
        let header = Header.clipboard(id: message.id, stamp: message.stamp, type: payload.type, total: total, offset: offset)
        return Self(header: header, bytes: payload.data.dropFirst(offset).prefix(capacity))
    }

    // A negotiated file block can set bit 15 of the metadata length. The
    // metadata then precedes a big-endian UInt32 size and one raw LZ4 block.
    // Offsets, receipts, and file hashes always refer to uncompressed bytes.
    func encoded(compressFiles: Bool = false) throws -> Data {
        let metadata = try JSONEncoder().encode(header)
        guard metadata.count <= Self.maxHeader, (1...Self.capacity).contains(bytes.count) else {
            throw ClipError.invalid(ui("Invalid sharing message."))
        }
        if compressFiles, case .file = header, bytes.count >= 4096 {
            let prefix = 2 + metadata.count + 4
            let budget = bytes.count - bytes.count / 8 - 4
            var result = Data(count: prefix + budget)
            let count = result.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                bytes.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    compression_encode_buffer(dst.baseAddress!.advanced(by: prefix).assumingMemoryBound(to: UInt8.self),
                        budget, src.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count, nil, COMPRESSION_LZ4_RAW)
                }
            }
            if count > 0 {
                result.count = prefix + count
                withUnsafeBytes(of: (UInt16(metadata.count) | 0x8000).bigEndian) { result.replaceSubrange(0..<2, with: $0) }
                result.replaceSubrange(2..<(prefix - 4), with: metadata)
                withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { result.replaceSubrange((prefix - 4)..<prefix, with: $0) }
                return result
            }
        }
        var block = Data(capacity: 2 + metadata.count + bytes.count)
        withUnsafeBytes(of: UInt16(metadata.count).bigEndian) { block.append(contentsOf: $0) }
        block.append(metadata)
        block.append(bytes)
        return block
    }

    static func decode(_ block: Data, allowCompression: Bool = false) throws -> Self {
        guard block.count > 2 else { throw ClipError.invalid(ui("Invalid sharing message.")) }
        let field = block.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).bigEndian }
        let length = Int(field & 0x7fff)
        guard (1...maxHeader).contains(length), (1...capacity).contains(block.count - 2 - length) else {
            throw ClipError.invalid(ui("Invalid sharing message."))
        }
        let header = try JSONDecoder().decode(Header.self, from: block.dropFirst(2).prefix(length))
        let body = block.dropFirst(2 + length)
        guard field & 0x8000 != 0 else { return Self(header: header, bytes: body) }
        guard allowCompression, case .file = header, body.count > 4 else {
            throw ClipError.invalid(ui("Invalid sharing message."))
        }
        let size = body.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
        guard (4096...capacity).contains(size), body.count <= size - size / 8 else {
            throw ClipError.invalid(ui("Invalid sharing message."))
        }
        // One spare byte distinguishes an oversized expansion from an exact fit.
        var plain = Data(count: size + 1)
        let decoded = plain.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            body.dropFirst(4).withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                compression_decode_buffer(dst.baseAddress!.assumingMemoryBound(to: UInt8.self), dst.count,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count, nil, COMPRESSION_LZ4_RAW)
            }
        }
        guard decoded == size else { throw ClipError.invalid(ui("Invalid sharing message.")) }
        plain.count = size
        return Self(header: header, bytes: plain)
    }
}

// Only the serial bulk decoder owns this buffer. A new first block supersedes
// an unfinished copy. Never publish partial data, even after a disconnect.
final class BulkReceiver {
    enum Delivery {
        case message(Envelope)
        case feature(FeaturePacket)
        case clipboard(ClipMessage)
        case pending
    }
    private var current: (id: UUID, stamp: ClipStamp, type: String, total: Int)?
    private var buffer = Data()
    private var lastBlock: TimeInterval = 0

    func discard() {
        current = nil
        buffer = Data()
    }

    func expire(now: TimeInterval) {
        if current != nil && now - lastBlock > 90 { discard() }
    }

    func receive(_ block: BulkBlock, from device: String) throws -> Delivery {
        let bytes = block.bytes
        switch block.header {
        case let .file(id, offset, dragImage):
            let chunk = FilePacket(kind: .chunk, id: id, offset: offset, bytes: bytes, bulk: true)
            let packet = dragImage ? FeaturePacket(dragImage: chunk) : FeaturePacket(file: chunk)
            try packet.validate()
            return .feature(packet)
        case let .clipboard(id, stamp, type, total, offset):
            guard stamp.device == device, stamp.counter < UInt64.max - 100_000,
                  type == "public.png" || type == "public.utf8-plain-text",
                  (1...ClipPayload.maxBytes).contains(total), (0..<total).contains(offset),
                  bytes.count == min(BulkBlock.capacity, total - offset) else {
                throw ClipError.invalid(ui("Invalid sharing message."))
            }
            if offset == 0 {
                discard()
                current = (id, stamp, type, total)
                buffer.reserveCapacity(total)
            }
            guard let current, current.id == id, current.stamp == stamp, current.type == type,
                  current.total == total, buffer.count == offset else {
                throw ClipError.invalid(ui("Invalid sharing message."))
            }
            lastBlock = ProcessInfo.processInfo.systemUptime
            buffer.append(bytes)
            guard buffer.count == total else { return .pending }
            let payload = ClipPayload(type: type, data: buffer)
            discard()
            try payload.validate()
            return .clipboard(ClipMessage(id: id, stamp: stamp, payload: payload))
        }
    }
}

// Input is mapped once, by the receiver. Preserve right-hand keys and unrelated flags.
enum ModifierMap {
    static let choices = [[55,58,59],[59,58,55],[55,59,58],[59,55,58],[58,55,59],[58,59,55]]
    static let right = [55:54,58:61,59:62]
    static func index(_ saved: Int?, windows: Bool) -> Int {
        if let saved, choices.indices.contains(saved) { return saved }
        return windows ? 1 : 0
    }
    static func flags(_ flags: UInt64, index: Int) -> UInt64 {
        guard choices.indices.contains(index), index != 0 else { return flags }
        var value = flags & ~UInt64(0x1C0000)
        for (source, target) in zip(choices[0], choices[index]) where flags & KeyboardPacket.modifierMasks[source]! != 0 {
            value |= KeyboardPacket.modifierMasks[target]!
        }
        return value
    }
    static func apply(_ packet: KeyboardPacket, index: Int) -> KeyboardPacket {
        guard choices.indices.contains(index), index != 0 else { return packet }
        var key = packet.keyCode
        for (source, target) in zip(choices[0], choices[index]) {
            if packet.keyCode == source { key = target }
            if packet.keyCode == right[source] { key = right[target]! }
        }
        let value = flags(packet.flags, index: index)
        return KeyboardPacket(token: packet.token, action: packet.action, keyCode: key, flags: value, isRepeat: packet.isRepeat,
            allowsDesktopFallback: KeyboardPacket.desktopDirection(keyCode: key, flags: value) == nil ? nil : packet.allowsDesktopFallback)
    }
}
