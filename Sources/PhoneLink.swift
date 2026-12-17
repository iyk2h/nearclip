import AppKit
import Network
import CryptoKit
import CoreImage

// Short-lived invitation. The QR secret never goes onto the network or into defaults.
// Android proves possession before this Mac emits anything except the random challenge.
struct PhoneCipher {
    let proof: Data
    private let key: SymmetricKey
    private var counter: UInt64 = 0
    init(secret: Data, challenge: Data) {
        func derive(_ purpose: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(("NearClip phone v1 " + purpose).utf8) + challenge,
                                                  using: SymmetricKey(data: secret)))
        }
        proof = derive("proof"); key = SymmetricKey(data: derive("events"))
    }
    func accepts(_ data: Data) -> Bool {
        // Compare tags using CryptoKit's constant-time MAC validation.
        let tag = HMAC<SHA256>.authenticationCode(for: proof, using: key)
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: data, using: key)
    }
    mutating func seal(_ event: String) throws -> Data {
        let bytes = Data(event.utf8)
        guard bytes.count <= 2048, counter < UInt64.max else { throw CocoaError(.fileWriteUnknown) }
        counter += 1
        var number = counter.bigEndian
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + withUnsafeBytes(of: &number) { Data($0) })
        let sealed = try AES.GCM.seal(bytes, using: key, nonce: nonce)
        var length = UInt32(sealed.ciphertext.count + sealed.tag.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + sealed.ciphertext + sealed.tag
    }
}

private final class PhonePad: NSPanel {
    var send: (String)->Void = { _ in }
    var take: ()->Bool = { false }
    var releaseInput: ()->Void = {}
    private(set) var captured = false
    private var returnPoint: CGPoint?
    private var dx = 0.0, dy = 0.0
    private var previous: NSRunningApplication?
    private var tracking: NSTrackingArea?
    override var canBecomeKey: Bool { true }
    private let hint = NSTextField(labelWithString: "")
    func arm() {
        guard let screen = NSScreen.main, let view = contentView else { return }
        let rect = screen.visibleFrame
        setFrame(CGRect(x:rect.midX-112,y:rect.maxY-28,width:224,height:28),display:true)
        hint.frame = view.bounds; hint.alignment = .center; hint.font = .systemFont(ofSize: 13, weight: .medium)
        hint.stringValue = ui("Move here to control Android")
        view.addSubview(hint)
        let area = NSTrackingArea(rect: view.bounds, options:[.mouseEnteredAndExited,.activeAlways],owner:self,userInfo:nil)
        view.addTrackingArea(area); tracking = area
        level = .floating; hidesOnDeactivate = false; acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        orderFrontRegardless()
    }
    override func mouseEntered(with event: NSEvent) {
        _ = capture(explicit: false)
    }
    @discardableResult func capture(explicit: Bool) -> Bool {
        if captured { return true }
        guard NSEvent.pressedMouseButtons == 0, let main = NSScreen.screens.first, take() else { return false }
        previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps:true)
        makeKeyAndOrderFront(nil)
        guard isKeyWindow else { releaseInput(); return false }
        // Route clicks to this panel even when entered from the device list.
        let original = CGEvent(source:nil)?.location
        let target = CGPoint(x:frame.midX,y:main.frame.maxY-frame.midY)
        if explicit && CGWarpMouseCursorPosition(target) != .success { releaseInput(); return false }
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            if explicit, let original { CGWarpMouseCursorPosition(original) }
            releaseInput(); return false
        }
        returnPoint = explicit ? original : nil
        dx = 0; dy = 0
        captured = true; NSCursor.hide()
        hint.stringValue = ui("Android · Esc to return")
        send("enter")
        return captured
    }
    override func resignKey() { super.resignKey(); relinquish() }
    func relinquish(restore: Bool = false) {
        guard captured else { return }
        captured = false
        CGAssociateMouseAndMouseCursorPosition(1); NSCursor.unhide()
        hint.stringValue = ui("Move here to control Android")
        releaseInput(); send("exit")
        if restore {
            if let returnPoint { CGWarpMouseCursorPosition(returnPoint) }
            else if let frame = screen?.visibleFrame, let main = NSScreen.screens.first {
                CGWarpMouseCursorPosition(CGPoint(x:frame.midX,y:main.frame.maxY-frame.maxY+65))
            }
            previous?.activate(options:[])
        }
        returnPoint = nil; previous = nil
    }
    override func sendEvent(_ event: NSEvent) {
        guard captured else { super.sendEvent(event); return }
        switch event.type {
        case .mouseMoved,.leftMouseDragged:
            dx += event.deltaX; dy += event.deltaY
            let x = Int(dx), y = Int(dy)
            dx -= Double(x); dy -= Double(y)
            if x != 0 || y != 0 { send("move \(x) \(y)") }
        case .leftMouseDown: send("down")
        case .leftMouseUp: send("up")
        case .rightMouseDown: send("back")
        case .scrollWheel: send("scroll \(Int(event.scrollingDeltaY))")
        case .keyDown:
            if event.keyCode == 53 { relinquish(restore:true); return }
            guard event.modifierFlags.intersection([.command,.control,.option]).isEmpty else { return }
            if event.keyCode == 51 { send("delete") }
            else if event.keyCode == 36 { send("return") }
            else if let text = event.characters, !text.isEmpty, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                send("text " + Data(text.utf8).base64EncodedString())
            }
        case .keyUp,.flagsChanged,.rightMouseUp: break
        default: super.sendEvent(event)
        }
    }
}

