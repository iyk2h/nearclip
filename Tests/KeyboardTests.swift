import AppKit

func keyboardSharingTests() throws {
    try deviceTopologyTests()
    try relayInputTests()
    let a = MouseSharing(local: "A", native: false), b = MouseSharing(local: "B", native: false)
    a.hideSourceCursor = { 1 }
    defer { a.stop(); b.stop(); a.send = nil; b.send = nil; a.sendKeyboard = nil; b.sendKeyboard = nil }
    var queue: [(Bool, FeaturePacket)] = []
    var keys: [KeyboardPacket] = [], released: Set<Int> = [], edgeProgress: [Double] = []
    a.send = { _, packet, reply in queue.append((true, FeaturePacket(mouse: packet))); reply(true) }
    b.send = { _, packet, reply in queue.append((false, FeaturePacket(mouse: packet))); reply(true) }
    a.sendKeyboard = { _, packet, reply in queue.append((true, FeaturePacket(keyboard: packet))); reply(true) }
    b.sendKeyboard = { _, packet, reply in queue.append((false, FeaturePacket(keyboard: packet))); reply(true) }
    a.displays = { [CGRect(x: 0, y: 0, width: 1000, height: 600)] }; b.displays = a.displays
    b.onKeyboardInput = { keys.append($0) }; b.onKeysReleased = { released = $0 }
    a.onEdgeProgress = { point, _, progress in edgeProgress.append(point == nil ? -1 : progress) }
    var now = Date().addingTimeInterval(3)
    func pump() throws {
        var budget = 100
        while !queue.isEmpty && budget > 0 {
            budget -= 1
            let (toB, wire) = queue.removeFirst()
            let packet = try FeaturePacket.decode(wire.encoded())
            let target = toB ? b : a, sender = toB ? "A" : "B"
            if let mouse = packet.mouse { target.receive(mouse, from: sender, now: now) }
            if let keyboard = packet.keyboard { target.receiveKeyboard(keyboard, from: sender, now: now) }
        }
        try Check.that(queue.isEmpty, "input message exchange settles within its bound")
    }
    func enter() throws {
        now = now.addingTimeInterval(3)
        _ = a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: now)
        now = now.addingTimeInterval(0.2)
        _ = a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: now)
        try pump()
        try Check.that(a.mode == .controlling && b.mode == .receiving, "keyboard test has an accepted pointer handoff")
    }
    a.setPeer("B", supportsKeyboard: true); b.setPeer("A", supportsKeyboard: true)
    try pump(); a.setSide(.right); try pump()
    try Check.that(!a.localKey(action: .down, keyCode: 0) && queue.isEmpty, "disabled input sharing does not capture or transmit keys")
    try a.setEnabled(true); try pump()
    try Check.that(!a.keyboardActive, "keyboard requires both peers to opt in")
    try b.setEnabled(true); try pump()
    var phoneMoves = 0
    a.onPhoneEdge = { [unowned a] point,dx,dy,_ in
        guard let screen = a.displays().first,
              PhoneEdge.right.push(at:point,dx:dx,dy:dy,screen:screen,screens:[screen]) != nil else { return false }
        phoneMoves += 1
        return true
    }
    now = now.addingTimeInterval(3)
    for _ in 0..<3 {
        _ = a.localMove(point: CGPoint(x:999,y:300),dx:3,dy:0,now:now)
        now = now.addingTimeInterval(0.15)
    }
    try pump()
    try Check.that(phoneMoves == 3 && a.mode == .local && b.mode == .local,"the phone band wins over a desktop on the same edge")
    _ = a.localMove(point:CGPoint(x:999,y:300),dx:3,dy:0,buttonsDown:true,now:now)
    try Check.that(phoneMoves == 3,"a held mouse button cannot enter the phone")
    a.onPhoneEdge = nil
    try enter()
    try Check.that(edgeProgress.contains(0) && edgeProgress.contains(1), "edge indicator fills during handoff dwell")
    try Check.that(a.keyboardActive && b.keyboardActive, "keyboard consent is negotiated separately from mouse capability")
    try Check.that(a.localKey(action: .down, keyCode: 0), "controlling Mac consumes forwarded key down")
    _ = a.localKey(action: .down, keyCode: 0, isRepeat: true)
    _ = a.localKey(action: .up, keyCode: 0)
    _ = a.localKey(action: .modifiers, keyCode: 55, flags: 0x100000)
    _ = a.localKey(action: .down, keyCode: 8, flags: 0x100000)
    _ = a.localKey(action: .up, keyCode: 8, flags: 0x100000)
    _ = a.localKey(action: .modifiers, keyCode: 55)
    try pump()
    try Check.that(keys.map(\.action) == [.down, .down, .up, .modifiers, .down, .up, .modifiers] && keys[1].isRepeat,
                   "key up/down, autorepeat, and Command shortcuts cross the authenticated feature codec")
    try Check.that(a.mode == .controlling, "typing no longer ends a keyboard-enabled handoff")
    // Control Mac sends physical Ctrl and Shift. Exercise the native event builder without taking a screenshot.
    let windowsMap = ModifierMap.index(nil, windows: true)
    for code in [20, 21, 23] {
        let start = keys.count
        let sequence: [(KeyboardPacket.Action, Int, UInt64)] = [
            (.modifiers, 59, 0x40000), (.modifiers, 56, 0x60000), (.down, code, 0x60000),
            (.up, code, 0x60000), (.modifiers, 56, 0x40000), (.modifiers, 59, 0)
        ]
        for (action, key, flags) in sequence {
            let packet = KeyboardPacket(token: keys[0].token, action: action, keyCode: key, flags: flags)
            let decoded = try FeaturePacket.decode(FeaturePacket(keyboard: packet).encoded())
            if let keyboard = decoded.keyboard {
                b.receiveKeyboard(ModifierMap.apply(keyboard, index: windowsMap), from: "A", now: now)
            }
        }
        try Check.that(keys.count == start + 6 && keys.last?.flags == 0, "Windows capture shortcut releases both modifiers")
        let event = MouseSharing.makeKeyboardEvent(keys[start + 2])
        try Check.that(event?.type == .keyDown && event?.getIntegerValueField(.keyboardEventKeycode) == Int64(code)
                       && event?.flags.rawValue == 0x120000, "Windows Ctrl-Shift reaches Mac as Command-Shift for capture")
        keys.removeSubrange(start...)
    }
    let token = keys[0].token, count = keys.count
    b.receiveKeyboard(KeyboardPacket(token: UUID(), action: .down, keyCode: 1), from: "A", now: now)
    b.receiveKeyboard(KeyboardPacket(token: token, action: .down, keyCode: 1), from: "stranger", now: now)
    b.receiveKeyboard(KeyboardPacket(token: token, action: .down, keyCode: 1, isRepeat: true), from: "A", now: now)
    try Check.that(keys.count == count, "reject stale, unpaired, and orphan autorepeat events")
    _ = a.localKey(action: .modifiers, keyCode: 56, flags: 0x20000)
    _ = a.localKey(action: .down, keyCode: 13, flags: 0x20000); try pump()
    a.endSession(); try pump()
    try Check.that(released == [56, 13] && b.mode == .local, "ending control releases held ordinary and modifier keys")
    try Check.that(edgeProgress.last == -1, "return clears the edge indicator")
    b.receiveKeyboard(KeyboardPacket(token: token, action: .down, keyCode: 0), from: "A", now: now)
    try Check.that(keys.count == count + 2, "keys arriving after control ended are ignored")
    _ = a.localKey(action: .up, keyCode: 13); _ = a.localKey(action: .modifiers, keyCode: 56)
    try enter()
    _ = a.localKey(action: .down, keyCode: 0); try pump()
    now = now.addingTimeInterval(3); b.tick(now: now); try pump()
    try Check.that(released == [0] && a.mode == .local && b.mode == .local, "heartbeat loss releases remote keys on both peers")
    _ = a.localKey(action: .up, keyCode: 0); try enter()
    // Either Option key returns control, including when Caps Lock is on.
    let command = CGEventFlags.maskCommand.rawValue
    let caps = CGEventFlags.maskAlphaShift.rawValue
    let option = CGEventFlags.maskAlternate.rawValue
    for flags in [command, option | command, option | CGEventFlags.maskShift.rawValue] {
        let count = keys.count
        _ = a.localKey(action: .down, keyCode: 53, flags: flags)
        _ = a.localKey(action: .up, keyCode: 53, flags: flags)
        try pump()
        try Check.that(a.mode == .controlling && keys.count == count + 2 &&
                       keys.suffix(2).allSatisfy { $0.keyCode == 53 && $0.flags == flags },
                       "Command-Escape and other unassigned Escape chords reach the peer")
    }
    for optionKey in [58, 61] {
        _ = a.localKey(action: .modifiers, keyCode: optionKey, flags: option | caps)
        try pump()
        let departure = CGPoint(x: 999, y: 300)
        let alreadyHome = optionKey == 58
        var hardware = alreadyHome ? departure : CGPoint(x: 995, y: 305)
        var returnPoints: [CGPoint] = []
        var revealedAt: [CGPoint] = []
        a.cursorLocation = { hardware }
        a.placeCursor = { hardware = $0; returnPoints.append($0) }
        a.showSourceCursor = { _ in revealedAt.append(hardware) }
        let beforeReturn = keys.count
        try Check.that(a.localKey(action: .down, keyCode: 53, flags: option | caps), "Option-Escape is consumed on the controller")
        let endedToken = queue.compactMap { $0.1.mouse }.first { $0.kind == .leave }?.token
        try pump()
        var lateMoves = 0
        b.onInput = { _, _ in lateMoves += 1 }
        if let endedToken {
            b.receive(MousePacket(kind: .input, token: endedToken, action: .move, dx: 3, dy: -2), from: "A", now: now)
        }
        try Check.that(endedToken != nil && lateMoves == 0, "a move from the ended shortcut session cannot nudge the other cursor")
        b.onInput = nil
        try Check.that(a.mode == .local && b.mode == .local && a.enabled && b.enabled && a.sharingRequested && b.sharingRequested,
                       "returning the pointer keeps sharing enabled on both Macs")
        try Check.that(returnPoints == (alreadyHome ? [] : [departure]) && revealedAt == [departure],
                       "Option-Escape corrects only actual drift and reveals the pointer once at its departure point")
        try Check.that(a.lastEndReason == .returnShortcut && b.lastEndReason == .returnShortcut,
                       "both Macs can distinguish a shortcut return from a disconnect")
        try Check.that(keys.count == beforeReturn && released == [optionKey], "the peer releases Option without receiving Escape")
        try Check.that(a.localKey(action: .down, keyCode: 53, isRepeat: true) && a.localKey(action: .up, keyCode: 53),
                       "a held return shortcut cannot repeat into the local app")
        _ = a.localKey(action: .modifiers, keyCode: optionKey)
        try Check.that(!a.localKey(action: .down, keyCode: 53, flags: option) && !a.localKey(action: .up, keyCode: 53),
                       "idle Option-Escape stays available to the local app")
        try enter()
    }
    let sentCount = keys.count
    try Check.that(a.localKey(action: .down, keyCode: 53, flags: 0xC0000), "emergency chord is consumed on the source")
    try pump()
    try Check.that(!a.enabled && b.mode == .local && keys.count == sentCount, "emergency chord is never forwarded and stops keyboard control")
    try a.setEnabled(true); try pump(); try enter()
    try Check.that(!b.localKey(action: .down, keyCode: 0), "receiver physical typing is retained locally")
    try pump()
    try Check.that(a.mode == .local && b.mode == .local, "receiver keyboard input immediately reclaims control")
    _ = b.localKey(action: .up, keyCode: 0)
    try enter()
    _ = a.localKey(action: .down, keyCode: 1); try pump()
    b.secureInputEnabled = { true }; b.tick(now: now); try pump()
    try Check.that(a.mode == .local && b.mode == .local && released == [1] && a.lastEndReason == .secureInput,
                   "secure input stops control and releases held keys without bypassing macOS protection")
    try Check.that(b.secureInputBlocked && a.remoteSecureInputBlocked && a.inputPauseMessage?.contains("other Mac") == true,
                   "secure-input interruption identifies the blocked Mac without clearing consent")
    try Check.that(a.enabled && b.enabled, "secure-input pause keeps both sharing choices enabled")
    now = now.addingTimeInterval(3)
    _ = a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: now)
    _ = a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: now.addingTimeInterval(0.2))
    try Check.that(a.mode == .local, "known secure-input peer does not receive repeated handoff requests")
    b.secureInputEnabled = { false }; b.tick(now: now); try pump()
    try Check.that(!a.remoteSecureInputBlocked && b.inputPauseMessage == nil && a.inputPauseMessage == nil,
                   "idle polling clears both pause messages when secure input ends")
    _ = a.localKey(action: .up, keyCode: 1)
    try enter()
    try Check.that(a.mode == .controlling && b.mode == .receiving, "handoff resumes after secure input without restarting either app")
    a.endSession(); try pump()
    _ = a.localKey(action: .down, keyCode: 12)
    a.secureInputEnabled = { true }; a.tick(now: now); try pump()
    _ = a.localKey(action: .up, keyCode: 12) // suppressed while secure input owns keyboard events
    a.secureInputEnabled = { false }; a.tick(now: now); try pump()
    try enter()
    try Check.that(a.mode == .controlling && b.mode == .receiving, "key-up hidden during secure input cannot leave re-entry permanently blocked")
    a.endSession(); try pump()

    a.setPeer("B", savedLayout: a.layout, supportsKeyboard: false)
    b.setPeer("A", savedLayout: b.layout, supportsKeyboard: false)
    try pump(); try enter()
    try Check.that(!a.localKey(action: .down, keyCode: 0), "legacy mouse-only peer keeps keyboard input local")
    try pump()
    try Check.that(!a.keyboardActive && a.mode == .local, "keyboard packets are not sent without negotiated capability")
}

