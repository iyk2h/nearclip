import AppKit
import Network
import CryptoKit
import CoreImage
import Carbon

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

struct PhoneMovement {
    private var x = 0.0, y = 0.0
    static func clamp(_ value: Double) -> Double {
        value.isFinite ? min(3, max(0.25, value)) : 1
    }
    mutating func moveDelta(_ dx: Double, _ dy: Double, speed: Double) -> (Int, Int)? {
        let scale = Self.clamp(speed)
        x += dx * scale; y += dy * scale
        let ix = Int(x), iy = Int(y)
        x -= Double(ix); y -= Double(iy)
        return ix == 0 && iy == 0 ? nil : (ix, iy)
    }
    mutating func move(_ dx: Double, _ dy: Double, speed: Double) -> String? {
        guard let (ix, iy) = moveDelta(dx, dy, speed: speed) else { return nil }
        return "move \(ix) \(iy)"
    }
}

// AppKit owns the marked range. Only commits cross the wire, never partial jamo.
final class PhoneEditor: NSTextView {
    var emit: (String) -> Void = { _ in }
    var emitCompose: (String) -> Void = { _ in }
    var composing: (Bool) -> Void = { _ in }
    private var clearing = false
    private func commit(_ value: String) {
        let normalized = value.precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty, normalized.utf8.count <= 1500 else { return }
        emit("text " + Data(normalized.utf8).base64EncodedString())
    }
    override func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(value, selectedRange:selectedRange, replacementRange:replacementRange)
        let marked = hasMarkedText()
        composing(marked)
        if marked {
            let normalized = string.precomposedStringWithCanonicalMapping
            if normalized.utf8.count <= 1500 {
                emitCompose("compose " + Data(normalized.utf8).base64EncodedString())
            }
        } else {
            emitCompose("compose")
        }
    }
    override func insertText(_ value: Any, replacementRange: NSRange) {
        guard !clearing else { return }
        let text = (value as? NSAttributedString)?.string ?? (value as? String ?? "")
        clearing = true
        super.insertText("", replacementRange: replacementRange)
        string = ""
        setSelectedRange(NSRange(location: 0, length: 0))
        composing(false)
        clearing = false
        commit(text)
    }
    private func clearBuffer() {
        clearing = true
        super.unmarkText()
        string = ""
        setSelectedRange(NSRange(location:0,length:0))
        composing(false)
        clearing = false
    }
    override func unmarkText() {
        if !clearing { finish() }
    }
    func finish(discard: Bool = false) {
        guard !clearing, hasMarkedText() || !string.isEmpty else { return }
        let pending = string
        clearBuffer()
        inputContext?.discardMarkedText()
        if discard { emitCompose("compose") }
        else { commit(pending) }
    }
    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(deleteBackward(_:)):
            if hasMarkedText() {
                super.deleteBackward(nil)
                let marked = hasMarkedText()
                composing(marked)
                if marked {
                    let normalized = string.precomposedStringWithCanonicalMapping
                    emitCompose("compose " + Data(normalized.utf8).base64EncodedString())
                } else {
                    emitCompose("compose")
                }
            } else {
                emit("delete")
            }
        case #selector(deleteForward(_:)):
            finish(); emit("key fdel")
        case #selector(insertNewline(_:)): finish(); emit("return")
        case #selector(insertTab(_:)): finish(); emit("key tab")
        case #selector(insertBacktab(_:)): finish(); emit("key stab")
        case #selector(moveLeft(_:)):
            if !hasMarkedText() { finish(); emit("key left") } else { super.doCommand(by: selector) }
        case #selector(moveRight(_:)):
            if !hasMarkedText() { finish(); emit("key right") } else { super.doCommand(by: selector) }
        case #selector(moveUp(_:)):
            if !hasMarkedText() { finish(); emit("key up") } else { super.doCommand(by: selector) }
        case #selector(moveDown(_:)):
            if !hasMarkedText() { finish(); emit("key down") } else { super.doCommand(by: selector) }
        case #selector(moveLeftAndModifySelection(_:)):
            finish(); emit("key sleft")
        case #selector(moveRightAndModifySelection(_:)):
            finish(); emit("key sright")
        case #selector(moveUpAndModifySelection(_:)):
            finish(); emit("key sup")
        case #selector(moveDownAndModifySelection(_:)):
            finish(); emit("key sdown")
        case #selector(moveToBeginningOfLine(_:)), #selector(moveToBeginningOfDocument(_:)):
            finish(); emit("key home")
        case #selector(moveToEndOfLine(_:)), #selector(moveToEndOfDocument(_:)):
            finish(); emit("key end")
        default: break
        }
    }
}

