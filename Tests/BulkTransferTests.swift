import AppKit

func bulkTransferTests() throws {
    let a = Hello.make(device: UUID().uuidString, name: "A")
    let b = Hello.make(device: UUID().uuidString, name: "B")
    let key = try PairCode.key(PairCode.create())
    let tx = try SessionCipher(secret: key, local: a, remote: b)
    let rx = try SessionCipher(secret: key, local: b, remote: a)
    let id = UUID(), stamp = ClipStamp(counter: 1, device: a.device)
    let text = "public.utf8-plain-text"
    let item = ClipMessage(id: id, stamp: stamp,
        payload: ClipPayload(type: text, data: Data(repeating: 65, count: BulkBlock.capacity - 1) + Data("한글".utf8)))
    let header = BulkBlock.Header.file(id: id, offset: 0, dragImage: false)
    let repeated = BulkBlock(header: header, bytes: Data(repeating: 65, count: BulkBlock.capacity))
    var policy = FileCompressionPolicy()
    policy.record(id, compressed: false)
    let stride = Int64(BulkBlock.capacity)
    try Check.that(!policy.shouldTry(id, offset: stride) && policy.shouldTry(id, offset: 32 * stride)
                   && policy.shouldTry(UUID(), offset: stride), "skip failed compression until a new sample or file")
    policy.record(id, compressed: true)
    try Check.that(policy.shouldTry(id, offset: stride), "compressible blocks restore continuous encoding")
    let normal = try repeated.encoded()
    let packed = try repeated.encoded(compressFiles: true)
    try Check.that(packed.count * 7 < normal.count, "repetitive file block reduces wire bytes by more than 7x")
    try Check.that(try BulkBlock.decode(packed, allowCompression: true).bytes == repeated.bytes,
                   "compressed file restores exact bytes")
    try Check.rejects("compressed block requires negotiation") { _ = try BulkBlock.decode(packed) }
    let prefix = 2 + Int(normal[0]) * 256 + Int(normal[1])
    for size in [0, BulkBlock.capacity - 1, BulkBlock.capacity + 1, Int(UInt32.max)] {
        var bad = packed
        withUnsafeBytes(of: UInt32(size).bigEndian) { bad.replaceSubrange(prefix..<(prefix + 4), with: $0) }
        try Check.rejects("reject incorrect LZ4 expansion size") { _ = try BulkBlock.decode(bad, allowCompression: true) }
    }
    try Check.rejects("reject truncated compressed payload") {
        _ = try BulkBlock.decode(packed.prefix(prefix + 6), allowCompression: true)
    }
    let clipBlock = try BulkBlock.clipboard(item, offset: 0)
    try Check.that(try clipBlock.encoded(compressFiles: true).count == clipBlock.encoded().count,
                   "file compression does not change the clipboard format")
    var noise = Data(count: BulkBlock.capacity)
    noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
    let plainBlock = BulkBlock(header: header, bytes: noise)
    let raw = try plainBlock.encoded(compressFiles: true)
    try Check.that(try BulkBlock.decode(raw).bytes == noise, "incompressible data uses the existing raw format")
    print("Wire bytes: original=\(normal.count) packed=\(packed.count) noise=\(raw.count)")
    let first = try tx.prepareClipboard(item, offset: 0)
    tx.commitClipboard()
    try Check.that(first.count < BulkBlock.capacity + 1024, "binary clipboard adds less than 1 KiB per full block")
    try Check.rejects("binary data requires negotiation") { _ = try rx.open(first) }
    var changed = first
    changed[changed.count - 1] ^= 1
    try Check.rejects("reject damaged encrypted block") { _ = try rx.open(changed, allowBulk: true) }
    let receiver = BulkReceiver()
    func decode(_ frame: Data) throws -> BulkBlock {
        let message = try rx.open(frame, allowBulk: true)
        return try BulkBlock.decode(message.data!)
    }
    let start = try decode(first)
    try Check.rejects("reject replayed encrypted block") { _ = try decode(first) }
    try Check.rejects("reject forged clipboard origin") { _ = try receiver.receive(start, from: b.device) }
    let tail = try BulkBlock.clipboard(item, offset: BulkBlock.capacity)
    try Check.rejects("reject a tail without its first block") { _ = try receiver.receive(tail, from: a.device) }
    guard case .pending = try receiver.receive(start, from: a.device) else { throw ClipError.invalid("Published a partial clipboard") }
    try Check.rejects("reject switched copy ID during reassembly") {
        _ = try receiver.receive(BulkBlock(header: .clipboard(id: UUID(), stamp: stamp, type: text, total: item.payload.data.count,
                                                             offset: BulkBlock.capacity), bytes: tail.bytes), from: a.device)
    }
    let ping = try tx.seal(kind: "ping")
    try Check.that(try rx.open(ping).kind == "ping", "control frames share a single sequence with binary blocks")
    let last = try tx.prepareClipboard(item, offset: BulkBlock.capacity)
    tx.commitClipboard()
    guard case let .clipboard(copy) = try receiver.receive(decode(last), from: a.device) else { throw ClipError.invalid("Missing clipboard") }
    try Check.that(copy.payload == item.payload && copy.stamp == stamp && copy.id == id, "UTF-8 split across blocks is preserved byte for byte")
    _ = try receiver.receive(start, from: a.device)
    receiver.expire(now: .infinity)
    try Check.rejects("an expired partial copy cannot be completed") { _ = try receiver.receive(tail, from: a.device) }
    _ = try receiver.receive(start, from: a.device)
    let replacement = ClipMessage(id: UUID(), stamp: .init(counter: 2, device: a.device), payload: .init(type: text, data: Data("new".utf8)))
    guard case let .clipboard(latest) = try receiver.receive(.clipboard(replacement, offset: 0), from: a.device) else {
        throw ClipError.invalid("Missing replacement")
    }
    try Check.that(latest.id == replacement.id && latest.payload == replacement.payload, "new clipboard replaces partial copy")
    try Check.rejects("reject unbounded copy before allocation") {
        _ = try receiver.receive(BulkBlock(header: .clipboard(id: id, stamp: stamp, type: text, total: Int.max, offset: 0),
                                           bytes: start.bytes), from: a.device)
    }
    try Check.rejects("reject oversized binary header") { _ = try BulkBlock.decode(Data([255, 255, 0])) }
    try Check.rejects("reject truncated block") { _ = try BulkBlock.decode(Data([1])) }
    try Check.rejects("reject overflowing file end position") {
        try FilePacket(kind: .chunk, id: id, offset: .max, bytes: Data([1]), bulk: true).validate()
    }
    try Check.rejects("reject excessive binary window") {
        try FilePacket(kind: .accept, id: id, chunkWindow: FilePacket.bulkWindow + 1, bulk: true).validate()
    }
    let large = FilePacket(kind: .offer, id: id, name: "large.mov", size: 8 * 1024 * 1024 * 1024 * 1024, bulk: true)
    let restored = try FeaturePacket.decode(FeaturePacket(file: large).encoded())
    try Check.that(restored.requiresBulk && restored.file?.size == large.size, "8 TiB offers retain 64-bit size and negotiation requirement")
    let folder = try testFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try Check.rejects("insufficient destination space fails before creating a part file") {
        _ = try ReceivedFile(destination: folder.appendingPathComponent("huge"), expectedSize: .max)
    }
    try Check.that(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "failed preflight leaves no files")
    let source = folder.appendingPathComponent("source")
    try Data().write(to: source)
    let handle = try FileHandle(forWritingTo: source)
    try handle.truncate(atOffset: UInt64(FilePacket.legacyMaxSize) + 1)
    try handle.close()
    let worker = FileTransferWorker()
    var packets: [FilePacket] = []
    worker.send = { _, packet, reply in packets.append(packet); reply(true) }
    try Check.rejects("legacy sender refuses a file over 2 GiB before offering it") { try worker.offer(url: source, to: b.device) }
    try worker.offer(url: source, to: b.device, id: id, bulk: true)
    try Check.that(packets.count == 1 && packets[0].size == FilePacket.legacyMaxSize + 1, "large file waits for destination approval")
    packets = []
    worker.receive(FilePacket(kind: .accept, id: id, chunkWindow: FilePacket.bulkWindow, bulk: true), from: b.device)
    try Check.that(packets.count == FilePacket.bulkWindow && packets.allSatisfy { $0.bytes?.count == BulkBlock.capacity },
                   "large transfer pauses after 4 MiB without acknowledgements")
    worker.receive(FilePacket(kind: .ack, id: id, offset: Int64(BulkBlock.capacity)), from: b.device)
    try Check.that(packets.count == FilePacket.bulkWindow + 1, "one receipt releases one block")
    worker.cancel()
}