func keyboardAdapterTests() throws {
    let token = UUID()
    let down = KeyboardPacket(token: token, action: .down, keyCode: 0, flags: 0x20000, isRepeat: true)
    let event = MouseSharing.makeKeyboardEvent(down)
    try Check.that(event?.type == .keyDown && event?.getIntegerValueField(.keyboardEventKeycode) == 0 &&
                   event?.getIntegerValueField(.keyboardEventAutorepeat) == 1 && event?.flags.contains(.maskShift) == true,
                   "native keyboard adapter preserves code, flags, and repeat without posting")
    let up = MouseSharing.makeKeyboardEvent(KeyboardPacket(token: token, action: .up, keyCode: 0))
    let modifier = MouseSharing.makeKeyboardEvent(KeyboardPacket(token: token, action: .modifiers, keyCode: 55, flags: 0x100000))
    try Check.that(up?.type == .keyUp && modifier?.type == .flagsChanged, "native adapter constructs releases and modifier transitions")
    try Check.that(event?.getIntegerValueField(.eventSourceUserData) != 0, "keyboard events carry the echo-suppression marker")
    for packet in [KeyboardPacket(token: token, action: .down, keyCode: 128),
                   KeyboardPacket(token: token, action: .down, keyCode: -1),
                   KeyboardPacket(token: token, action: .modifiers, keyCode: 0),
                   KeyboardPacket(token: token, action: .down, keyCode: 55),
                   KeyboardPacket(token: token, action: .up, keyCode: 0, isRepeat: true),
                   KeyboardPacket(token: token, action: .down, keyCode: 0, flags: UInt64.max)] {
        try Check.rejects("reject malformed keyboard packets") { try packet.validate() }
    }
    try Check.rejects("reject mixed keyboard and mouse feature payloads") {
        _ = try FeaturePacket(mouse: MousePacket(kind: .heartbeat, token: token), keyboard: down).encoded()
    }
}