struct PhoneHotkey: Equatable {
    let code: Int
    let flags: UInt64
    let label: String
    static let `default` = PhoneHotkey(code: 20, flags: 0xC0000, label: "⌃⌥3")
    private static let keypad = [82:29, 83:18, 84:19, 85:20, 86:21, 87:23, 88:22, 89:26, 91:28, 92:25]
    private static let mask: UInt64 = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskShift.rawValue | CGEventFlags.maskCommand.rawValue
    func matches(keyCode: Int, modifierFlags: NSEvent.ModifierFlags) -> Bool {
        let normalized = Self.keypad[keyCode] ?? keyCode
        let mods = UInt64(modifierFlags.rawValue) & Self.mask
        return normalized == code && mods == (flags & Self.mask)
    }
}

// Register only the specific chord and only for a live phone session.
final class PhoneShortcut {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var lastToggle: TimeInterval = 0
    private(set) var activeChord: PhoneHotkey?
    var toggle: () -> Void = {}
    var registered: Bool { hotKey != nil }
    static func carbonModifiers(for flags: UInt64) -> UInt32 {
        let mods = CGEventFlags(rawValue: flags)
        var result: UInt32 = 0
        if mods.contains(.maskCommand) { result |= UInt32(cmdKey) }
        if mods.contains(.maskAlternate) { result |= UInt32(optionKey) }
        if mods.contains(.maskControl) { result |= UInt32(controlKey) }
        if mods.contains(.maskShift) { result |= UInt32(shiftKey) }
        return result
    }
    func enable(_ value: Bool, chord: PhoneHotkey? = .default) {
        let desired = value ? chord : nil
        if desired == activeChord && (desired != nil) == registered { return }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil; handler = nil; activeChord = nil; lastToggle = 0
        guard let desired else { return }
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))]
        let target = GetApplicationEventTarget()
        guard InstallEventHandler(target, { _,event,data in
            guard let event, let data else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x4e435048, id.id == 3 else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<PhoneShortcut>.fromOpaque(data).takeUnretainedValue()
            let now = ProcessInfo.processInfo.systemUptime
            guard now - owner.lastToggle >= 0.25 else { return noErr }
            owner.lastToggle = now
            DispatchQueue.main.async { owner.toggle() }
            return noErr
        }, 1, &events, Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr else { return }
        if RegisterEventHotKey(UInt32(desired.code), Self.carbonModifiers(for: desired.flags),
                               EventHotKeyID(signature: 0x4e435048, id: 3), target, 0, &hotKey) == noErr {
            activeChord = desired
        } else {
            if let handler { RemoveEventHandler(handler) }
            handler = nil; hotKey = nil
        }
    }
    deinit { enable(false) }
}