// Opt-in because this writes just over 2 GiB on disk. Only temporary files and
// loopback peers are used. No system clipboard or real input events are involved.
func largeTransferTest() throws {
    try largeImageTest()
    let dir = try testFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appendingPathComponent("input"), dest = dir.appendingPathComponent("output")
    let length = FilePacket.legacyMaxSize + 123
    try ReceiveDirectory(dir).checkSpace(for: length + 1024 * 1024 * 1024)
    let sentinel = Data("NearClip large file tail".utf8)
    try sentinel.write(to: source)
    let handle = try FileHandle(forWritingTo: source)
    // An opt-in control for the sparse fixture. Reuse one random 1 MiB
    // buffer so every independent 256 KiB block is incompressible.
    if CommandLine.arguments.contains("--noise") {
        var buffer = Data(count: 1024 * 1024)
        buffer.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        for _ in 0..<(Int(length) / buffer.count) { try handle.write(contentsOf: buffer) }
    }
    try handle.seek(toOffset: UInt64(length) - UInt64(sentinel.count))
    try handle.write(contentsOf: sentinel)
    try handle.close()
    let secret = try PairCode.create(), idA = UUID().uuidString, idB = UUID().uuidString
    let a = try LocalTransport(code: secret, device: idA, name: "A", discovery: false)
    let b = try LocalTransport(code: secret, device: idB, name: "B", discovery: false)
    let tx = FileTransfer(), rx = FileTransfer()
    defer { tx.stop(); rx.stop(); a.stop(); b.stop() }
    var done = false, negotiated = false, sent = false, input = false, copied = false
    let payload = ClipPayload(type: "public.utf8-plain-text", data: Data(repeating: 65, count: ClipPayload.maxBytes))
    a.onPeerDetails = { negotiated = $0.first?.features.contains(SharingFeature.bulk) == true }
    b.onListening = { a.connectLoopback(port: $0, expected: idB) }
    tx.send = { peer, file, reply in a.sendFeature(.init(file: file), to: peer, completion: reply) }
    rx.send = { peer, file, reply in b.sendFeature(.init(file: file), to: peer, completion: reply) }
    rx.onOffer = { _, file in rx.accept(id: file.id, destination: dest) }
    tx.onComplete = { _ in done = true }
    a.onFeature = { peer, packet in if let file = packet.file { tx.receive(file, from: peer) } }
    b.onClip = { copied = !done && $0.payload == payload }
    b.onFeature = { peer, packet in
        if packet.mouse != nil { input = !done }
        guard let file = packet.file else { return }
        rx.receive(file, from: peer)
        if !sent, file.kind == .chunk {
            sent = true
            a.send(ClipMessage(id: UUID(), stamp: .init(counter: 1, device: idA), payload: payload))
            a.sendFeature(.init(mouse: .init(kind: .availability, enabled: true)), to: idB)
        }
    }
    a.start(); b.start()
    waitFor { negotiated && a.separateInputPeerCount == 1 && b.separateInputPeerCount == 1 }
    try Check.that(negotiated && a.separateInputPeerCount == 1, "large transfer peers negotiated binary frames and independent input")
    let start = ProcessInfo.processInfo.systemUptime
    try tx.offer(url: source, to: idB, bulk: negotiated)
    waitFor({ done }, seconds: 180)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    try Check.that(done && input && copied, "128 MiB clipboard and separate input arrive before the 2 GiB + 123 byte file completes")
    let received = try FileHandle(forReadingFrom: dest)
    defer { try? received.close() }
    let size = try received.seekToEnd()
    try received.seek(toOffset: UInt64(length) - UInt64(sentinel.count))
    try Check.that(size == length && (try received.readToEnd()) == sentinel, "verified large file contains the correct tail beyond 2 GiB")
    print("Large transfer seconds including concurrent clipboard: \(elapsed)")
}

private func largeImageTest() throws {
    let width = 2800, height = 2600
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: width * 3, bitsPerPixel: 24)!
    arc4random_buf(image.bitmapData!, image.bytesPerRow * height)
    let png = image.representation(using: .png, properties: [:])!
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let payload = ClipPayload(type: "public.png", data: png)
    let prepared = try ClipboardCodec.prepare(payload)
    try Check.that(png.count > ClipPayload.automaticLimit && prepared.tiff == nil, "large PNG avoids a second full-size TIFF")
    try ClipboardCodec.commit(prepared, to: board, id: UUID(), preventAppleRelay: true)
    try Check.that(try ClipboardCodec.read(board, allowRemote: true) == payload, "large PNG survives private pasteboard round trip")
}