func numberedMacSwitchTests() throws {
    let suite = "nearclip-shortcuts-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("controlShift", forKey: "macSwitchShortcut")
    try Check.that(InputBindings.load(from: defaults).left?.flags == 0x60000, "build 68 alternate shortcut migrates")
    defaults.set("off", forKey: "macSwitchShortcut")
    var custom = InputBindings.load(from: defaults)
    try Check.that(custom.left == nil && custom.right == nil, "build 68 disabled slots stay disabled")
    try Check.that(custom.replacing(.left, with: custom.stop) == nil && custom.replacing(.bringBack, with: nil) == nil,
                   "recorder rejects duplicate and missing required bindings")
    try Check.that(InputChord.fromEvent(code: 0, flags: 0) == nil && InputChord.fromEvent(code: 53, flags: 0x180000) == nil,
                   "bare text and the system Force Quit chord are never assigned")
    custom = custom.replacing(.right, with: InputChord(code: 40, flags: 0x140000))!
    custom = custom.replacing(.bringBack, with: InputChord(code: 15, flags: 0x80000))!
    custom = custom.replacing(.stop, with: InputChord(code: 1, flags: 0xC0000))!
    defaults.set(try JSONEncoder().encode(custom), forKey: InputBindings.preferenceKey)
    try Check.that(InputBindings.load(from: defaults) == custom, "custom combinations and disabled slots survive relaunch")
    let a = MouseSharing(local: "A", native: false), b = MouseSharing(local: "B", native: false)
    var packets: [(MouseSharing, String, MousePacket)] = []
    a.send = { _, packet, reply in packets.append((b, "A", packet)); reply(true) }
    b.send = { _, packet, reply in packets.append((a, "B", packet)); reply(true) }
    defer { a.send = nil; b.send = nil; a.stop(); b.stop() }
    func pump() throws {
        while !packets.isEmpty {
            let (target, sender, packet) = packets.removeFirst()
            let decoded = try FeaturePacket.decode(FeaturePacket(mouse: packet).encoded())
            target.receive(decoded.mouse!, from: sender)
        }
    }
    let startA = CGPoint(x: 7, y: 15), startB = CGPoint(x: -350, y: 198)
    a.displays = { [CGRect(x: 0, y: 0, width: 900, height: 700)] }
    b.displays = { [CGRect(x: -800, y: 0, width: 800, height: 600), CGRect(x: 0, y: 0, width: 850, height: 650)] }
    a.cursorLocation = { startA }; b.cursorLocation = { startB }
    var pinsA: [CGPoint] = [], pinsB: [CGPoint] = []
    a.pinSourceCursor = { pinsA.append($0); return true }
    b.pinSourceCursor = { pinsB.append($0); return true }
    var warpsA: [CGPoint] = [], warpsB: [CGPoint] = []
    a.placeCursor = { warpsA.append($0) }; b.placeCursor = { warpsB.append($0) }
    var keys: [KeyboardPacket] = []
    a.sendKeyboard = { _, packet, reply in keys.append(packet); reply(true) }
    let chord = UInt64(0xC0000)
    let alternate = UInt64(0x60000)
    func press(_ mac: MouseSharing, _ code: Int, _ flags: UInt64 = 0) -> Bool {
        let consumed = mac.localKey(action: .down, keyCode: code, flags: flags)
        _ = mac.localKey(action: .up, keyCode: code, flags: flags)
        return consumed
    }
    a.setPeer("B", supportsKeyboard: true); b.setPeer("A", supportsKeyboard: true)
    try pump(); a.setSide(.right); try pump()
    try a.setEnabled(true); try pump()
    try Check.that(!press(a, 19, chord) && packets.isEmpty, "numbered switching needs input sharing enabled on both Macs")
    try b.setEnabled(true); try pump()
    try Check.that(press(a, 18, chord) && packets.isEmpty, "choosing the local slot twice stays local")
    _ = a.localKey(action: .modifiers, keyCode: 59, flags: 0x40000)
    _ = a.localKey(action: .modifiers, keyCode: 58, flags: chord)
    try Check.that(a.localKey(action: .down, keyCode: 19, flags: chord) && a.mode == .requesting, "slot 2 starts the existing authenticated handoff")
    try Check.that(a.localKey(action: .down, keyCode: 19, flags: chord, isRepeat: true), "autorepeat is consumed during negotiation")
    _ = a.localMove(point: startA, dx: 2, dy: 0)
    try Check.that(a.localKey(action: .up, keyCode: 19, flags: chord), "shortcut key up stays on the source")
    try Check.that(!a.localKey(action: .modifiers, keyCode: 59, flags: 0x80000) && a.mode == .requesting, "releasing modifiers before acknowledgment does not cancel the request")
    try pump()
    try Check.that(a.mode == .controlling && b.mode == .receiving && b.indicatorPoint == startB && warpsB.isEmpty,
                   "the receiver starts at its current pointer on its external display without a warp")
    _ = press(a, 0, 0x80000)
    try Check.that(keys.count == 2 && keys.allSatisfy { $0.keyCode == 0 && $0.flags == 0 }, "digits and held switching modifiers never reach the remote app")
    _ = a.localKey(action: .modifiers, keyCode: 58)
    _ = a.localMove(point: startA, dx: 5, dy: 3); try pump()
    try Check.that(b.indicatorPoint == CGPoint(x: startB.x + 5, y: startB.y + 3), "the first motion continues from the receiver's native coordinates")
    try Check.that(press(a, 18, chord), "selecting slot 1 returns the controller")
    try pump()
    try Check.that(a.mode == .local && b.mode == .local && warpsA.isEmpty && pinsA == [startA] && a.enabled && b.enabled,
                   "numbered switching holds the departure point and needs no return warp")
    a.bindings = custom
    try Check.that(press(a, 40, 0x140000), "a recorded non-digit switches Macs")
    try pump()
    try Check.that(a.mode == .controlling && press(a, 15, 0x80000), "the recorded return chord yields control")
    try pump()
    try Check.that(!a.active && !b.active && a.enabled && press(a, 1, 0xC0000) && !a.enabled, "recorded stop revokes input sharing")
    a.bindings = InputBindings(); try a.setEnabled(true); try pump()
    _ = press(a, 19, chord); _ = press(a, 18, chord); try pump()
    try Check.that(!a.active && !b.active, "reversing a selection before the reply cancels cleanly")
    _ = press(a, 19, chord); try pump()
    try Check.that(a.mode == .controlling, "an explicit second switch does not wait for the edge cooldown")
    _ = press(a, 18, chord); try pump()
    a.setSide(.left); try pump()
    try Check.that(press(a, 19, chord) && packets.isEmpty && b.side == .right, "swapping the shared layout changes slot 2 to the local Mac")
    try Check.that(press(b, 84, chord), "the right-hand slot also works from the other keyboard and number pad")
    try pump()
    try Check.that(b.mode == .controlling && a.indicatorPoint == startA, "both keyboards agree on slot order after a layout edit")
    _ = press(b, 83, chord); try pump()
    try Check.that(pinsB == [startB] && warpsB.isEmpty,
                   "the controller stays at its negative-coordinate departure point on an external display")
    a.bindings.left = InputChord(code: 18, flags: alternate)
    a.bindings.right = InputChord(code: 19, flags: alternate)
    try Check.that(!press(a, 18, chord) && !press(a, 20, alternate) && !press(a, 18, alternate | 0x100000) && packets.isEmpty,
                   "alternate mapping leaves the old binding, slot 3, and extra modifiers available")
    try Check.that(press(a, 18, alternate), "alternate modifier choice selects the left Mac")
    try pump(); _ = press(a, 19, alternate); try pump()
    a.bindings.left = nil; a.bindings.right = nil
    try Check.that(!press(a, 18, chord) && packets.isEmpty, "turning off numbered shortcuts leaves the keys alone")
    a.bindings = InputBindings()
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 18, keyDown: true)!
    event.flags = [.maskControl, .maskAlternate]
    try Check.that(a.handle(.keyDown, event: event) == nil && a.mode == .requesting, "native key events reach the slot selector")
    event.type = .keyUp
    try Check.that(a.handle(.keyUp, event: event) == nil, "native digit release is consumed before the peer responds")
    try pump()
    let staleLayout = MousePacket(kind: .enter, token: UUID(), side: .left, switchAtPointer: true)
    a.endSession(); try pump()
    b.receive(staleLayout, from: "A")
    try Check.that(!b.active && packets.last?.2.kind == .deny, "a peer with a conflicting layout cannot redirect a shortcut")
    try pump()
    b.secureInputEnabled = { true }
    _ = press(a, 18, chord); try pump()
    try Check.that(!a.active && !b.active, "a protected receiver rejects numbered entry")
    b.secureInputEnabled = { false }; b.tick(); try pump()
    a.receive(MousePacket(kind: .availability, enabled: true, keyboardEnabled: true), from: "B")
    try Check.that(!press(a, 18, chord) && packets.isEmpty, "a previous build keeps its edge-only protocol")
    a.windowsPeer = true
    a.receive(MousePacket(kind: .availability, enabled: true, keyboardEnabled: true), from: "B")
    try Check.that(press(a, 18, chord) && packets.last?.2.kind == .enter &&
                   packets.last?.2.switchAtPointer == nil && packets.last?.2.fraction != nil,
                   "Windows slot shortcut uses the negotiated edge protocol")
    a.endSession()
    let token = UUID()
    try Check.rejects("numbered entry cannot carry file data") {
        try MousePacket(kind: .enter, token: token, side: .right, draggedFileName: "a.png", switchAtPointer: true).validate()
    }
    try Check.rejects("an entry must select exactly one positioning mode") {
        try MousePacket(kind: .enter, token: token, side: .right, fraction: 0, switchAtPointer: true).validate()
    }
    try Check.that(InputBindings().bringBack.spokenLabel == "Option Escape" &&
                   InputBindings().left?.spokenLabel == "Control Option 1",
                   "spoken shortcut labels expand modifier symbols for VoiceOver")
}