final class PhoneLink: NSObject, NSWindowDelegate {
    private(set) var inlineCode: NSImage?
    private(set) var inline = false
    var onFailure: ()->Void = {}
    var onChange: ()->Void = {}
    var take: ()->Bool = { false }
    var releaseInput: ()->Void = {}
    private var listener: NWListener?
    private var socket: NWConnection?
    private var invitation: NSWindow?
    private var pad: PhonePad?
    private var cipher: PhoneCipher?
    private var timer: Timer?
    private var pending = 0
    func control() -> Bool { connected && pad?.capture(explicit:true) == true }
    var running: Bool { listener != nil || socket != nil }
    var connected: Bool { cipher != nil }
    func open(address: String, inline: Bool = false) throws {
        stop()
        let secret = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host:.init(address),port:.any)
        let server = try NWListener(using:params)
        self.inline = inline
        listener = server
        server.stateUpdateHandler = { [weak self,weak server] state in
            guard let self, let server, self.listener === server else { return }
            switch state {
            case .ready:
                guard let port = server.port else { self.stop(); return }
                self.showQR("NC1|\(address)|\(port.rawValue)|\(secret.base64EncodedString())")
            case .failed: self.stop(); self.onFailure()
            default: break
            }
        }
        server.newConnectionHandler = { [weak self,weak server] client in
            guard let self, let server, self.listener === server, self.socket == nil else { client.cancel(); return }
            self.socket = client
            let challenge = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
            let session = PhoneCipher(secret:secret,challenge:challenge)
            client.start(queue:.main)
            client.send(content:challenge, completion:.contentProcessed { _ in })
            DispatchQueue.main.asyncAfter(deadline:.now()+5) { [weak self, weak client] in
                guard let self, let client, self.socket === client, !self.connected else { return }
                self.socket = nil; client.cancel()
            }
            client.receive(minimumIncompleteLength:32, maximumLength:32) { [weak self,weak client] data,_,_,error in
                guard let self, let client, self.socket === client else { return }
                guard error == nil, let data, session.accepts(data) else { self.socket=nil; client.cancel(); return }
                self.startControl(client,session)
            }
        }
        server.start(queue:.main); onChange()
        DispatchQueue.main.asyncAfter(deadline:.now()+120) { [weak self,weak server] in
            if let server, self?.listener === server { self?.stop() }
        }
    }
    private func showQR(_ invitationText:String) {
        guard let qr = CIFilter(name:"CIQRCodeGenerator") else { stop(); return }
        qr.setValue(Data(invitationText.utf8),forKey:"inputMessage")
        guard let image = qr.outputImage?.transformed(by:.init(scaleX:6,y:6)) else { stop(); return }
        if inline {
            // Leave a white quiet zone around the modules in dark mode.
            let rep = NSCIImageRep(ciImage:image)
            let icon = NSImage(size:NSSize(width:rep.size.width+48,height:rep.size.height+48))
            icon.lockFocus()
            NSColor.white.setFill()
            NSRect(origin:.zero,size:icon.size).fill()
            rep.draw(at:NSPoint(x:24,y:24))
            icon.unlockFocus()
            inlineCode = icon
            onChange()
            return
        }
        let w = NSWindow(contentRect:.init(x:0,y:0,width:420,height:442),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.title = ui("Connect Android"); w.isReleasedWhenClosed=false; w.sharingType = .none
        let label = NSTextField(wrappingLabelWithString:ui("Scan with NearClip on your phone. This code expires in two minutes."))
        label.frame = .init(x:26,y:370,width:368,height:50); label.alignment = .center
        let view = NSImageView(frame:.init(x:0,y:0,width:420,height:360))
        view.wantsLayer = true; view.layer?.backgroundColor=NSColor.white.cgColor
        let rep = NSCIImageRep(ciImage:image); let icon = NSImage(size:rep.size); icon.addRepresentation(rep)
        view.image = icon
        w.contentView?.addSubview(label); w.contentView?.addSubview(view)
        invitation = w; w.delegate=self; w.center(); NSApp.activate(ignoringOtherApps:true); w.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { if notification.object as? NSWindow === invitation { stop() } }
    private func startControl(_ client:NWConnection,_ session:PhoneCipher) {
        listener?.cancel(); listener=nil; invitation?.delegate=nil; invitation?.orderOut(nil); invitation=nil
        inlineCode=nil; inline=false
        cipher=session
        let pad = PhonePad(contentRect:.zero,styleMask:[.borderless],backing:.buffered,defer:false)
        pad.isReleasedWhenClosed=false; pad.take=take; pad.releaseInput=releaseInput
        pad.send = { [weak self] in self?.send($0) }
        self.pad=pad; pad.arm(); send("ready")
        client.receive(minimumIncompleteLength:1,maximumLength:1) { [weak self,weak client] _,_,_,_ in
            if let client, self?.socket === client { self?.stop() }
        }
        let beat = Timer(timeInterval:1,repeats:true) { [weak self] _ in self?.send("ping") }
        timer=beat; RunLoop.main.add(beat,forMode:.common); onChange()
    }
    private func send(_ event:String) {
        guard let client=socket, cipher != nil else { return }
        guard pending < 128, let bytes = try? cipher?.seal(event) else { stop(); return }
        pending += 1
        client.send(content:bytes,completion:.contentProcessed { [weak self, weak client] error in
            guard let self, let client, self.socket === client else { return }
            self.pending -= 1
            if error != nil { self.stop() }
        })
    }
    func stop() {
        inlineCode=nil; inline=false
        cipher=nil; pending=0; timer?.invalidate(); timer=nil
        pad?.relinquish(); pad?.orderOut(nil); pad=nil
        invitation?.delegate=nil; invitation?.orderOut(nil); invitation=nil
        socket?.cancel(); socket=nil; listener?.cancel(); listener=nil; onChange()
    }
}