private final class PhonePad: NSPanel {
    var send: (String)->Void = { _ in }
    var sendMove: (Int, Int) -> Void = { _, _ in }
    var take: ()->Bool = { false }
    var releaseInput: ()->Void = {}
    private(set) var captured = false
    private var returnPoint: CGPoint?
    private var captureTarget: CGPoint?
    private var captureIgnoreUntil: TimeInterval = 0
    private var cursorPinPending = false
    private var displayCursorHidden = false
    var switchChord: PhoneHotkey? = .default
    var speed = 1.0
    private var movement = PhoneMovement()
    private var trackpadScrolling = false
    private var trackpadAccX = 0.0, trackpadAccY = 0.0
    private var lastTrackpadSent: TimeInterval = 0
    private var keyMonitor: Any?
    private var mouseTap: CFMachPort?
    private var mouseTapSource: CFRunLoopSource?
    private let editor = PhoneEditor(frame:.zero)
    private var previous: NSRunningApplication?
    override var canBecomeKey: Bool { true }
    private func positionPanel(on screen: NSScreen, fullscreen: Bool) {
        if fullscreen {
            let union = NSScreen.screens.reduce(screen.frame) { $0.union($1.frame) }
            setFrame(union, display: true)
            backgroundColor = NSColor(white: 0, alpha: 0.005)
            contentView?.layer?.backgroundColor = NSColor(white: 0, alpha: 0.005).cgColor
        } else {
            let vf = screen.visibleFrame
            setFrame(CGRect(x: vf.midX - 2, y: vf.midY - 2, width: 4, height: 4), display: true)
            backgroundColor = .clear
            contentView?.layer?.backgroundColor = NSColor.clear.cgColor
        }
        editor.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
    }
    private func installMouseTap() -> Bool {
        if mouseTap != nil { return true }
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .scrollWheel
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                return MainActor.assumeIsolated {
                    Unmanaged<PhonePad>.fromOpaque(context).takeUnretainedValue().handleTapEvent(type, event)
                }
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        mouseTap = tap
        mouseTapSource = source
        return true
    }
    private func removeMouseTap() {
        if let mouseTap {
            CGEvent.tapEnable(tap: mouseTap, enable: false)
            CFMachPortInvalidate(mouseTap)
        }
        if let mouseTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), mouseTapSource, .commonModes)
        }
        mouseTap = nil
        mouseTapSource = nil
    }
    private func scheduleCursorPin() {
        guard !cursorPinPending, captureTarget != nil else { return }
        cursorPinPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cursorPinPending = false
            guard self.captured, let target = self.captureTarget else { return }
            _ = CGWarpMouseCursorPosition(target)
        }
    }
    private func handleTapEvent(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let mouseTap { CGEvent.tapEnable(tap: mouseTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard captured else { return Unmanaged.passUnretained(event) }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if ProcessInfo.processInfo.systemUptime < captureIgnoreUntil {
                scheduleCursorPin()
                return nil
            }
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            if let (ix, iy) = movement.moveDelta(dx, dy, speed: speed) { sendMove(ix, iy) }
            scheduleCursorPin()
            return nil
        case .leftMouseDown:
            editor.finish(); send("down")
            return nil
        case .leftMouseUp:
            send("up")
            return nil
        case .rightMouseDown:
            editor.finish(); send("back")
            return nil
        case .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return nil
        case .scrollWheel:
            if let ns = NSEvent(cgEvent: event) { handleScroll(ns) }
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }
    private func handleScroll(_ event: NSEvent) {
        if event.hasPreciseScrollingDeltas {
            guard event.momentumPhase.isEmpty else { return }
            if event.phase == .began {
                trackpadScrolling = true; trackpadAccX = 0; trackpadAccY = 0; lastTrackpadSent = 0
                send("scroll_start")
            }
            trackpadAccX += event.scrollingDeltaX
            trackpadAccY += event.scrollingDeltaY
            let ended = event.phase == .ended || event.phase == .cancelled
            if ended {
                let dx = Int(trackpadAccX.rounded()), dy = Int(trackpadAccY.rounded())
                if trackpadScrolling {
                    if abs(dx) >= 1 || abs(dy) >= 1 { send("scroll_move \(dx) \(dy)") }
                    send("scroll_end")
                }
                trackpadScrolling = false; trackpadAccX = 0; trackpadAccY = 0; lastTrackpadSent = 0
            } else {
                if !trackpadScrolling && (abs(trackpadAccX) >= 2 || abs(trackpadAccY) >= 2) {
                    trackpadScrolling = true
                    send("scroll_start")
                }
                let now = event.timestamp
                if trackpadScrolling && (abs(trackpadAccX) >= 2 || abs(trackpadAccY) >= 2) && now - lastTrackpadSent >= 0.028 {
                    let dx = Int(trackpadAccX.rounded()), dy = Int(trackpadAccY.rounded())
                    send("scroll_move \(dx) \(dy)")
                    trackpadAccX = 0; trackpadAccY = 0; lastTrackpadSent = now
                }
            }
        } else {
            let dy = Int((event.scrollingDeltaY * 12).rounded())
            let dx = Int((event.scrollingDeltaX * 12).rounded())
            if abs(dy) >= abs(dx), abs(dy) >= 4 { send("scroll \(dy)") }
            else if abs(dx) >= 4 { send("hscroll \(dx)") }
        }
    }
    func arm() {
        guard let screen = NSScreen.main, let view = contentView else { return }
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        view.wantsLayer = true
        positionPanel(on: screen, fullscreen: false)
        editor.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
        editor.isRichText = false; editor.drawsBackground = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.allowsUndo = false
        editor.textColor = .clear
        editor.insertionPointColor = .clear
        editor.markedTextAttributes = [.foregroundColor: NSColor.clear, .backgroundColor: NSColor.clear]
        editor.selectedTextAttributes = [.foregroundColor: NSColor.clear, .backgroundColor: NSColor.clear]
        editor.font = .systemFont(ofSize: 12)
        editor.emit = { [weak self] event in
            guard let self, self.captured else { return }
            self.send(event)
        }
        editor.emitCompose = { [weak self] event in
            guard let self, self.captured else { return }
            self.send(event)
        }
        view.addSubview(editor)
        isFloatingPanel = true; becomesKeyOnlyIfNeeded = false
        level = .floating; hidesOnDeactivate = false; acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
    }
    @discardableResult func capture(explicit: Bool) -> Bool {
        if captured { return true }
        guard NSEvent.pressedMouseButtons == 0, let main = NSScreen.screens.first, take() else { return false }
        editor.finish(discard: true)
        let activeScreen = NSScreen.main ?? main
        let hasTap = installMouseTap()
        positionPanel(on: activeScreen, fullscreen: !hasTap)
        previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
        if !isKeyWindow {
            let deadline = Date().addingTimeInterval(0.10)
            while !isKeyWindow && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
                orderFrontRegardless()
                makeKeyAndOrderFront(nil)
            }
        }
        guard isKeyWindow, makeFirstResponder(editor) else {
            NSLog("NearClip PhonePad.capture failed: isKeyWindow=\(isKeyWindow)")
            removeMouseTap()
            orderOut(nil); releaseInput(); return false
        }
        editor.inputContext?.activate()
        let original = CGEvent(source:nil)?.location
        let vf = activeScreen.visibleFrame
        let target = CGPoint(x: vf.midX, y: main.frame.maxY - vf.midY)
        captureTarget = target
        _ = CGWarpMouseCursorPosition(target)
        let associated = CGAssociateMouseAndMouseCursorPosition(0) == .success
        if !associated && !hasTap {
            NSLog("NearClip PhonePad.capture failed: CGAssociateMouseAndMouseCursorPosition failed and no tap")
            if explicit, let original { CGWarpMouseCursorPosition(original) }
            removeMouseTap(); captureTarget = nil; orderOut(nil); releaseInput(); return false
        }
        returnPoint = original
        captureIgnoreUntil = ProcessInfo.processInfo.systemUptime + 0.04
        cursorPinPending = false
        movement = PhoneMovement()
        trackpadScrolling = false; trackpadAccX = 0; trackpadAccY = 0; lastTrackpadSent = 0
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.interceptKeyDown(event) ?? event
        }
        captured = true
        NSCursor.hide()
        if CGDisplayHideCursor(CGMainDisplayID()) == .success { displayCursorHidden = true }
        send("enter")
        return captured
    }
    override func resignKey() { super.resignKey(); relinquish() }
    func relinquish(restore: Bool = false) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        removeMouseTap()
        guard captured else { return }
        editor.finish(discard: !restore)
        if trackpadScrolling {
            send("scroll_end")
            trackpadScrolling = false; trackpadAccX = 0; trackpadAccY = 0; lastTrackpadSent = 0
        }
        captured = false
        captureTarget = nil
        captureIgnoreUntil = 0
        cursorPinPending = false
        CGAssociateMouseAndMouseCursorPosition(1)
        if displayCursorHidden { CGDisplayShowCursor(CGMainDisplayID()); displayCursorHidden = false }
        NSCursor.unhide()
        releaseInput(); send("exit")
        if restore {
            if let returnPoint { CGWarpMouseCursorPosition(returnPoint) }
            else if let frame = screen?.visibleFrame, let main = NSScreen.screens.first {
                CGWarpMouseCursorPosition(CGPoint(x:frame.midX,y:main.frame.maxY-frame.maxY+65))
            }
            if NSApp.isActive { previous?.activate(options:[]) }
        }
        returnPoint = nil; previous = nil
        orderOut(nil)
    }
    private func pasteFromMacOrAndroid() {
        guard let raw = NSPasteboard.general.string(forType: .string)?.precomposedStringWithCanonicalMapping,
              !raw.isEmpty else {
            send("edit paste")
            return
        }
        let maxTotal = 16384
        var totalBytes = 0
        var chunk = Data()
        for ch in raw {
            let bytes = Data(String(ch).utf8)
            if totalBytes + bytes.count > maxTotal { break }
            if chunk.count + bytes.count > 1100 {
                send("text " + chunk.base64EncodedString())
                chunk.removeAll(keepingCapacity: true)
            }
            chunk.append(bytes)
            totalBytes += bytes.count
        }
        if !chunk.isEmpty {
            send("text " + chunk.base64EncodedString())
        }
    }
    private func interceptKeyDown(_ event: NSEvent) -> NSEvent? {
        guard captured else { return event }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let switchChord,
           switchChord.matches(keyCode: Int(event.keyCode), modifierFlags: event.modifierFlags) {
            relinquish(restore: true); return nil
        }
        if event.keyCode == 53 {
            if mods.contains(.option) {
                relinquish(restore: true)
            } else {
                editor.finish()
                send("back")
            }
            return nil
        }
        if event.keyCode == 116 { editor.finish(); send("scroll 240"); return nil }
        if event.keyCode == 121 { editor.finish(); send("scroll -240"); return nil }
        if (event.keyCode == 36 || event.keyCode == 76) && mods == .shift {
            editor.finish(); send("newline"); return nil
        }
        if mods.contains(.option) && !mods.contains(.command) && !mods.contains(.control) {
            switch event.keyCode {
            case 51: editor.finish(); send("key wdel")
            case 123: editor.finish(); send(mods.contains(.shift) ? "key swleft" : "key wleft")
            case 124: editor.finish(); send(mods.contains(.shift) ? "key swright" : "key wright")
            default: break
            }
            return nil
        }
        if mods.contains(.command) && !mods.contains(.control) && !mods.contains(.option) {
            switch event.keyCode {
            case 18, 4: editor.finish(); send("nav home")
            case 19: editor.finish(); send("nav recents")
            case 20: editor.finish(); send("nav notifications")
            case 21: editor.finish(); send("nav quicksettings")
            case 33: editor.finish(); send("back")
            case 51: editor.finish(); send("key ldel")
            case 123: editor.finish(); send(mods.contains(.shift) ? "key shome" : "key lhome")
            case 124: editor.finish(); send(mods.contains(.shift) ? "key send" : "key lend")
            case 126: editor.finish(); send(mods.contains(.shift) ? "key sdocstart" : "key docstart")
            case 125: editor.finish(); send(mods.contains(.shift) ? "key sdocend" : "key docend")
            case 0: editor.finish(); send("edit selectAll")
            case 8: editor.finish(); send("edit copy")
            case 7: editor.finish(); send("edit cut")
            case 9: editor.finish(); pasteFromMacOrAndroid()
            case 6: editor.finish(); send(mods.contains(.shift) ? "edit redo" : "edit undo")
            default: break
            }
            return nil
        }
        return event
    }
    override func sendEvent(_ event: NSEvent) {
        guard captured else { super.sendEvent(event); return }
        switch event.type {
        case .mouseMoved,.leftMouseDragged:
            guard mouseTap == nil else { return }
            if let (ix, iy) = movement.moveDelta(event.deltaX, event.deltaY, speed: speed) { sendMove(ix, iy) }
            if let target = captureTarget, let loc = CGEvent(source: nil)?.location,
               abs(loc.x - target.x) > 1.5 || abs(loc.y - target.y) > 1.5 {
                _ = CGWarpMouseCursorPosition(target)
                _ = CGAssociateMouseAndMouseCursorPosition(0)
            }
        case .leftMouseDown:
            guard mouseTap == nil else { return }
            editor.finish(); send("down")
        case .leftMouseUp:
            guard mouseTap == nil else { return }
            send("up")
        case .rightMouseDown:
            guard mouseTap == nil else { return }
            editor.finish(); send("back")
        case .scrollWheel:
            guard mouseTap == nil else { return }
            handleScroll(event)
        case .keyDown:
            if event.keyCode == 53 {
                if event.modifierFlags.contains(.option) { relinquish(restore:true) }
                else { editor.finish(); send("back") }
                return
            }
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return }
            editor.keyDown(with: event)
        case .keyUp, .flagsChanged: super.sendEvent(event)
        case .rightMouseUp: break
        default: super.sendEvent(event)
        }
    }
}