private func relayInputTests() throws {
    let hub = MouseSharing(local: "B", native: false)
    defer { hub.stop() }
    hub.displays = { [CGRect(x: 0, y: 0, width: 800, height: 600)] }
    hub.send = { _, _, reply in reply(true) }
    hub.setPeer("A", supportsKeyboard: true)
    hub.setSide(.left)
    try hub.setEnabled(true)
    hub.receive(MousePacket(kind: .availability, enabled: true, keyboardEnabled: true), from: "A")
    var now = Date().addingTimeInterval(3)
    let source = UUID()
    hub.receive(MousePacket(kind: .enter, token: source, side: .left, fraction: 0.5), from: "A", now: now)
    var wire: [FeaturePacket] = []
    var local = 0
    hub.onKeyboardInput = { _ in local += 1 }
    func push() {
        for _ in 0..<4 {
            now = now.addingTimeInterval(0.04)
            hub.receive(MousePacket(kind: .input, token: source, action: .move, dx: 301), from: "A", now: now)
        }
    }
    push()
    try Check.that(hub.mode == .receiving && !hub.relaying, "no implicit relay for paired devices")
    hub.relayDestination = { side in
        guard side == .right else { return nil }
        return { packet, done in wire.append(packet); done(true) }
    }
    push()
    try Check.that(hub.relaying && wire.first?.mouse?.kind == .enter && wire.first?.mouse?.side == .left,
                   "opposite edge requests PC handoff")
    guard let id = wire.first?.mouse?.token else { return }
    let key = KeyboardPacket(token: source, action: .modifiers, keyCode: 55, flags: 0x100000)
    hub.relayReply(MousePacket(kind: .accepted, token: source), now: now)
    hub.receiveKeyboard(key, from: "A", now: now)
    try Check.that(id != source && wire.count == 1 && local == 0, "wrong token cannot unlock relayed input")
    hub.relayReply(MousePacket(kind: .accepted, token: id), now: now)
    hub.receiveKeyboard(key, from: "A", now: now)
    hub.receive(MousePacket(kind: .input, token: source, action: .move, dx: 4), from: "A", now: now)
    try Check.that(local == 0 && wire.count == 3 && wire[1].keyboard?.flags == 0x100000 &&
                   wire[1].keyboard?.token == id && wire[2].mouse?.dx == 4, "only PC receives original modifier and motion")
    for packet in wire { _ = try FeaturePacket.decode(packet.encoded()) }
    hub.relayReply(MousePacket(kind: .leave, token: id), now: now)
    try Check.that(!hub.relaying && hub.mode == .receiving, "PC return keeps source session")
    wire.removeAll()
    push()
    hub.tick(now: now.addingTimeInterval(1.1))
    try Check.that(!hub.active && !hub.relaying && wire.last?.mouse?.kind == .leave, "unanswered relay closes both sessions")
}

