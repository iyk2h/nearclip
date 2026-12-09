import UniformTypeIdentifiers
import WebKit
import AppKit
import CryptoKit

// Opt-in diagnostic with synthetic identities. Never touches the user's clipboard or Keychain.
final class BundledSmoke {
    private var a: NearbyPairing!
    private var b: NearbyPairing!
    private var ta: LocalTransport?
    private var tb: LocalTransport?
    private var timer: Timer?
    private var started = Date()
    private var codeA: String?
    private var codeB: String?
    private var began = false
    private var transferring = false
    private var received = false
    private let filesA = FileTransfer()
    private let filesB = FileTransfer()
    private var fileStarted = false
    private var fileDone = false
    private var layoutSent = false
    private var layoutReceived = false
    private var folder: URL?
    private var complete: ((Bool) -> Void)?
    func run(complete: @escaping (Bool) -> Void) {
        self.complete = complete
        a = NearbyPairing(device: UUID().uuidString, name: "NearClip test A")
        b = NearbyPairing(device: UUID().uuidString, name: "NearClip test B")
        a.onCandidates = { [weak self] candidates in
            guard let self, !self.began, candidates.contains(where: { $0.device == self.b.device }) else { return }
            self.began = true; self.a.connect(device: self.b.device)
        }
        a.onVerify = { _, _, reply in reply(true) }; b.onVerify = { _, _, reply in reply(true) }
        a.onPaired = { [weak self] code, _ in self?.codeA = code; self?.a.endDiscovery() }; b.onPaired = { [weak self] code, _ in self?.codeB = code; self?.b.endDiscovery() }
        a.onStatus = { print("Pairing A:", $0) }; b.onStatus = { print("Pairing B:", $0) }
        a.start(); b.start()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func tick() {
        if Date().timeIntervalSince(started) > 25 { finish(false); return }
        if let codeA, codeA == codeB, !transferring {
            transferring = true
            print("PASS: packaged app discovers and pairs through Bonjour")
            a.stop(); b.stop()
            do {
                let ta = try LocalTransport(code: codeA, device: a.device, name: "Test A")
                let tb = try LocalTransport(code: codeA, device: b.device, name: "Test B")
                self.ta = ta; self.tb = tb
                tb.onClip = { [weak self] clip in self?.received = clip.payload.data == Data("synthetic smoke test".utf8) }
                ta.start(); tb.start()
            } catch { finish(false) }
        }
        if let ta, let tb, ta.peerCount == 1, tb.peerCount == 1, !received {
            ta.send(ClipMessage(id: UUID(), stamp: .init(counter: 1, device: a.device), payload: .init(type: "public.utf8-plain-text", data: Data("synthetic smoke test".utf8))))
        }
        if received && !fileStarted {
            fileStarted = true
            print("PASS: packaged app authenticates and transfers synthetic clipboard content")
            startFileCheck()
        }
        if fileDone && !layoutSent {
            layoutSent = true
            print("PASS: packaged app streams and verifies a synthetic file")
            ta?.sendFeature(FeaturePacket(mouse: MousePacket(kind: .layout, layout: ScreenLayout(revision: 1, author: a.device, left: a.device, right: b.device))), to: b.device)
        }
        if layoutReceived { print("PASS: packaged app exchanges encrypted screen layout"); finish(true) }
    }
    private func startFileCheck() {
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nearclip-smoke-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); folder = directory
            let source = directory.appendingPathComponent("source.bin"), destination = directory.appendingPathComponent("received.bin")
            let data = Data(repeating: 0xA7, count: 300_123); try data.write(to: source)
            filesA.send = { [weak self] peer, packet, reply in self?.ta?.sendFeature(FeaturePacket(file: packet), to: peer, completion: reply) }
            filesB.send = { [weak self] peer, packet, reply in self?.tb?.sendFeature(FeaturePacket(file: packet), to: peer, completion: reply) }
            ta?.onFeature = { [weak self] peer, packet in if let file = packet.file { self?.filesA.receive(file, from: peer) } }
            tb?.onFeature = { [weak self] peer, packet in
                guard let self else { return }
                if let file = packet.file { self.filesB.receive(file, from: peer) }
                if let layout = packet.mouse?.layout { self.layoutReceived = layout.left == self.a.device && layout.right == self.b.device }
            }
            filesB.onOffer = { [weak self] _, packet in self?.filesB.accept(id: packet.id, destination: destination) }
            filesA.onComplete = { [weak self] _ in self?.fileDone = (try? Data(contentsOf: destination)) == data }
            try filesA.offer(url: source, to: b.device)
        } catch { finish(false) }
    }
    private func finish(_ success: Bool) {
        timer?.invalidate(); timer = nil
        filesA.stop(); filesB.stop()
        a.stop(); b.stop(); ta?.stop(); tb?.stop()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        let cleaned = !a.busy && !b.busy && (ta?.peerCount ?? 0) == 0 && (tb?.peerCount ?? 0) == 0
        print(cleaned ? "PASS: packaged app closes all network sessions" : "FAIL: network cleanup")
        let reply = complete; complete = nil; reply?(success && cleaned)
    }
}

