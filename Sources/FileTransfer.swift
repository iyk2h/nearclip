import Foundation
import CryptoKit
import Darwin
import OSLog

// Keep the chosen directory open so a later rename or symlink cannot redirect a drop.
final class ReceiveDirectory {
    let fd: Int32
    init(_ url: URL) throws {
        fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw ClipError.invalid(ui("Couldn’t save to this folder.")) }
    }
    static let finderRoots: [URL] = {
        let fm = FileManager.default
        let cloud = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        return [.desktopDirectory, .documentDirectory, .downloadsDirectory].compactMap {
            fm.urls(for: $0, in: .userDomainMask).first
        } + ["Desktop", "Documents"].map { cloud.appendingPathComponent($0) }
    }()
    static func finderDrop(at folder: URL, named name: String, roots: [URL] = finderRoots) -> ReceiveDirectory? {
        guard FilePacket.safeName(name), !name.hasPrefix("."), let directory = try? ReceiveDirectory(folder) else { return nil }
        // Check the opened directory itself, including when Finder supplies an iCloud alias.
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(directory.fd, F_GETPATH, &path) == 0 else { return nil }
        var current = URL(fileURLWithPath: String(cString: path), isDirectory: true).standardizedFileURL
        let parts = current.pathComponents
        guard let root = roots.first(where: { parts.starts(with: $0.standardizedFileURL.pathComponents) }) else { return nil }
        while current.pathComponents.count > root.standardizedFileURL.pathComponents.count {
            guard let flags = try? current.resourceValues(forKeys: [.isHiddenKey, .isPackageKey]),
                  flags.isHidden == false, flags.isPackage == false else { return nil }
            current.deleteLastPathComponent()
        }
        return directory
    }
    deinit { close(fd) }
    func checkSpace(for size: Int64) throws {
        var info = statfs()
        guard size >= 0, fstatfs(fd, &info) == 0, info.f_bsize > 0 else {
            throw ClipError.invalid(ui("Couldn’t check free space in this folder."))
        }
        // Round up without multiplying disk capacity or overflowing near Int64.max.
        let needed = size == 0 ? 0 : 1 + (size - 1) / Int64(info.f_bsize)
        guard info.f_bavail >= UInt64(needed) else {
            throw ClipError.invalid(ui("Not enough free space to receive this file."))
        }
    }
    func matches(_ url: URL) -> Bool {
        var chosen = stat(), current = stat()
        return fstat(fd, &chosen) == 0 && stat(url.path, &current) == 0 &&
            chosen.st_dev == current.st_dev && chosen.st_ino == current.st_ino
    }
}