private func deviceTopologyTests() throws {
    let frame = CGRect(x:-900,y:200,width:900,height:600)
    for (side,p,x,y) in [(PhoneEdge.left,CGPoint(x:-900,y:500),-2.0,0.0),(.right,CGPoint(x:-1,y:500),2,0),(.top,CGPoint(x:-450,y:200),0,-2),(.bottom,CGPoint(x:-450,y:799),0,2)] {
        try Check.that(side.push(at:p,dx:x,dy:y,screen:frame,screens:[frame]) == 2, "phone activates at the chosen edge")
        try Check.that(side.push(at:p,dx:-x,dy:-y,screen:frame,screens:[frame]) == nil, "motion away stays local")
    }
    try Check.that(PhoneEdge.right.push(at:CGPoint(x:-1,y:500),dx:2,dy:0,screen:frame,screens:[frame,frame.offsetBy(dx:900,dy:0)]) == nil, "physical monitor seam stays local")
    try Check.that(PhoneEdge.left.push(at:CGPoint(x:-900,y:210),dx:-2,dy:0,screen:frame,screens:[frame]) == nil, "computer retains the rest of the edge")
    func pc(_ id:String, _ side:DeviceTopology.Edge, _ up:Bool=true, _ allowed:Bool=true)->DeviceTopology.Node {
        .init(id:id,name:"Desk",platform:.windows,edge:side,displays:[],connected:up,allowsInput:allowed)
    }
    let network = DeviceTopology(neighbors:[pc("a",.left),pc("b",.right),pc("c",.right),pc("d",.left,false),pc("e",.left,true,false)])
    try Check.that(network.destination(on:.left)?.id=="a","offline and disabled neighbors cannot receive input")
    try Check.that(network.destination(on:.right)==nil && network.destination(on:.right,preferred:"c")?.id=="c","ambiguous edges need explicit selection")
    try Check.that(network.replacement(for:"a", recent:["a","d","e","c","b"])?.id == "c", "failover skips offline and unapproved computers")
    try Check.that(network.replacement(for:"a", recent:[]) == nil, "ambiguous fallback never guesses from duplicate names")
    try Check.that(DeviceTopology(neighbors:[pc("a",.left,false),pc("b",.right)]).replacement(for:"a",recent:[])?.id == "b", "one ready direct neighbor survives a shutdown")
    try Check.that(network.ordered(.right).map(\.id)==["b","c"],"same-name devices retain stable order")
}