private final class WebDropFixture: NSObject, WKScriptMessageHandler {
    static let type: UTType = {
        if CommandLine.arguments.contains("--zip-fixture") { return .zip }
        if CommandLine.arguments.contains("--movie-fixture") { return .mpeg4Movie }
        return .png
    }()
    static var fileExtension: String { type.preferredFilenameExtension! }
    static var expected: String {
        switch type {
        case .zip: return "UEsDBBQAAAAAAAAAIQB2vCxWFwAAABcAAAAIAAAAbm90ZS50eHROZWFyQ2xpcCBaSVAgZHJvcCB0ZXN0ClBLAQIUAxQAAAAAAAAAIQB2vCxWFwAAABcAAAAIAAAAAAAAAAAAAACAAQAAAABub3RlLnR4dFBLBQYAAAAAAQABADYAAAA9AAAAAAA="
        case .mpeg4Movie: return "AAAAGGZ0eXBpc29tAAAAAGlzb21tcDQy"
        default: return "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgqWr8DwADhAH/SDByBQAAAABJRU5ErkJggg=="
        }
    }
    static func composer(id: UUID) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(WebDropFixture(), name: "result")
        let view = WKWebView(frame: .zero, configuration: config)
        view.loadHTMLString("""
            <style>body,textarea{position:absolute;inset:0;margin:0}</style><textarea></textarea>
            <script>
            if (\(CommandLine.arguments.contains("--refresh-target"))) {
                const button = document.createElement('button');
                button.textContent = 'Refresh composer';
                button.style.cssText = 'position:absolute;inset:0';
                button.onclick = () => button.replaceWith(document.createElement('textarea'));
                document.querySelector('textarea').replaceWith(button);
            }
            let fileHover;
            document.ondragenter = event => {
                event.preventDefault();
                document.querySelector('textarea')?.replaceWith('Attach here');
            };
            document.ondragover = event => { event.preventDefault(); event.dataTransfer.dropEffect = 'copy';
                if (event.dataTransfer.types.includes('Files')) fileHover ??= performance.now(); };
            if (\(CommandLine.arguments.contains("--cancel-target"))) {
                document.ondragleave = () => { if (fileHover !== undefined)
                    setTimeout(() => window.webkit.messageHandlers.result.postMessage('cancelled'), 400); };
            }
            let drops = 0;
            document.ondrop = async event => {
                if (++drops > 1) { window.webkit.messageHandlers.result.postMessage('duplicate drop'); return; }
                if (\(CommandLine.arguments.contains("--cancel-target"))) {
                    window.webkit.messageHandlers.result.postMessage('unexpected drop'); return;
                }
                event.preventDefault();
                if (\(CommandLine.arguments.contains("--held-target")) && !(performance.now() - fileHover >= 300)) return;
                const file = event.dataTransfer.files[0];
                if (file?.name !== '\(id.uuidString).\(fileExtension)' || file.type !== '\(type.preferredMIMEType!)') return;
                if (\(type == .png)) {
                    const image = await createImageBitmap(file);
                    if (image.width !== 1 || image.height !== 1) return;
                }
                const bytes = new Uint8Array(await file.arrayBuffer());
                window.webkit.messageHandlers.result.postMessage(btoa(String.fromCharCode(...bytes)));
            };
            if (\(CommandLine.arguments.contains("--decline-target"))) {
                let checked = false;
                document.ondragover = event => {
                    event.preventDefault(); event.dataTransfer.dropEffect = 'none';
                    if (!checked) setTimeout(() => window.webkit.messageHandlers.result.postMessage('declined'), 3150);
                    checked = true;
                };
                document.ondrop = () => window.webkit.messageHandlers.result.postMessage('unexpected drop');
            }
            </script>
            """, baseURL: nil)
        return view
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if CommandLine.arguments.contains("--decline-target") {
            guard message.body as? String == "declined" else { exit(1) }
            print("PASS: composer declined the file without attaching it"); fflush(stdout); exit(0)
        }
        if CommandLine.arguments.contains("--cancel-target") {
            guard message.body as? String == "cancelled" else { exit(1) }
            print("PASS: hover ended without delivering the file"); fflush(stdout); exit(0)
        }
        guard message.body as? String == Self.expected else { exit(1) }
        print("PASS: web composer attached the original file after replacing its drop zone"); fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
    }
}