// Created only after the recipient chooses a path. No sender path is ever used.
final class ReceivedFile {
    private(set) var destination: URL
    private let keepBoth: Bool
    private let directory: ReceiveDirectory
    private let temporary: String
    private let handle: FileHandle
    private var committed = false
    private(set) var count: Int64 = 0
    private var hash = SHA256()
    init(destination: URL, directory approved: ReceiveDirectory? = nil, keepBoth: Bool = false, expectedSize: Int64 = 0) throws {
        self.keepBoth = keepBoth
        guard destination.isFileURL, FilePacket.safeName(destination.lastPathComponent) else { throw ClipError.invalid(ui("Choose a valid filename.")) }
        let parent = destination.deletingLastPathComponent()
        directory = try approved ?? ReceiveDirectory(parent)
        guard directory.matches(parent) else { throw ClipError.invalid(ui("Couldn’t save to this folder.")) }
        try directory.checkSpace(for: expectedSize)
        var existing = stat()
        guard keepBoth || (fstatat(directory.fd, destination.lastPathComponent, &existing, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT) else {
            throw ClipError.invalid(ui("The name is taken or the folder is unavailable. Choose another name or location."))
        }
        self.destination = destination
        temporary = ".nearclip-" + UUID().uuidString + ".part"
        let fd = openat(directory.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw ClipError.invalid(ui("Couldn’t save to this folder.")) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        lastWrite = FileStamp(handle)
    }
    deinit { try? handle.close(); if !committed { _ = unlinkat(directory.fd, temporary, 0) } }
    func append(_ data: Data, offset: Int64, size: Int64) throws {
        guard offset == count, !data.isEmpty, data.count <= BulkBlock.capacity, count <= size, Int64(data.count) <= size - count else { throw ClipError.invalid(ui("Unexpected file size or transfer order.")) }
        try handle.write(contentsOf: data); hash.update(data: data); count += Int64(data.count); lastWrite = FileStamp(handle)
    }
    fileprivate var checkpoint: Data? {
        var info = stat()
        guard let stamp = FileStamp(handle), stamp.size == count, stamp == lastWrite,
              directory.matches(destination.deletingLastPathComponent()),
              fstatat(directory.fd, temporary, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_ino == stamp.inode, info.st_dev == stamp.device else { return nil }
        return Data(hash.finalize())
    }
    private var lastWrite: FileStamp?
    func finish(size: Int64, digest: Data) throws {
        guard count == size, checkpoint == digest else { throw ClipError.invalid(ui("File verification failed. Send the file again.")) }
        // Preserve Gatekeeper's first-open checks and never restore sender executable bits.
        let quarantine = "0083;" + String(Int(Date().timeIntervalSince1970), radix: 16) + ";NearClip;" + UUID().uuidString
        let marked = quarantine.withCString { fsetxattr(handle.fileDescriptor, "com.apple.quarantine", $0, strlen($0), 0, 0) }
        guard marked == 0, fchmod(handle.fileDescriptor, S_IRUSR | S_IWUSR) == 0 else { throw ClipError.invalid(ui("Couldn’t apply the file’s security attributes.")) }
        try handle.synchronize()
        // A hard link creates the final name atomically and fails if any item already exists.
        let original = destination
        var index = 1
        while linkat(directory.fd, temporary, directory.fd, destination.lastPathComponent, 0) != 0 {
            guard errno == EEXIST else { throw ClipError.invalid(ui("Couldn’t save the file safely here. Choose another folder.")) }
            guard keepBoth, index < 10000 else { throw ClipError.invalid(ui("A file with this name already exists. Choose another name.")) }
            index += 1
            let ext = original.pathExtension
            let suffix = " \(index)" + (ext.isEmpty ? "" : "." + ext)
            var stem = original.deletingPathExtension().lastPathComponent
            while !stem.isEmpty && (stem + suffix).utf8.count > 255 { stem.removeLast() }
            guard !stem.isEmpty else { throw ClipError.invalid(ui("Choose a valid filename.")) }
            destination = original.deletingLastPathComponent().appendingPathComponent(stem + suffix)
        }
        try? handle.close(); _ = unlinkat(directory.fd, temporary, 0); committed = true
    }
}

// A held descriptor pins the original even if another item replaces its path.
private struct FileStamp: Equatable {
    let device: dev_t, inode: ino_t, size: off_t
    let seconds: Int, nanos: Int
    init?(_ handle: FileHandle) {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        device = info.st_dev; inode = info.st_ino; size = info.st_size
        seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
    }
}

// Measure file receipts rather than input RTT. Only shrink on a sustained
// slowdown relative to this transfer, not on a consistently high-latency LAN.
struct ReceiptWindow {
    private(set) var limit = FilePacket.bulkWindow
    // Keep bulk data from filling the LAN queue when interactive RTT climbs.
    private(set) var inputLimit = FilePacket.bulkWindow
    private var consecutiveHigh = 0
    private var inputFloor: Double?
    mutating func observeInput(_ ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        // React to queue growth even on a fast link, while tolerating a
        // stable, slower route and individual Wi-Fi spikes.
        let floor = min(inputFloor ?? ms, ms)
        inputFloor = floor
        let high = min(120, max(45, floor + 35))
        consecutiveHigh = ms >= high ? min(2, consecutiveHigh + 1) : 0
        if ms >= 250 || consecutiveHigh >= 2 { inputLimit = max(4, inputLimit / 2) }
        else if ms < min(80, high - 10) { inputLimit = min(FilePacket.bulkWindow, inputLimit + 1) }
    }
    private var baseline: TimeInterval?
    private var slow = 0, fast = 0
    mutating func observe(_ elapsed: TimeInterval) {
        guard elapsed > 0 else { return }
        let floor = min(baseline ?? elapsed, elapsed)
        baseline = floor
        if elapsed > max(0.35, floor * 3) {
            fast = 0; slow += 1
            if slow >= limit { limit = max(4, limit / 2); slow = 0 }
        } else {
            slow = 0; fast += 1
            if fast >= limit { limit = min(FilePacket.bulkWindow, limit + 1); fast = 0 }
        }
    }
}

final class FileTransferWorker {
    private let transferLog = Logger(subsystem: "dev.nearclip.mac", category: "transfer")
    private final class Outgoing {
        let offer: FilePacket
        let peer: String
        let handle: FileHandle
        var hash = SHA256()
        var offset: Int64 = 0
        let stamp: FileStamp?
        var transferStart = 0.0
        var confirmed: Int64 = 0
        var confirmedHash = SHA256()
        var pending: [(end: Int64, hash: SHA256, sent: TimeInterval)] = []
        var resumable = false
        var window = ReceiptWindow()
        var accepted = false
        var released = true
        var chunkWindow = 1
        var finishing = false
        init(url: URL, peer: String, id: UUID, bulk: Bool, name: String? = nil, resumable: Bool = false) throws {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw ClipError.invalid(ui("Couldn’t open the file.")) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size >= 0, FilePacket.safeName(name ?? url.lastPathComponent) else {
                try? handle.close(); throw ClipError.invalid(ui("Choose a regular file. Compress folders first."))
            }
            guard info.st_size <= FilePacket.sizeLimit(bulk: bulk) else {
                throw ClipError.invalid(ui("Update NearClip on both Macs to send files over 2 GiB."))
            }
            self.handle = handle; self.peer = peer; stamp = FileStamp(handle)
            offer = FilePacket(kind: .offer, id: id, name: name ?? url.lastPathComponent, size: info.st_size, bulk: bulk ? true : nil, resumable: resumable && bulk ? true : nil)
        }
        deinit { try? handle.close() }
    }
    private final class Incoming {
        let offer: FilePacket
        let peer: String
        var writer: ReceivedFile?
        var resumable = false
        init(offer: FilePacket, peer: String) { self.offer = offer; self.peer = peer }
    }
    private struct Selection {
        var remaining: ArraySlice<URL>
        let peer: String
        let bulk: Bool
        let resume: Bool
        let total: Int
        var failed: [URL] = []
    }
    private var selection: Selection?
    var onFailedItems: ((String, [URL]) -> Void)?
    private var outgoing: Outgoing?
    private var incoming: Incoming?
    private var suspendedAt: Date?
    private var generation = 0
    private var updated = Date()
    private var lastProgressUpdate = Date.distantPast
    var send: ((String, FilePacket, @escaping (Bool) -> Void) -> Void)?
    var onOffer: ((String, FilePacket) -> Void)?
    var onStatus: ((String, Double?, Bool) -> Void)?
    var onComplete: ((URL?) -> Void)?
    var onReceiveFinished: ((UUID, Bool) -> Void)?
    var busy: Bool { outgoing != nil || incoming != nil || selection != nil }
    var activeID: UUID? { outgoing?.offer.id ?? incoming?.offer.id }
    var transferSize: Int64? { outgoing?.offer.size ?? incoming?.offer.size }
    var sending: Bool { outgoing != nil }
    func observeInput(_ ms: Double) { outgoing?.window.observeInput(ms) }
    private var peer: String? { outgoing?.peer ?? incoming?.peer }
    func stop() { cancel() }
    func offer(url: URL, to peer: String, id: UUID = UUID(), preparePreview: Bool = false, bulk: Bool = false, resumable: Bool = false, name: String? = nil) throws {
        guard outgoing == nil && incoming == nil else { throw ClipError.invalid(ui("Finish or cancel the current file transfer first.")) }
        let job = try Outgoing(url: url, peer: peer, id: id, bulk: bulk, name: name, resumable: resumable && !preparePreview); outgoing = job; updated = Date(); lastProgressUpdate = .distantPast
        job.released = !preparePreview
        status(ui("Waiting for the recipient · ") + (job.offer.name ?? ui("File")))
        var offer = job.offer
        if preparePreview, FilePacket.canPrepareImage(name: offer.name, size: offer.size) {
            if let thumb = PreparedDragFile.thumbnail(url: url) {
                offer.previewPNG = PreparedDragFile.encodePreview(thumb)
            }
        }
        emit(offer, to: peer)
    }
    func sendSelection(_ urls: [URL], to peer: String, bulk: Bool, resume: Bool) throws {
        guard !busy, !urls.isEmpty, urls.count <= 256, urls.allSatisfy({ $0.isFileURL }) else {
            throw ClipError.invalid(ui("Choose up to 256 files or folders."))
        }
        selection = Selection(remaining: urls[...], peer: peer, bulk: bulk, resume: resume, total: urls.count)
        advance()
    }
    private func advance() {
        while let batch = selection, let url = batch.remaining.first {
            do {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
                guard values.isSymbolicLink != true else { throw ClipError.invalid(ui("Choose a regular file.")) }
                if values.isDirectory == true {
                    guard values.isPackage != true else { throw ClipError.invalid(ui("Choose a regular file.")) }
                    status(ui("Preparing ZIP…"))
                    // The coordinated ZIP only lives inside the accessor. Pin its descriptor
                    // there. No archive extraction or sender-supplied paths on the receiver.
                    var error: NSError?
                    var result: Result<Outgoing, Error>?
                    NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &error) { archive in
                        result = Result { try Outgoing(url: archive, peer: batch.peer, id: UUID(), bulk: batch.bulk,
                                                      name: url.lastPathComponent + ".zip", resumable: batch.resume) }
                    }
                    if let error { throw error }
                    guard let result else { throw ClipError.invalid(ui("Couldn’t open the file.")) }
                    let job = try result.get()
                    outgoing = job; updated = Date(); lastProgressUpdate = .distantPast
                    status(ui("Waiting for the recipient · ") + job.offer.name!)
                    emit(job.offer, to: job.peer)
                } else {
                    try offer(url: url, to: batch.peer, bulk: batch.bulk, resumable: batch.resume)
                }
                return
            } catch {
                selection?.failed.append(url)
                selection?.remaining = batch.remaining.dropFirst()
                if batch.remaining.count == 1 { finishSelection(error.localizedDescription); return }
            }
        }
        finishSelection(ui("File saved on the other Mac."))
    }
    private func finishSelection(_ text: String) {
        guard let batch = selection else { return }
        selection = nil
        onFailedItems?(batch.peer, batch.failed)
        if batch.failed.isEmpty { status(text, progress: 1); onComplete?(nil) }
        else { status(batch.total == 1 ? text : ui("%1$@ of %2$@ items not sent.", String(batch.failed.count), String(batch.total))) }
    }
    func releaseImage(id: UUID) {
        guard let job = outgoing, job.offer.id == id, !job.released else { return }
        job.released = true
        if job.accepted {
            do { try sendChunks(job) } catch { fail(error.localizedDescription) }
        }
    }
    func accept(id: UUID, destination: URL, directory: ReceiveDirectory? = nil, keepBoth: Bool = false, allowResume: Bool = false) {
        guard let job = incoming, job.offer.id == id, job.writer == nil else { return }
        do {
            job.writer = try ReceivedFile(destination: destination, directory: directory, keepBoth: keepBoth, expectedSize: job.offer.size!); updated = Date()
            status(ui("Receiving · ") + (job.offer.name ?? ui("File")), progress: 0)
            let window = job.offer.bulk == true ? FilePacket.bulkWindow : FilePacket.maxChunkWindow
            job.resumable = allowResume && job.offer.resumable == true
            emit(FilePacket(kind: .accept, id: id, chunkWindow: window, bulk: job.offer.bulk, resumable: job.resumable ? true : nil), to: job.peer)
        } catch { fail(error.localizedDescription) }
    }
    func decline(id: UUID) { if activeID == id { cancel() } }
    func disconnected() {
        guard busy else { return }
        generation += 1
        guard outgoing?.resumable == true || incoming?.resumable == true else {
            fail(ui("Transfer cancelled because the connection closed."), notify: false); return
        }
        if suspendedAt == nil {
            suspendedAt = Date()
            transferLog.notice("transfer_suspended")
        }
        status(ui("Waiting to resume transfer…"))
    }
    func reconnected(to device: String, supportsResume: Bool) {
        guard let paused = suspendedAt else { return }
        guard supportsResume, device == peer, Date().timeIntervalSince(paused) < 600 else {
            fail(ui("Transfer expired. Send the file again."), notify: false); return
        }
        guard let job = outgoing else { return }
        var request = job.offer
        request.continuation = true
        emit(request, to: device)
    }
    private func resume(_ request: FilePacket, from device: String) throws {
        guard let paused = suspendedAt, Date().timeIntervalSince(paused) < 600, let job = incoming, job.resumable, job.peer == device,
              job.offer.id == request.id, job.offer.name == request.name, job.offer.size == request.size,
              let writer = job.writer, let digest = writer.checkpoint else {
            emit(FilePacket(kind: .cancel, id: request.id), to: device)
            if device == peer && activeID == request.id { fail(ui("File verification failed. Send the file again."), notify: false) }
            return
        }
        suspendedAt = nil; updated = Date()
        status(ui("Receiving · ") + (job.offer.name ?? ui("File")), progress: Double(writer.count) / Double(max(1, job.offer.size ?? 0)))
        emit(FilePacket(kind: .accept, id: request.id, offset: writer.count, digest: digest,
                        chunkWindow: FilePacket.bulkWindow, bulk: true, resumable: true, continuation: true), to: device)
    }
    private func resume(_ reply: FilePacket) throws {
        guard let paused = suspendedAt, Date().timeIntervalSince(paused) < 600, let job = outgoing, job.resumable, let offset = reply.offset,
              job.stamp != nil, job.stamp == FileStamp(job.handle),
              let hash = offset == job.confirmed ? job.confirmedHash : job.pending.first(where: { $0.end == offset })?.hash,
              Data(hash.finalize()) == reply.digest else { throw ClipError.invalid(ui("File verification failed. Send the file again.")) }
        try job.handle.seek(toOffset: UInt64(offset))
        transferLog.notice("transfer_resumed offset=\(offset, privacy: .public)")
        job.offset = offset; job.confirmed = offset; job.hash = hash; job.confirmedHash = hash
        job.pending.removeAll(); job.window = ReceiptWindow(); job.finishing = false; job.chunkWindow = reply.chunkWindow ?? 1
        suspendedAt = nil; updated = Date()
        status(ui("Sending · ") + (job.offer.name ?? ui("File")), progress: Double(offset) / Double(max(1, job.offer.size ?? 0)))
        try sendChunks(job)
    }
    func receive(_ message: FilePacket, from peer: String) {
        do {
            try message.validate()
            if message.continuation == true && message.kind == .offer { try resume(message, from: peer); return }
            if message.kind == .offer {
                guard !busy else { emit(FilePacket(kind: .cancel, id: message.id), to: peer); return }
                incoming = Incoming(offer: message, peer: peer); updated = Date()
                status(ui("Review incoming file · ") + (message.name ?? ui("File")))
                onOffer?(peer, message); return
            }
            guard peer == self.peer, message.id == activeID else { return }
            if message.continuation == true { try resume(message); return }
            guard suspendedAt == nil || message.kind == .cancel else { return }
            updated = Date()
            switch message.kind {
            case .accept:
                guard let job = outgoing, !job.accepted, !job.finishing, message.bulk == job.offer.bulk else { throw ClipError.invalid(ui("Unexpected file acceptance.")) }
                job.resumable = job.offer.resumable == true && message.resumable == true
                job.accepted = true
                job.chunkWindow = message.chunkWindow ?? 1
                if job.released {
                    status(ui("Sending · ") + (job.offer.name ?? ui("File")), progress: 0)
                    try sendChunks(job)
                }
            case .ack:
                guard let job = outgoing, let first = job.pending.first, message.offset == first.end else { throw ClipError.invalid(ui("Invalid file receipt.")) }
                job.pending.removeFirst(); job.confirmed = first.end; job.confirmedHash = first.hash
                let elapsed = ProcessInfo.processInfo.systemUptime - first.sent
                job.window.observe(elapsed)
                if first.end < job.offer.size! {
                    status(ui("Sending · ") + (job.offer.name ?? ui("File")), progress: Double(first.end) / Double(job.offer.size!))
                }
                try sendChunks(job)
            case .chunk:
                guard let job = incoming, message.bulk == job.offer.bulk, let writer = job.writer, let bytes = message.bytes, let offset = message.offset else { throw ClipError.invalid(ui("Accept the file before saving it.")) }
                try writer.append(bytes, offset: offset, size: job.offer.size!)
                status(ui("Receiving · ") + job.offer.name!, progress: Double(writer.count) / Double(max(1, job.offer.size!)))
                emit(FilePacket(kind: .ack, id: message.id, offset: writer.count), to: peer)
            case .finish:
                guard let job = incoming, let writer = job.writer, let digest = message.digest else { throw ClipError.invalid(ui("This file hasn’t been accepted.")) }
                try writer.finish(size: job.offer.size!, digest: digest)
                let destination = writer.destination; incoming = nil
                emit(FilePacket(kind: .complete, id: message.id), to: peer)
                onReceiveFinished?(message.id, true)
                status(ui("File saved · ") + destination.lastPathComponent, progress: 1); onComplete?(destination)
            case .complete:
                guard let job = outgoing, job.finishing else { throw ClipError.invalid(ui("Unexpected transfer completion.")) }
                let duration = ProcessInfo.processInfo.systemUptime - job.transferStart
                if duration > 0 {
                    let rate = Int(Double(job.confirmed) / duration / 1000)
                    transferLog.notice("file_verified elapsed_ms=\(Int(duration * 1000), privacy: .public) rate_kB_s=\(rate, privacy: .public)")
                }
                outgoing = nil
                if let batch = selection { selection?.remaining = batch.remaining.dropFirst(); advance() }
                else { status(ui("File saved on the other Mac."), progress: 1); onComplete?(nil) }
            case .cancel: fail(ui("Transfer cancelled."), notify: false)
            case .offer: break
            }
        } catch { if self.peer == peer, activeID == message.id { fail(error.localizedDescription) } }
    }
    private func sendChunks(_ job: Outgoing) throws {
        if job.transferStart == 0 { job.transferStart = ProcessInfo.processInfo.systemUptime }
        let size = job.offer.size!
        let capacity = job.offer.bulk == true ? BulkBlock.capacity : FilePacket.chunkSize
        while outgoing === job && job.pending.count < min(job.chunkWindow, job.window.limit, job.window.inputLimit) && job.offset < size {
            let offset = job.offset
            let data = try job.handle.read(upToCount: min(capacity, Int(size - offset))) ?? Data()
            guard !data.isEmpty else { throw ClipError.invalid(ui("The file changed during transfer. Send it again.")) }
            job.offset += Int64(data.count); job.hash.update(data: data)
            job.pending.append((job.offset, job.hash, ProcessInfo.processInfo.systemUptime))
            emit(FilePacket(kind: .chunk, id: job.offer.id, offset: offset, bytes: data, bulk: job.offer.bulk), to: job.peer)
        }
        guard outgoing === job, job.offset == size, job.pending.isEmpty, !job.finishing else { return }
        guard (try job.handle.read(upToCount: 1) ?? Data()).isEmpty else { throw ClipError.invalid(ui("The file size changed. Send it again.")) }
        guard job.stamp == FileStamp(job.handle) else { throw ClipError.invalid(ui("The file changed during transfer. Send it again.")) }
        job.finishing = true
        status(ui("Verifying file…"))
        emit(FilePacket(kind: .finish, id: job.offer.id, digest: Data(job.hash.finalize())), to: job.peer)
    }
    private func emit(_ packet: FilePacket, to peer: String) {
        guard let send else { fail(ui("Connect to a Mac to send files."), notify: false); return }
        let epoch = generation
        send(peer, packet) { [weak self] success in
            guard let self, !success, self.generation == epoch, self.activeID == packet.id else { return }
            if self.outgoing?.resumable == true || self.incoming?.resumable == true { self.disconnected(); return }
            self.fail(ui("Couldn’t send the file. Check the connection."), notify: false)
        }
    }
    func cancel() { selection = nil; if busy { fail(ui("File transfer cancelled.")) } }
    private func fail(_ message: String, notify: Bool = true) {
        if let incoming { onReceiveFinished?(incoming.offer.id, false) }
        suspendedAt = nil
        let id = activeID, peer = self.peer; outgoing = nil; incoming = nil
        if notify, let id, let peer { emit(FilePacket(kind: .cancel, id: id), to: peer) }
        if let batch = selection {
            selection?.failed.append(contentsOf: batch.remaining)
            finishSelection(message)
        } else { status(message) }
    }
    private func status(_ text: String, progress: Double? = nil) {
        if let progress, busy, progress > 0, progress < 1 {
            guard Date().timeIntervalSince(lastProgressUpdate) >= 0.1 else { return }
            lastProgressUpdate = Date()
        }
        let prefix = selection.map { $0.total > 1 ? "\($0.total - $0.remaining.count + 1)/\($0.total) · " : "" } ?? ""
        onStatus?(prefix + text, progress, busy)
    }
    func checkTimeout(now: Date = Date()) {
        if let paused = suspendedAt {
            if now.timeIntervalSince(paused) >= 600 { fail(ui("Transfer expired. Send the file again.")) }
            return
        }
        let waiting = incoming?.writer == nil && incoming != nil || outgoing?.offset == 0 && outgoing?.finishing == false
        // A resumable transfer must survive the transport's 90 s idle detection.
        let resumable = incoming?.resumable == true || outgoing?.resumable == true
        if busy, now.timeIntervalSince(updated) > (waiting || resumable ? 120 : 30) { fail(ui("Transfer cancelled after a timeout.")) }
    }
}

// File I/O and hashing stay off the input event-tap run loop. Only UI/network
// callbacks cross to main; every worker state transition is serialized.
final class FileTransfer {
    private let queue = DispatchQueue(label: "dev.nearclip.files", qos: .utility)
    private let worker = FileTransferWorker()
    private var pendingPackets = 0
    private var overloaded = false
    private var generation: UInt64 = 0
    private var timer: Timer?
    private(set) var transferSize: Int64?
    private(set) var sending = false
    func observeInput(_ ms: Double) {
        guard busy && sending else { return }
        queue.async { [self] in worker.observeInput(ms) }
    }
    private(set) var busy = false
    private(set) var activeID: UUID?
    var send: ((String, FilePacket, @escaping (Bool) -> Void) -> Void)?
    var onOffer: ((String, FilePacket) -> Void)?
    var onStatus: ((String, Double?, Bool) -> Void)?
    var onComplete: ((URL?) -> Void)?
    var onReceiveFinished: ((UUID, Bool) -> Void)?
    var onFailedItems: ((String, [URL]) -> Void)?
    init() {
        worker.onFailedItems = { [weak self] peer, urls in DispatchQueue.main.async { self?.onFailedItems?(peer, urls) } }
        worker.onReceiveFinished = { [weak self] id, success in DispatchQueue.main.async { self?.onReceiveFinished?(id, success) } }
        worker.send = { [weak self] peer, packet, reply in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard let send = self.send else { self.queue.async { reply(false) }; return }
                send(peer, packet) { [weak self] success in self?.queue.async { reply(success) } }
            }
        }
        worker.onStatus = { [weak self] text, progress, busy in
            guard let self else { return }; let id = self.worker.activeID, size = self.worker.transferSize, sending = self.worker.sending
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.transferSize = size; self.sending = sending
                self.busy = busy; self.activeID = id
                if !busy {
                    if self.pendingPackets == 0 { self.overloaded = false }
                    self.stopTimer()
                } else {
                    self.startTimer()
                }
                self.onStatus?(text, progress, busy)
            }
        }
        worker.onOffer = { [weak self] peer, offer in DispatchQueue.main.async { self?.onOffer?(peer, offer) } }
        worker.onComplete = { [weak self] url in DispatchQueue.main.async { self?.onComplete?(url) } }
    }
    deinit { timer?.invalidate() }
    func startTimer() {
        guard busy, timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkTimeout() }
        timer.tolerance = 0.25
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func stopTimer() {
        timer?.invalidate(); timer = nil
    }
    func offer(url: URL, to peer: String, id: UUID = UUID(), keeping source: DragSourceFile? = nil, preparePreview: Bool = false, bulk: Bool = false, resumable: Bool = false) throws {
        guard !busy else { throw ClipError.invalid(ui("Finish the current file transfer first.")) }
        generation &+= 1
        let offerGeneration = generation
        busy = true; activeID = id; startTimer(); onStatus?(ui("Preparing file…"), nil, true)
        queue.async { [self] in
            do { try withExtendedLifetime(source) { try worker.offer(url: url, to: peer, id: id, preparePreview: preparePreview, bulk: bulk, resumable: resumable) } }
            catch {
                let message = error.localizedDescription
                let workerBusy = worker.busy
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == offerGeneration else { return }
                    self.busy = workerBusy
                    if !workerBusy { self.activeID = nil; self.stopTimer() }
                    self.onStatus?(message, nil, workerBusy)
                }
            }
        }
    }
    func sendSelection(_ urls: [URL], to peer: ConnectedPeer) {
        guard !busy else { return }
        generation &+= 1
        let offerGeneration = generation
        busy = true; startTimer(); onStatus?(ui("Preparing file…"), nil, true)
        queue.async { [self] in
            do { try worker.sendSelection(urls, to: peer.device, bulk: peer.features.contains(SharingFeature.bulk),
                                          resume: peer.features.contains(SharingFeature.resume)) }
            catch {
                let message = error.localizedDescription
                let workerBusy = worker.busy
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == offerGeneration else { return }
                    self.busy = workerBusy
                    if !workerBusy { self.activeID = nil; self.stopTimer() }
                    self.onStatus?(message, nil, workerBusy)
                }
            }
        }
    }
    func reconnected(_ peer: ConnectedPeer) {
        queue.async { [self] in worker.reconnected(to: peer.device, supportsResume: peer.features.isSuperset(of: [SharingFeature.bulk, SharingFeature.resume])) }
    }
    func receive(_ packet: FilePacket, from peer: String) {
        guard !overloaded else { return }
        guard pendingPackets < FilePacket.bulkWindow + 4 else { overloaded = true; cancel(); return }
        pendingPackets += 1
        queue.async { [self] in
            worker.receive(packet, from: peer)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingPackets = max(0, self.pendingPackets - 1)
                if self.pendingPackets == 0 && !self.busy { self.overloaded = false }
            }
        }
    }
    func releaseImage(id: UUID) { queue.async { [self] in worker.releaseImage(id: id) } }
    func accept(id: UUID, destination: URL, directory: ReceiveDirectory? = nil, keepBoth: Bool = false, allowResume: Bool = false) { queue.async { [self] in worker.accept(id: id, destination: destination, directory: directory, keepBoth: keepBoth, allowResume: allowResume) } }
    func decline(id: UUID) { queue.async { [self] in worker.decline(id: id) } }
    func cancel() { queue.async { [self] in worker.cancel() } }
    func disconnected() {
        queue.async { [self] in
            worker.disconnected()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.pendingPackets == 0 && !self.busy { self.overloaded = false }
            }
        }
    }
    func checkTimeout(now: Date = Date()) { queue.async { [self] in worker.checkTimeout(now: now) } }
    func stop() {
        stopTimer()
        queue.async { [self] in
            worker.cancel()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.pendingPackets == 0 && !self.busy { self.overloaded = false }
            }
        }
    }
}