final class PhoneLink: NSObject, NSWindowDelegate {
    static let defaultPort: UInt16 = 52847
    var persistPairing = true
    private(set) var inlineCode: NSImage?
    private(set) var inline = false
    var onFailure: ()->Void = {}
    var onChange: ()->Void = {}
    var take: ()->Bool = { false }
    var releaseInput: ()->Void = {}
    private var listener: NWListener?
    private var reconnectListener: NWListener?
    private var socket: NWConnection?
    private var pendingIncoming: NWConnection?
    private var invitation: NSWindow?
    private var pad: PhonePad?
    private var cipher: PhoneCipher?
    private var timer: Timer?
    private var pending = 0
    private var suspended = false
    private var paused = false
    private var moveAccX = 0
    private var moveAccY = 0
    private var moveFlushWork: DispatchWorkItem?
    private var lastMoveSent: TimeInterval = 0
    var switchChord: PhoneHotkey? = .default {
        didSet {
            pad?.switchChord = switchChord
            if connected && switchChord != oldValue { sendShortcutLabel() }
        }
    }
    var speed = 1.0 { didSet { pad?.speed = speed } }
    private func sendShortcutLabel() { send("shortcut " + (switchChord?.label ?? "")) }
    func returnToMac() { pad?.relinquish(restore:true) }
    func control() -> Bool { connected && pad?.capture(explicit:true) == true }
    var running: Bool { listener != nil || socket != nil }
    var connected: Bool { cipher != nil }
    private static var pairingURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("NearClip", isDirectory: true)
            .appendingPathComponent("android-pairing.key")
    }
    private func loadSavedSecret() -> Data? {
        guard persistPairing, let url = Self.pairingURL,
              let text = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let data = Data(base64Encoded: text), data.count == 32 else { return nil }
        return data
    }
    private func saveSecret(_ secret: Data) {
        guard persistPairing, secret.count == 32, let url = Self.pairingURL else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data(secret.base64EncodedString().utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func clearSavedSecret() {
        guard persistPairing, let url = Self.pairingURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
    private static func tcpParameters(localEndpoint: NWEndpoint? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        if let localEndpoint { params.requiredLocalEndpoint = localEndpoint }
        return params
    }
    func listenForSaved() {
        guard persistPairing, !suspended, !paused, listener == nil, reconnectListener == nil,
              let secret = loadSavedSecret(),
              let fixedPort = NWEndpoint.Port(rawValue: Self.defaultPort) else { return }
        guard let server = try? NWListener(using: Self.tcpParameters(), on: fixedPort) else { return }
        reconnectListener = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            guard let self, let server, self.reconnectListener === server else { return }
            if case .failed = state {
                server.cancel()
                self.reconnectListener = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.listenForSaved()
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] client in
            guard let self, let server, self.reconnectListener === server else { client.cancel(); return }
            self.handleIncoming(client, secret: secret, fromQR: false)
        }
        server.start(queue: .main)
    }
    private func handleIncoming(_ client: NWConnection, secret: Data, fromQR: Bool) {
        pendingIncoming?.cancel()
        pendingIncoming = client
        let challenge = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let session = PhoneCipher(secret:secret,challenge:challenge)
        client.start(queue:.main)
        client.send(content:challenge, completion:.contentProcessed { _ in })
        DispatchQueue.main.asyncAfter(deadline:.now()+5) { [weak self, weak client] in
            guard let self, let client, self.pendingIncoming === client else { return }
            self.pendingIncoming = nil; client.cancel()
        }
        client.receive(minimumIncompleteLength:32, maximumLength:32) { [weak self,weak client] data,_,_,error in
            guard let self, let client, self.pendingIncoming === client else { return }
            guard error == nil, let data, session.accepts(data) else {
                self.pendingIncoming = nil; client.cancel(); return
            }
            self.pendingIncoming = nil
            if fromQR { self.saveSecret(secret) }
            self.startControl(client,session)
        }
    }
    func open(address: String, inline: Bool = false) throws {
        suspended = false
        paused = false
        stop(resumeSaved: false)
        reconnectListener?.cancel(); reconnectListener = nil
        let secret = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let preferredEndpoint: NWEndpoint = NWEndpoint.Port(rawValue: Self.defaultPort)
            .map { .hostPort(host: .init(address), port: $0) }
            ?? .hostPort(host: .init(address), port: .any)
        let preferred = Self.tcpParameters(localEndpoint: preferredEndpoint)
        let server: NWListener
        if let bound = try? NWListener(using: preferred) {
            server = bound
        } else {
            let fallback = Self.tcpParameters(localEndpoint: .hostPort(host: .init(address), port: .any))
            server = try NWListener(using: fallback)
        }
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
            self.handleIncoming(client, secret: secret, fromQR: true)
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
        let w = NSWindow(contentRect:.init(x:0,y:0,width:320,height:370),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.title = ui("Connect Android"); w.isReleasedWhenClosed=false; w.sharingType = .none
        let title = NSTextField(labelWithString: ui("Connect Android"))
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.alignment = .center
        title.frame = .init(x: 24, y: 326, width: 272, height: 22)
        let label = NSTextField(wrappingLabelWithString:ui("Scan with NearClip on your phone. This code expires in two minutes."))
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.frame = .init(x:24,y:284,width:272,height:38); label.alignment = .center
        let card = NSView(frame: .init(x: 50, y: 48, width: 220, height: 220))
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.white.cgColor
        card.layer?.cornerRadius = 16
        card.layer?.borderColor = NSColor.separatorColor.cgColor
        card.layer?.borderWidth = 1
        card.layer?.masksToBounds = true
        let view = NSImageView(frame: .init(x: 16, y: 16, width: 188, height: 188))
        view.imageScaling = .scaleProportionallyUpOrDown
        let rep = NSCIImageRep(ciImage:image); let icon = NSImage(size:rep.size); icon.addRepresentation(rep)
        view.image = icon
        card.addSubview(view)
        let footer = NSTextField(labelWithString: switchChord.map { String(format: ui("Android · %1$@ to switch"), $0.label) } ?? ui("Android · ⌥Esc to return"))
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .tertiaryLabelColor
        footer.alignment = .center
        footer.frame = .init(x: 24, y: 18, width: 272, height: 16)
        w.contentView?.addSubview(title); w.contentView?.addSubview(label); w.contentView?.addSubview(card); w.contentView?.addSubview(footer)
        invitation = w; w.delegate=self; w.center(); NSApp.activate(ignoringOtherApps:true); w.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { if notification.object as? NSWindow === invitation { stop() } }
    private func resetMoveQueue() {
        moveFlushWork?.cancel()
        moveFlushWork = nil
        moveAccX = 0
        moveAccY = 0
        lastMoveSent = 0
    }
    private func enqueueMove(_ dx: Int, _ dy: Int) {
        moveAccX += dx
        moveAccY += dy
        guard connected, pending < 48 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastMoveSent
        if elapsed >= 0.008 && moveFlushWork == nil {
            flushPendingMove(now: now)
        } else if moveFlushWork == nil {
            let delay = max(0.002, 0.008 - elapsed)
            let work = DispatchWorkItem { [weak self] in
                self?.flushPendingMove()
            }
            moveFlushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
    private func flushPendingMove(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        moveFlushWork?.cancel()
        moveFlushWork = nil
        guard connected, pending < 48, (moveAccX != 0 || moveAccY != 0) else { return }
        let dx = moveAccX, dy = moveAccY
        moveAccX = 0; moveAccY = 0
        lastMoveSent = now
        sendRaw("move \(dx) \(dy)")
    }
    private func startControl(_ client:NWConnection,_ session:PhoneCipher) {
        listener?.cancel(); listener=nil
        invitation?.delegate=nil; invitation?.orderOut(nil); invitation=nil
        inlineCode=nil; inline=false
        if let oldSocket = socket, oldSocket !== client {
            timer?.invalidate(); timer = nil
            pad?.relinquish(); pad?.orderOut(nil); pad = nil
            cipher = nil; pending = 0
            resetMoveQueue()
            socket = nil
            oldSocket.cancel()
        }
        self.socket = client
        cipher = session
        resetMoveQueue()
        let pad = PhonePad(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        pad.switchChord = switchChord
        pad.speed = speed; pad.isReleasedWhenClosed=false; pad.take=take; pad.releaseInput=releaseInput
        pad.send = { [weak self] in self?.send($0) }
        pad.sendMove = { [weak self] dx, dy in self?.enqueueMove(dx, dy) }
        self.pad=pad; pad.arm(); send("ready"); sendShortcutLabel()
        client.receive(minimumIncompleteLength:1,maximumLength:1) { [weak self,weak client] _,_,_,_ in
            if let client, self?.socket === client { self?.stop() }
        }
        let beat = Timer(timeInterval:2,repeats:true) { [weak self] _ in self?.send("ping") }
        timer=beat; RunLoop.main.add(beat,forMode:.common)
        if reconnectListener == nil { listenForSaved() }
        onChange()
    }
    private func send(_ event:String) {
        if event == "ping" && pending > 0 { return }
        if event == "down" || event == "up" || event == "scroll_start" || event == "scroll" || event == "hscroll" || event == "exit" {
            flushPendingMove()
        }
        sendRaw(event)
    }
    private func sendRaw(_ event: String) {
        guard let client=socket, cipher != nil else { return }
        guard pending < 256, let bytes = try? cipher?.seal(event) else { stop(); return }
        pending += 1
        client.send(content:bytes,completion:.contentProcessed { [weak self, weak client] error in
            guard let self, let client, self.socket === client else { return }
            self.pending -= 1
            if error != nil {
                self.stop()
            } else if self.pending < 24 && (self.moveAccX != 0 || self.moveAccY != 0) {
                self.flushPendingMove()
            }
        })
    }
    func disconnectByUser() {
        flushPendingMove()
        resetMoveQueue()
        if let client = socket, cipher != nil, let bytes = try? cipher?.seal("bye") {
            let disconnecting = client
            cipher = nil; pending = 0; timer?.invalidate(); timer = nil
            pad?.relinquish(); pad?.orderOut(nil); pad = nil
            socket = nil
            listener?.cancel(); listener = nil
            invitation?.delegate = nil; invitation?.orderOut(nil); invitation = nil
            disconnecting.send(content: bytes, completion: .contentProcessed { _ in
                disconnecting.cancel()
            })
            onChange()
            listenForSaved()
            return
        }
        stop()
    }
    func pauseForSleep() {
        paused = true
        pendingIncoming?.cancel(); pendingIncoming = nil
        stop(resumeSaved: false)
        reconnectListener?.cancel(); reconnectListener = nil
    }
    func resumeSaved() {
        guard paused else { return }
        paused = false
        listenForSaved()
    }
    func suspend() {
        suspended = true
        pendingIncoming?.cancel(); pendingIncoming = nil
        stop(resumeSaved: false)
        reconnectListener?.cancel(); reconnectListener = nil
    }
    func stop(resumeSaved: Bool = true) {
        inlineCode=nil; inline=false
        resetMoveQueue()
        pendingIncoming?.cancel(); pendingIncoming = nil
        cipher=nil; pending=0; timer?.invalidate(); timer=nil
        pad?.relinquish(); pad?.orderOut(nil); pad=nil
        invitation?.delegate=nil; invitation?.orderOut(nil); invitation=nil
        socket?.cancel(); socket=nil; listener?.cancel(); listener=nil; onChange()
        if resumeSaved && !suspended && !paused { listenForSaved() }
    }
}