final class AppDropSmoke: NSView {
    private let id: UUID
    init(_ id: UUID) {
        self.id = id
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        if CommandLine.arguments.contains("--refresh-target") {
            let button = NSButton(title: "Refresh composer", target: self, action: #selector(refreshComposer))
            button.frame = bounds
            addSubview(button)
        } else { addComposer() }
        registerForDraggedTypes([.fileURL])
    }
    @objc private func refreshComposer() {
        subviews.forEach { $0.removeFromSuperview() }
        addComposer()
    }
    private func addComposer() {
        let composer = NSTextField(labelWithString: "Message")
        composer.frame = bounds
        composer.unregisterDraggedTypes()
        composer.setAccessibilityLabel("Test message field")
        addSubview(composer)
    }
    required init?(coder: NSCoder) { nil }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Model a chat composer that swaps its input field for a drop target on hover.
        subviews.forEach { $0.removeFromSuperview() }
        print("PASS: test window replaced its composer with a drop zone"); fflush(stdout)
        return .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = FinderFileDrop.fileURL(from: sender.draggingPasteboard), url.lastPathComponent == id.uuidString,
              (try? Data(contentsOf: url)) == Data(id.uuidString.utf8) else { return false }
        print("PASS: target process received the exact native file URL and bytes")
        fflush(stdout); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }; return true
    }
    static func openTarget(_ id: UUID) {
        NSApp.setActivationPolicy(.regular)
        let point = NSEvent.mouseLocation
        if CommandLine.arguments.contains("--edge-target") {
            let checkFocus = CommandLine.arguments.contains("--held-target")
            let name = checkFocus ? id.uuidString + ".png" : id.uuidString
            let expectedBytes = checkFocus ? Data(base64Encoded: WebDropFixture.expected)! : Data(id.uuidString.utf8)
            let edge = FileEdgePanel()
            edge.setFrameOrigin(NSPoint(x: point.x - edge.frame.width / 2, y: point.y - edge.frame.height / 2))
            var stoleFocus = false
            edge.target.enter = { source, location in
                guard let cursor = CGEvent(source: nil)?.location else { return false }
                guard source.url.lastPathComponent == name, hypot(location.x - cursor.x, location.y - cursor.y) < 8 else { return false }
                if checkFocus {
                    guard !NSApp.isActive else { print("FAIL: edge was already frontmost"); exit(1) }
                    _ = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main) { _ in
                        stoleFocus = true
                    }
                    DispatchQueue.main.async {
                        guard edge.target.finishPickup(id: id, url: source.url) else { print("FAIL: could not finish local pickup"); exit(1) }
                    }
                }
                return true
            }
            edge.target.drop = { url in
                guard (try? Data(contentsOf: url)) == expectedBytes else { return false }
                print("PASS: the unlabelled edge accepts a native file drag"); fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + (checkFocus ? 2.5 : 0.5)) {
                    if stoleFocus { print("FAIL: hovering over the drag edge activated NearClip"); exit(1) }
                    if checkFocus { print("PASS: a held drop left the edge app in the background") }
                    exit(0)
                }
                return true
            }
            edge.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { edge.orderOut(nil); exit(1) }
            return
        }
        let window = NSPanel(contentRect: NSRect(x: point.x-50, y: point.y-50, width: 100, height: 100),
                             styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        window.contentView = CommandLine.arguments.contains("--web-target") ? WebDropFixture.composer(id: id) : AppDropSmoke(id)
        window.title = "NearClip drop test"; window.level = .floating; window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { window.orderOut(nil); exit(1) }
    }
    static func start() {
        guard let executable = Bundle.main.executableURL else { exit(1) }
        let id = UUID(), child = Process()
        child.executableURL = executable; child.arguments = ["--app-drop-test-window", id.uuidString]
        let cancel = CommandLine.arguments.contains("--cancel-drag")
        let decline = CommandLine.arguments.contains("--decline-target")
        let held = CommandLine.arguments.contains("--held-drop-smoke")
        let verifyReceipt = CommandLine.arguments.contains("--verify-receipt")
        var sender: LocalTransport?, receiver: LocalTransport?, peerOutcome: DropReceipt.Outcome?
        let senderID = UUID().uuidString, receiverID = UUID().uuidString
        if verifyReceipt {
            do {
                let code = try PairCode.create()
                let a = try LocalTransport(code: code, device: senderID, name: "Drop sender", discovery: false)
                let b = try LocalTransport(code: code, device: receiverID, name: "Drop receiver", discovery: false)
                var pending = PendingDropReceipts()
                pending.begin(id)
                a.onFeature = { peer, packet in
                    if peer == receiverID, let receipt = packet.dropReceipt, pending.finish(receipt.id) {
                        peerOutcome = receipt.outcome
                    }
                }
                b.onListening = { [weak a] in a?.connectLoopback(port: $0, expected: receiverID) }
                sender = a; receiver = b; a.start(); b.start()
            } catch { print("FAIL: could not start drop receipt peers"); exit(1) }
        }
        if CommandLine.arguments.contains("--edge-target") { child.arguments?.append("--edge-target") }
        let refresh = CommandLine.arguments.contains("--refresh-target")
        if refresh { child.arguments?.append("--refresh-target") }
        if cancel { child.arguments?.append("--cancel-target") }
        if decline { child.arguments?.append("--decline-target") }
        let web = held || CommandLine.arguments.contains("--web-drop-smoke")
        if held { child.arguments?.append("--held-target") }
        child.arguments?.append(contentsOf: CommandLine.arguments.filter { ["--movie-fixture", "--zip-fixture"].contains($0) })
        if web { child.arguments?.append("--web-target") }
        do { try child.run() } catch { exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (web ? 1.7 : 1)) {
            guard let point = CGEvent(source: nil)?.location,
                  let drop = AppFileDrop(id: id, name: web ? id.uuidString + "." + WebDropFixture.fileExtension : id.uuidString, point: point, expectedPID: child.processIdentifier) else {
                print("FAIL: test drop window unavailable"); exit(1)
            }
            do {
                let bytes = web ? Data(base64Encoded: WebDropFixture.expected)! : Data(id.uuidString.utf8)
                let staged = held && WebDropFixture.type == .png && !CommandLine.arguments.contains("--edge-target")
                    ? try PreparedDragFile(offer: FilePacket(kind: .offer, id: id, name: drop.name, size: Int64(bytes.count))) : nil
                let file = try staged?.url ?? drop.stage()
                if staged == nil { try (WebDropFixture.type != .png && held ? Data() : bytes).write(to: file) }
                if refresh {
                    let fixture = AXUIElementCreateApplication(child.processIdentifier)
                    var before: AXUIElement?, after: AXUIElement?
                    guard AXUIElementCopyElementAtPosition(fixture, Float(point.x), Float(point.y), &before) == .success,
                          let before, AXUIElementPerformAction(before, kAXPressAction as CFString) == .success,
                          AXUIElementCopyElementAtPosition(fixture, Float(point.x), Float(point.y), &after) == .success,
                          let after, !CFEqual(before, after) else {
                        print("FAIL: test composer did not refresh at the release point"); exit(1)
                    }
                    print("PASS: composer replaced its accessibility element before delivery")
                }
                if CommandLine.arguments.contains("--covered-target") {
                    let cover = NSPanel(contentRect: NSRect(x: NSEvent.mouseLocation.x - 25, y: NSEvent.mouseLocation.y - 25, width: 50, height: 50),
                                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
                    cover.level = .popUpMenu; cover.orderFrontRegardless()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        let covered = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == cover.windowNumber
                        var declined = false
                        if covered { drop.deliver(authorized: { true }) { declined = !$0 } }
                        cover.orderOut(nil); child.terminate()
                        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                        print(declined ? "PASS: a covering window blocks delivery" : "FAIL: covering window check failed (covered=\(covered))")
                        exit(declined ? 0 : 1)
                    }
                    return
                }
                let returning = held && CommandLine.arguments.contains("--return-hover")
                if returning {
                    guard NSEvent.pressedMouseButtons == 0,
                          AppFileDrop(id: id, name: file.lastPathComponent, point: point, expectedPID: child.processIdentifier) != nil else { exit(1) }
                    MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .down), at: point, pressed: [])?.post(tap: .cghidEventTap)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                    guard NSEvent.pressedMouseButtons == 1 else {
                        MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .up), at: point, pressed: [])?.post(tap: .cghidEventTap)
                        print("FAIL: return hover fixture needs a held left button"); exit(1)
                    }
                }
                var completed = false
                let retryHover = CommandLine.arguments.contains("--retire-hover")
                var retryTarget: AppFileDrop?
                var retried = false
                let icon = WebDropFixture.type == .png ? NSImage(data: bytes) : NSWorkspace.shared.icon(for: WebDropFixture.type)
                func finish(_ accepted: Bool, _ source: AppFileDrop, verified: Bool) {
                    completed = accepted == (!cancel && !decline)
                    if let receiver {
                        let result = source.outcome(accepted: accepted, verifiedFile: verified)
                        receiver.sendFeature(FeaturePacket(dropReceipt: DropReceipt(id: id, outcome: result)), to: senderID)
                    }
                }
                drop.deliver(file: file, preview: held ? icon : nil, returningDrag: returning, authorized: { child.isRunning }) { [weak drop] accepted in
                    guard let drop else { return }
                    if !decline, !cancel, !accepted, !retried, let target = retryTarget {
                        guard !drop.isDragging, staged?.verified == true else { print("FAIL: retry raced the first drag"); exit(1) }
                        retried = true
                        DispatchQueue.main.async {
                            target.deliver(file: file, authorized: { child.isRunning }) { finish($0, target, verified: true) }
                        }
                    } else { finish(accepted, drop, verified: !held || drop.releasedVerifiedFile) }
                }
                if held && !CommandLine.arguments.contains("--edge-target") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
                        guard drop.canReleaseHeld(at: point),
                              AppFileDrop(id: id, name: file.lastPathComponent, point: point, expectedPID: child.processIdentifier) != nil else {
                            drop.abort()
                            if returning {
                                MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .up), at: point, pressed: [])?.post(tap: .cghidEventTap)
                            }
                            print("FAIL: target changed while hovering"); exit(1)
                        }
                        if cancel { drop.abort() }
                        else if let staged {
                            guard drop.pinRelease(at: point) else { exit(1) }
                            retryTarget = AppFileDrop(id: id, name: drop.name, point: point, expectedPID: child.processIdentifier)
                            staged.released = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.55) {
                                do {
                                    let writer = try ReceivedFile(destination: staged.transferURL)
                                    try writer.append(bytes, offset: 0, size: Int64(bytes.count))
                                    try writer.finish(size: Int64(bytes.count), digest: Data(SHA256.hash(data: bytes)))
                                    try staged.commitReceivedFile(writer.destination)
                                    guard staged.take() == file else { exit(1) }
                                } catch { print(error); exit(1) }
                                if retryHover || !drop.releaseWhenVerified() { drop.abort() }
                            }
                        } else if WebDropFixture.type != .png {
                            guard drop.pinRelease(at: point) else { exit(1) }
                            do { try bytes.write(to: file, options: .atomic) } catch { exit(1) }
                            guard drop.releaseWhenVerified() else { exit(1) }
                        } else { drop.releaseHeld(at: point) }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                    let received = !child.isRunning && child.terminationStatus == 0
                    if verifyReceipt {
                        sender?.stop(); receiver?.stop()
                        let expected: DropReceipt.Outcome = cancel ? .unconfirmed : (decline ? .appDeclined : .appAccepted)
                        guard peerOutcome == expected else {
                            print("FAIL: expected \(expected.rawValue), received \(peerOutcome?.rawValue ?? "no receipt")")
                            drop.abort()
                            if child.isRunning { child.terminate() }
                            exit(1)
                        }
                        print("PASS: sending peer received \(expected.rawValue) for the matching native drop")
                    }
                    if !received { drop.abort() }
                    if child.isRunning { child.terminate() }
                    withExtendedLifetime(drop) { print(completed && received ? "PASS: native drop completed" : "FAIL: native drop did not complete"); exit(completed && received ? 0 : 1) }
                }
            } catch { print(error); exit(1) }
        }
    }
}
