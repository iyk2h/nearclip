import AppKit
import CryptoKit

// Isolated two-peer state machine; no event tap, system input, or clipboard.
final class InputFixture {
    let a = MouseSharing(local: "A", native: false)
    let b = MouseSharing(local: "B", native: false)
    var queue: [(Bool, FeaturePacket)] = []
    var inputs: [MousePacket] = []
    var gestures: [DockSwipePacket] = []
    var keys: [KeyboardPacket] = []
    var now = Date().addingTimeInterval(3)
    init(keyboardResume: Bool = false, securePointerEntry: Bool = false, secureDockSwipe: Bool = false, browserKeyboard: Bool = false, remoteSecureKeyboard: Bool = false, desktopShortcuts: [ScreenSide] = []) throws {
        b.desktopShortcuts = { desktopShortcuts }
        a.displays = { [CGRect(x: 0, y: 0, width: 1000, height: 600)] }; b.displays = a.displays
        a.send = { [weak self] _, p, reply in self?.queue.append((true, FeaturePacket(mouse: p))); reply(true) }
        b.send = { [weak self] _, p, reply in self?.queue.append((false, FeaturePacket(mouse: p))); reply(true) }
        a.sendGesture = { [weak self] _, p, reply in self?.queue.append((true, FeaturePacket(gesture: p))); reply(true) }
        a.sendKeyboard = { [weak self] _, p, reply in self?.queue.append((true, FeaturePacket(keyboard: p))); reply(true) }
        b.onInput = { [weak self] p, _ in self?.inputs.append(p) }
        b.onGesture = { [weak self] p in self?.gestures.append(p) }
        b.onKeyboardInput = { [weak self] p in self?.keys.append(p) }
        a.setPeer("B", supportsKeyboard: true, supportsGestures: true, supportsKeyboardResume: keyboardResume, supportsSecurePointerEntry: securePointerEntry, supportsSecureDockSwipe: secureDockSwipe, supportsBrowserKeyboard: browserKeyboard, supportsRemoteSecureKeyboard: remoteSecureKeyboard)
        b.setPeer("A", supportsKeyboard: true, supportsGestures: true, supportsKeyboardResume: keyboardResume, supportsSecurePointerEntry: securePointerEntry, supportsSecureDockSwipe: secureDockSwipe, supportsBrowserKeyboard: browserKeyboard, supportsRemoteSecureKeyboard: remoteSecureKeyboard)
        try pump(); a.setSide(.right); try pump()
        try a.setEnabled(true); try b.setEnabled(true); try pump()
    }
    deinit { a.stop(); b.stop() }
    func pump() throws {
        var budget = 100
        while !queue.isEmpty, budget > 0 {
            budget -= 1
            let (toB, wire) = queue.removeFirst()
            let packet = try FeaturePacket.decode(wire.encoded()), target = toB ? b : a, sender = toB ? "A" : "B"
            if let mouse = packet.mouse { target.receive(mouse, from: sender, now: now) }
            if let keyboard = packet.keyboard { target.receiveKeyboard(keyboard, from: sender, now: now) }
            if let gesture = packet.gesture { target.receiveGesture(gesture, from: sender, now: now) }
        }
        guard queue.isEmpty else { throw ClipError.invalid("Fixture failed to settle") }
    }
    func enter() throws {
        now = now.addingTimeInterval(3)
        _ = a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: now)
        now = now.addingTimeInterval(0.2)
        _ = a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: now)
        try pump()
        try Check.that(a.mode == .controlling && b.mode == .receiving, "fixture has authenticated opt-in and accepted control")
    }
    func token() throws -> UUID {
        _ = a.localButton(action: .down, button: 0); _ = a.localButton(action: .up, button: 0)
        try pump()
        guard let token = inputs.last?.token else { throw ClipError.invalid("Missing fixture token") }
        return token
    }
}

func keyboardResumeTests() throws {
    for (sourceBlocked, destinationBlocked) in [(true, false), (false, true), (true, true)] {
        let f = try InputFixture(keyboardResume: true)
        try f.enter()
        let pointer = try f.token()
        _ = f.a.localKey(action: .down, keyCode: 12)
        try f.pump()
        var released: Set<Int> = []
        f.b.onKeysReleased = { released = $0 }
        f.a.secureInputEnabled = { sourceBlocked }
        f.b.secureInputEnabled = { destinationBlocked }
        f.a.tick(now: f.now); f.b.tick(now: f.now); try f.pump()
        try Check.that(f.a.keyboardPausedForSecureInput && f.b.keyboardPausedForSecureInput && released == [12], "protection releases the shared key and keeps the pointer")
        f.b.receive(MousePacket(kind: .input, token: pointer, action: .move, dx: 5, flags: 0x20000), from: "A", now: f.now)
        try Check.that(f.inputs.last?.dx == 5 && f.inputs.last?.flags == 0, "pointer moves during protection without keyboard flags")
        let held = f.a.localKey(action: .down, keyCode: 19)
        try Check.that(held == (!sourceBlocked && destinationBlocked),
                       "a remote password cannot spill into a local app; a local secure field keeps its own input")
        try f.pump()
        try Check.that(f.keys.count == 1, "no password key is transmitted while the peer is protected")
        if sourceBlocked && destinationBlocked {
            f.b.secureInputEnabled = { false }; f.b.tick(now: f.now); try f.pump()
            try Check.that(f.a.keyboardPausedForSecureInput && f.b.keyboardPausedForSecureInput, "one protected Mac keeps both keyboards paused")
        }
        f.a.secureInputEnabled = { false }; f.b.secureInputEnabled = { false }
        f.a.tick(now: f.now); f.b.tick(now: f.now); try f.pump()
        try Check.that(f.a.keyboardActive && f.b.keyboardActive && f.a.mode == .controlling && f.b.mode == .receiving,
                       "keyboard resumes without a pointer handoff")
        f.b.receiveKeyboard(KeyboardPacket(token: pointer, action: .down, keyCode: 17), from: "A", now: f.now)
        try Check.that(f.a.localKey(action: .down, keyCode: 19, isRepeat: true),
                       "a held key cannot start typing into the local app when keyboard sharing resumes")
        _ = f.a.localKey(action: .up, keyCode: 19)
        _ = f.b.localKey(action: .up, keyCode: 36)
        try f.pump()
        try Check.that(f.keys.count == 1 && f.b.mode == .receiving, "stale packets and keys held through unlock stay local")
        _ = f.a.localKey(action: .down, keyCode: 20)
        _ = f.a.localKey(action: .up, keyCode: 20)
        try f.pump()
        try Check.that(f.keys.suffix(2).map(\.keyCode) == [20, 20] && f.keys.last?.token != pointer, "fresh typing uses the new keyboard token")
        guard let firstEpoch = f.keys.last?.token else { throw ClipError.invalid("Missing keyboard token") }
        f.b.secureInputEnabled = { true }; f.b.tick(now: f.now); try f.pump()
        f.b.secureInputEnabled = { false }; f.b.tick(now: f.now)
        let earlierOffer = f.queue.compactMap { $0.1.mouse }.first { $0.kind == .keyboardReady }
        f.b.secureInputEnabled = { true }; f.b.tick(now: f.now); try f.pump()
        if let earlierOffer {
            f.b.receive(MousePacket(kind: .keyboardReady, token: pointer, keyboardOffer: UUID(), keyboardEcho: earlierOffer.keyboardOffer), from: "A")
        }
        try Check.that(earlierOffer != nil && f.b.keyboardPausedForSecureInput, "a new protected interval invalidates pending offers")
        f.b.secureInputEnabled = { false }; f.b.tick(now: f.now); try f.pump()
        f.b.receiveKeyboard(KeyboardPacket(token: firstEpoch, action: .down, keyCode: 17), from: "A")
        try Check.that(f.keys.count == 3 && f.a.keyboardActive && f.b.keyboardActive, "previous keyboard token stays invalid across repeated pauses")
    }
}

func remoteSecureKeyboardTests() throws {
    // 1. Active session: non-browser Secure Input on the receiving Mac keeps keyboard sharing active.
    let f = try InputFixture(keyboardResume: true, securePointerEntry: true, browserKeyboard: true, remoteSecureKeyboard: true)
    try f.enter()
    f.b.browserPasswordFocused = { false }
    f.b.secureInputEnabled = { true }
    _ = f.a.localKey(action: .down, keyCode: 18)
    _ = f.a.localKey(action: .up, keyCode: 18)
    try f.pump()
    try Check.that(f.a.browserKeyboardActive && f.b.browserKeyboardActive && !f.a.keyboardPausedForSecureInput && !f.b.keyboardPausedForSecureInput && f.keys.map(\.keyCode) == [18, 18],
                   "non-browser Secure Input on receiver keeps keyboard active before tick")
    f.b.tick(now: f.now); try f.pump()
    _ = f.a.localKey(action: .down, keyCode: 19)
    _ = f.a.localKey(action: .up, keyCode: 19)
    try f.pump()
    try Check.that(f.keys.map(\.keyCode) == [18, 18, 19, 19] && !f.a.keyboardPausedForSecureInput,
                   "non-browser Secure Input on receiver keeps keyboard active after tick")

    // 2. When Secure Input ends on receiver, an in-flight password key is dropped and typing resumes with a fresh token.
    guard let protectedToken = f.keys.last?.token else { throw ClipError.invalid("Missing protected token") }
    _ = f.a.localKey(action: .down, keyCode: 20)
    f.b.secureInputEnabled = { false }
    try f.pump()
    try Check.that(f.keys.count == 4 && f.a.keyboardActive && f.b.keyboardActive,
                   "ending receiver Secure Input drops the in-flight key and rotates the keyboard token")
    _ = f.a.localKey(action: .up, keyCode: 20)
    _ = f.a.localKey(action: .down, keyCode: 21)
    _ = f.a.localKey(action: .up, keyCode: 21)
    try f.pump()
    try Check.that(f.keys.suffix(2).map(\.keyCode) == [21, 21] && f.keys.last?.token != protectedToken,
                   "ordinary typing resumes with a rotated token")

    // 3. Local Secure Input on the sending Mac still pauses forwarding and resumes when cleared.
    f.b.secureInputEnabled = { true }; f.b.tick(now: f.now); try f.pump()
    f.a.secureInputEnabled = { true }
    try Check.that(!f.a.localKey(action: .down, keyCode: 22), "sending Mac keeps locally protected typing local")
    try f.pump()
    try Check.that(f.a.keyboardPausedForSecureInput && f.b.keyboardPausedForSecureInput && f.keys.count == 6,
                   "sending Mac protection pauses remote keyboard even when receiver allows remote Secure Input")
    f.a.secureInputEnabled = { false }; f.a.tick(now: f.now); try f.pump()
    try Check.that(f.a.browserKeyboardActive && f.b.browserKeyboardActive && !f.a.keyboardPausedForSecureInput,
                   "clearing local Secure Input resumes typing into protected receiver")
    f.a.endSession(); try f.pump()

    // 4. Crossing the edge when receiver already has non-browser Secure Input active keeps keyboard active immediately.
    f.now = f.now.addingTimeInterval(3)
    _ = f.a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: f.now)
    _ = f.a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: f.now.addingTimeInterval(0.2))
    try f.pump()
    try Check.that(f.a.mode == .controlling && f.b.mode == .receiving && !f.a.keyboardPausedForSecureInput && !f.b.keyboardPausedForSecureInput && f.b.browserKeyboardActive,
                   "edge crossing into protected receiver enters with keyboard active")
    _ = f.a.localKey(action: .down, keyCode: 23)
    _ = f.a.localKey(action: .up, keyCode: 23)
    try f.pump()
    try Check.that(f.keys.suffix(2).map(\.keyCode) == [23, 23] && f.a.browserKeyboardActive,
                   "keys work immediately after crossing into protected receiver before tick")

    // 5. Race condition: receiver activates Secure Input while sender is in .requesting.
    f.a.endSession(); try f.pump()
    f.b.secureInputEnabled = { false }; f.b.tick(now: f.now); try f.pump()
    f.now = f.now.addingTimeInterval(3)
    _ = f.a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: f.now)
    _ = f.a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: f.now.addingTimeInterval(0.2))
    f.b.secureInputEnabled = { true }; f.b.tick(now: f.now)
    try f.pump()
    try Check.that(f.a.mode == .controlling && f.b.mode == .receiving && f.a.keyboardActive && f.b.keyboardActive && !f.a.keyboardPausedForSecureInput && !f.b.keyboardPausedForSecureInput,
                   "handoff race when receiver enters Secure Input during .requesting keeps keyboard active")

    // 6. Numbered Mac switching into protected receiver succeeds, while local protection stays blocked.
    f.a.endSession(); try f.pump()
    f.a.cursorLocation = { CGPoint(x: 100, y: 100) }
    f.b.cursorLocation = { CGPoint(x: 200, y: 200) }
    let switchChord = UInt64(0xC0000)
    try Check.that(f.a.localKey(action: .down, keyCode: 19, flags: switchChord),
                   "numbered switch starts handoff into protected receiver")
    _ = f.a.localKey(action: .up, keyCode: 19, flags: switchChord)
    try f.pump()
    try Check.that(f.a.mode == .controlling && f.b.mode == .receiving && f.a.keyboardActive && f.b.keyboardActive,
                   "numbered switch into protected receiver keeps keyboard active")
    f.a.endSession(); try f.pump()
    f.a.secureInputEnabled = { true }
    try Check.that(!f.a.localKey(action: .down, keyCode: 19, flags: switchChord) && f.a.mode == .local,
                   "numbered switch stays blocked when sending Mac has Secure Input active")
    f.a.secureInputEnabled = { false }; f.a.tick(now: f.now); try f.pump()

    // 7. File drags remain blocked during Secure Input on receiver.
    let df = try InputFixture(keyboardResume: true, securePointerEntry: true, browserKeyboard: true, remoteSecureKeyboard: true)
    df.a.setPeer("B", supportsKeyboard: true, supportsGestures: true, supportsFileDrag: true, supportsKeyboardResume: true, supportsSecurePointerEntry: true, supportsBrowserKeyboard: true, supportsRemoteSecureKeyboard: true)
    df.b.setPeer("A", supportsKeyboard: true, supportsGestures: true, supportsFileDrag: true, supportsKeyboardResume: true, supportsSecurePointerEntry: true, supportsBrowserKeyboard: true, supportsRemoteSecureKeyboard: true)
    try df.pump(); df.a.setSide(.right); try df.pump()
    try df.a.setEnabled(true); try df.b.setEnabled(true); try df.pump()
    df.b.secureInputEnabled = { true }; df.b.tick(now: df.now); try df.pump()
    df.now = df.now.addingTimeInterval(3)
    try Check.that(!df.a.startFileDrag(named: "secret.txt", at: CGPoint(x: 999, y: 300), now: df.now),
                   "file drag cannot start while receiver has Secure Input active")
    df.b.secureInputEnabled = { false }; df.b.tick(now: df.now); try df.pump()
    df.now = df.now.addingTimeInterval(3)
    try Check.that(df.a.startFileDrag(named: "note.txt", at: CGPoint(x: 999, y: 300), now: df.now),
                   "file drag starts normally when Secure Input is off")
    try df.pump()
    df.b.secureInputEnabled = { true }; df.b.tick(now: df.now); try df.pump()
    try Check.that(df.a.mode == .local && df.b.mode == .local && df.a.lastEndReason == .secureInput,
                   "active file drag ends with .secureInput when receiver enables Secure Input")
}

func browserKeyboardTests() throws {
    let f = try InputFixture(keyboardResume: true, securePointerEntry: true, browserKeyboard: true)
    try f.enter()
    var webField = true
    f.b.browserPasswordFocused = { webField }
    f.b.secureInputEnabled = { true }
    // Start typing immediately after focus changes, before the next maintenance tick.
    for key in [18, 19, 20, 21] {
        _ = f.a.localKey(action: .down, keyCode: key)
        _ = f.a.localKey(action: .up, keyCode: key)
        try f.pump()
    }
    try Check.that(f.a.browserKeyboardActive && f.b.browserKeyboardActive, "paired keyboard stays usable in the receiver's web password field")
    try Check.that(f.keys.map(\.keyCode) == [18,18,19,19,20,20,21,21], "only the ordinary keyboard channel carries dummy 1234")
    _ = f.a.localKey(action: .down, keyCode: 22)
    webField = false
    try f.pump()
    try Check.that(f.keys.count == 8 && f.a.keyboardPausedForSecureInput, "changing focus to a protected system dialog drops the in-flight key")
    webField = true
    f.b.tick(now: f.now); try f.pump()
    f.a.secureInputEnabled = { true }
    _ = f.a.localKey(action: .down, keyCode: 21); try f.pump()
    try Check.that(f.keys.count == 8 && !f.b.keyboardActive, "the sending Mac never captures locally protected typing")
    f.a.secureInputEnabled = { false }
    f.a.tick(now: f.now); try f.pump()
    try Check.that(f.a.browserKeyboardActive, "ordinary input resumes without crossing the edge again")
    _ = f.a.localKey(action: .down, keyCode: 23)
    f.b.secureInputEnabled = { false }
    try f.pump()
    try Check.that(f.keys.count == 8 && f.a.keyboardActive, "a delayed password key cannot land in the next unprotected app")
    try Check.rejects("browser availability is limited to a protected receiving context") {
        try MousePacket(kind: .availability, enabled: true, secureInputActive: false, acceptsBrowserKeyboard: true).validate()
    }
}

func securePointerEntryTests() throws {
    for reverse in [false, true] {
        for (sourceSecure, targetSecure) in [(true, false), (false, true), (true, true)] {
            let f = try InputFixture(keyboardResume: true, securePointerEntry: true)
            let source = reverse ? f.b : f.a, target = reverse ? f.a : f.b
            let sourceID = reverse ? "B" : "A"
            var input: [MousePacket] = [], keys: [KeyboardPacket] = []
            target.onInput = { packet, _ in input.append(packet) }
            target.onKeyboardInput = { keys.append($0) }
            source.sendKeyboard = { _, packet, reply in f.queue.append((!reverse, FeaturePacket(keyboard: packet))); reply(true) }
            defer { source.sendKeyboard = nil }
            source.secureInputEnabled = { sourceSecure }; target.secureInputEnabled = { targetSecure }
            source.tick(now: f.now); target.tick(now: f.now); try f.pump()
            let edge = CGPoint(x: reverse ? 0 : 999, y: 300), dx = reverse ? -2.0 : 2.0
            _ = source.localMove(point: edge, dx: dx, dy: 0, now: f.now)
            _ = source.localMove(point: edge, dx: dx, dy: 0, now: f.now.addingTimeInterval(0.2))
            try f.pump()
            try Check.that(source.mode == .controlling && target.mode == .receiving && source.keyboardPausedForSecureInput && target.keyboardPausedForSecureInput,
                           "cross into an already protected session in either direction")
            _ = source.localMove(point: edge, dx: dx * 3, dy: 5, flags: 0x20000, now: f.now.addingTimeInterval(0.3))
            _ = source.localButton(action: .down, button: 0); _ = source.localButton(action: .up, button: 0)
            try f.pump()
            try Check.that(input.map(\.action) == [.move, .down, .up] && input.first?.dy == 5 && input.first?.flags == 0,
                           "movement and primary clicks reach the protected peer")
            guard let token = input.first?.token else { throw ClipError.invalid("Missing pointer token") }
            _ = source.localKey(action: .down, keyCode: 12)
            target.receiveKeyboard(KeyboardPacket(token: token, action: .down, keyCode: 0), from: sourceID)
            try f.pump()
            try Check.that(keys.isEmpty, "protected pointer handoff rejects keyboard input")
            source.secureInputEnabled = { false }; target.secureInputEnabled = { false }
            source.tick(now: f.now); target.tick(now: f.now); try f.pump()
            _ = source.localKey(action: .down, keyCode: 19); _ = source.localKey(action: .up, keyCode: 19)
            try f.pump()
            try Check.that(keys.map(\.keyCode) == [19, 19] && keys.first?.token != token, "typing resumes in place with a fresh token")
        }
    }
    let f = try InputFixture(keyboardResume: true, securePointerEntry: true)
    for t in [0.0, 0.2] { _ = f.a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: f.now.addingTimeInterval(t)) }
    f.a.secureInputEnabled = { true }; f.a.tick(now: f.now)
    try f.pump()
    try Check.that(f.a.keyboardPausedForSecureInput && f.b.keyboardPausedForSecureInput && f.a.mode == .controlling, "protection starting during handoff still allows acceptance")
    let old = try InputFixture(keyboardResume: true)
    old.b.secureInputEnabled = { true }; old.b.tick(now: old.now); try old.pump()
    for t in [0.0, 0.2] { _ = old.a.localMove(point: CGPoint(x: 999, y: 300), dx: 2, dy: 0, now: old.now.addingTimeInterval(t)) }
    try old.pump()
    try Check.that(old.a.mode == .local && old.b.mode == .local, "build 55 peers keep their existing protected-entry policy")
    try Check.rejects("protected handoffs exclude a file payload") {
        try MousePacket(kind: .enter, token: UUID(), side: .left, fraction: 0.5, pointerOnlyEntry: true, draggedFileName: "test.png").validate()
    }
}

func secureDockSwipeTests() throws {
    guard DockSwipeAdapter.available else { return }
    for axis in 1...2 {
        for beginsBeforeProtection in [false, true] {
            for controllerProtected in [false, true] {
                let f = try InputFixture(keyboardResume: true, securePointerEntry: true, secureDockSwipe: true)
                try f.enter()
                let token = try f.token()
                let protectedMac = controllerProtected ? f.a : f.b
                func swipe(_ phase: Int) throws {
                    let packet = DockSwipePacket(token: token, axis: axis, phase: phase, progress: 0.5)
                    try Check.that(f.a.localGesture(packet), "remote Mac owns the recognized swipe")
                    try f.pump()
                }
                if beginsBeforeProtection { try swipe(1) }
                protectedMac.secureInputEnabled = { true }; protectedMac.tick(now: f.now); try f.pump()
                if !beginsBeforeProtection { try swipe(1) }
                try swipe(2)
                let count = f.gestures.count
                f.b.receiveGesture(DockSwipePacket(token: UUID(), axis: axis, phase: 2, progress: 0.6), from: "A")
                f.b.receiveGesture(DockSwipePacket(token: token, axis: axis, phase: 2, progress: 0.6), from: "wrong-peer")
                f.b.receiveKeyboard(KeyboardPacket(token: token, action: .down, keyCode: 10), from: "A")
                try Check.that(f.gestures.count == count && f.keys.isEmpty && !f.a.keyboardActive && !f.b.keyboardActive,
                               "protected swipe preserves peer, token, and keyboard boundaries")
                let end = controllerProtected ? 8 : 4
                if beginsBeforeProtection { try swipe(end) }
                protectedMac.secureInputEnabled = { false }; protectedMac.tick(now: f.now); try f.pump()
                if !beginsBeforeProtection { try swipe(end) }
                try Check.that(f.gestures.map(\.phase) == [1, 2, end] && f.gestures.allSatisfy { $0.axis == axis && $0.token == token },
                               "Dock swipe keeps its axis, phases, and pointer session across protection changes")
                try Check.that(f.a.mode == .controlling && f.b.mode == .receiving && f.a.keyboardActive && f.b.keyboardActive,
                               "protection ending resumes typing in the same pointer session")
            }
        }
    }
    let legacy = try InputFixture(keyboardResume: true, securePointerEntry: true)
    try legacy.enter()
    let token = try legacy.token()
    legacy.b.secureInputEnabled = { true }; legacy.b.tick(now: legacy.now); try legacy.pump()
    let packet = DockSwipePacket(token: token, axis: 1, phase: 1, progress: 0)
    try Check.that(!legacy.a.localGesture(packet), "older peers retain their protected-swipe behavior")
    legacy.b.receiveGesture(packet, from: "A")
    try Check.that(legacy.gestures.isEmpty && legacy.b.mode == .receiving, "unnegotiated protected swipe cannot be injected")
}

func arrowShortcutTests() throws {
    let f = try InputFixture(keyboardResume: true)
    try f.enter()
    let arrowAttributes: CGEventFlags = [.maskNumericPad, .maskSecondaryFn]
    for resumed in [false, true] {
        if resumed {
            f.b.secureInputEnabled = { true }; f.b.tick(now: f.now); try f.pump()
            f.b.secureInputEnabled = { false }; f.b.tick(now: f.now); try f.pump()
        }
        for (modifierCode, modifier) in [(59, CGEventFlags.maskControl), (62, .maskControl), (55, .maskCommand)] {
            let flags = modifier.union(arrowAttributes)
            _ = f.a.localKey(action: .modifiers, keyCode: modifierCode, flags: modifier.rawValue)
            for code in 123...126 {
                for action in [KeyboardPacket.Action.down, .up] {
                    _ = f.a.localKey(action: action, keyCode: code, flags: flags.rawValue)
                    try f.pump()
                    guard let received = f.keys.last, let event = MouseSharing.makeKeyboardEvent(received) else {
                        throw ClipError.invalid("Missing arrow event")
                    }
                    try Check.that(received.keyCode == code && received.action == action && event.flags == flags,
                                   "arrow preserves its original modifier and key attributes (resumed=\(resumed), code=\(code))")
                }
            }
            _ = f.a.localKey(action: .modifiers, keyCode: modifierCode)
            try f.pump()
        }
        if resumed {
            _ = f.a.localKey(action: .down, keyCode: 0, flags: CGEventFlags.maskSecondaryFn.rawValue)
            try f.pump()
            try Check.that(f.keys.last?.flags == 0, "ordinary typing still drops an unobserved Fn after resume")
        }
    }
}

func desktopShortcutTransitionTests() throws {
    guard DockSwipeAdapter.available else { return }
    func binding(_ key: Int, _ flags: Int) -> [String: Any] {
        ["enabled": true, "value": ["type": "standard", "parameters": [65535, key, flags]]]
    }
    let ctrl = CGEventFlags.maskControl
    let flags = ctrl.union([.maskNumericPad, .maskSecondaryFn]).rawValue
    try Check.that(MouseSharing.defaultDesktopShortcuts(in: [:]) == [.left, .right],
                   "a fresh Mac uses the default Mission Control shortcuts")
    try Check.that(MouseSharing.defaultDesktopShortcuts(in: ["79": ["enabled": true], "81": binding(124, Int(flags))]) == [.left, .right],
                   "implicit defaults and explicit Control-arrow bindings are eligible")
    try Check.that(MouseSharing.defaultDesktopShortcuts(in: ["79": ["enabled": false], "81": binding(124, Int(CGEventFlags.maskCommand.rawValue))]).isEmpty &&
                   MouseSharing.defaultDesktopShortcuts(in: ["79": binding(124, Int(flags)), "81": ["enabled": true, "value": "invalid"]]).isEmpty,
                   "disabled, remapped, and malformed Mission Control shortcuts retain their ordinary behavior")
    for os in [15, 27] {
        for side in [ScreenSide.left, .right] {
            let step = DockSwipeAdapter.desktopStep(side, token: UUID(), osMajor: os)
            try Check.that(step.map(\.phase) == [1, 2, 4] && step.allSatisfy {
                (try? $0.validate()) != nil && (side == .right) == ($0.progress > 0)
            } && (side == .right) == (step[2].velocityX > 0), "one legal Dock step in the requested direction")
            for phase in step {
                let events = DockSwipeAdapter.events(phase, at: .zero, marker: MouseSharing.marker, osMajor: os)
                try Check.that(events.count == 2 && events[0].getIntegerValueField(.eventSourceUserData) == MouseSharing.marker,
                               "each native desktop phase has its companion and echo marker")
            }
        }
    }
    try Check.that((try? MousePacket(kind: .switchDesktop, side: .left).validate()) == nil &&
                   (try? MousePacket(kind: .switchDesktop, token: UUID()).validate()) == nil,
                   "desktop command requires both a direction and a session")
    try Check.that((try? MousePacket(kind: .availability, enabled: false, desktopShortcuts: [.left]).validate()) == nil &&
                   (try? MousePacket(kind: .availability, enabled: true, keyboardEnabled: true, desktopShortcuts: [.left, .left]).validate()) == nil,
                   "only enabled input can advertise distinct desktop directions")
    let f = try InputFixture(keyboardResume: true, securePointerEntry: true, secureDockSwipe: true, browserKeyboard: true,
                             desktopShortcuts: [.left, .right])
    try f.enter()
    let session = try f.token()
    f.b.browserPasswordFocused = { true }
    f.b.secureInputEnabled = { true }
    f.b.tick(now: f.now); try f.pump()
    try Check.that(f.b.browserKeyboardActive, "receiver starts in a web password field")

    for code in [123, 124] {
        _ = f.a.localKey(action: .down, keyCode: code, flags: flags)
        _ = f.a.localKey(action: .down, keyCode: code, flags: flags, isRepeat: true)
        _ = f.a.localKey(action: .up, keyCode: code, flags: flags)
        try f.pump()
        try Check.that(f.keys.map(\.action) == [.down, .down, .up] && f.keys.allSatisfy { $0.flags == flags } &&
                       f.keys[0].allowsDesktopFallback == true && f.keys[1].isRepeat && f.keys[1].allowsDesktopFallback == nil &&
                       f.keys[2].allowsDesktopFallback == nil && f.gestures.isEmpty,
                       "active keyboard preserves native Control-arrow press, repeat, release and flags in the browser")
        f.keys.removeAll()
    }

    // Queue the first press before the source even learns that focus has left the field.
    _ = f.a.localKey(action: .down, keyCode: 123, flags: flags)
    guard let inFlight = f.queue.last?.1.keyboard else { throw ClipError.invalid("Expected an in-flight native shortcut") }
    f.b.browserPasswordFocused = { false }
    f.b.tick(now: f.now)
    try Check.that(f.b.keyboardPausedForSecureInput && !f.a.keyboardPausedForSecureInput, "receiver observes focus loss first")
    for invalid in [
        KeyboardPacket(token: UUID(), action: .down, keyCode: 123, flags: flags, allowsDesktopFallback: true),
        KeyboardPacket(token: inFlight.token, action: .down, keyCode: 124, flags: flags),
        KeyboardPacket(token: inFlight.token, action: .down, keyCode: 0, flags: flags, allowsDesktopFallback: true),
        KeyboardPacket(token: inFlight.token, action: .down, keyCode: 123, flags: flags | CGEventFlags.maskCommand.rawValue, allowsDesktopFallback: true),
        KeyboardPacket(token: inFlight.token, action: .down, keyCode: 123, flags: flags, isRepeat: true, allowsDesktopFallback: true)
    ] { f.b.receiveKeyboard(invalid, from: "A") }
    f.b.receiveKeyboard(inFlight, from: "X")
    try Check.that(f.gestures.isEmpty && f.keys.isEmpty, "fallback accepts only an eligible press from the authorized peer and keyboard epoch")
    try f.pump()
    try Check.that(f.gestures.map(\.phase) == [1, 2, 4] && (f.gestures.last?.progress ?? 0) < 0 &&
                   f.keys.isEmpty && f.b.keyboardPausedForSecureInput, "first left shortcut completes while protection is still active")
    _ = f.a.localKey(action: .down, keyCode: 123, flags: flags, isRepeat: true)
    _ = f.a.localKey(action: .up, keyCode: 123)
    _ = f.a.localKey(action: .down, keyCode: 124, flags: flags)
    _ = f.a.localKey(action: .down, keyCode: 0)
    try f.pump()
    try Check.that(f.gestures.count == 6 && f.gestures.last!.progress > 0 && f.keys.isEmpty && f.a.keyboardPausedForSecureInput,
                   "a new right press switches immediately during pause, repeat and text do not")
    f.b.secureInputEnabled = { false }; f.b.tick(now: f.now); try f.pump()
    _ = f.a.localKey(action: .down, keyCode: 124, flags: flags, isRepeat: true)
    _ = f.a.localKey(action: .up, keyCode: 124)
    try f.pump()
    try Check.that(f.gestures.count == 6 && f.keys.isEmpty && f.a.keyboardActive,
                   "resume cannot replay a desktop switch or send an unmatched key-up")
    _ = f.a.localKey(action: .down, keyCode: 124, flags: flags)
    _ = f.a.localKey(action: .up, keyCode: 124)
    try f.pump()
    try Check.that(f.keys.map(\.action) == [.down, .up] && f.keys.first?.flags == flags && f.gestures.count == 6,
                   "first press after resume takes the native route with Control still held")
    f.keys.removeAll()
    f.b.receiveKeyboard(inFlight, from: "A")
    try Check.that(f.keys.isEmpty && f.gestures.count == 6, "previous keyboard epoch cannot replay a desktop step after resume")

    f.b.secureInputEnabled = { true }; f.b.tick(now: f.now); try f.pump()
    f.b.receiveKeyboard(inFlight, from: "A")
    try Check.that(f.b.keyboardPausedForSecureInput && f.gestures.count == 6, "another pause rejects a marked press from two keyboard epochs ago")
    f.b.secureInputEnabled = { false }; f.b.tick(now: f.now); try f.pump()
    f.b.desktopShortcuts = { [.left] }
    f.b.receive(MousePacket(kind: .switchDesktop, token: session, side: .right), from: "A")
    f.b.receive(MousePacket(kind: .switchDesktop, token: UUID(), side: .left), from: "A")
    f.b.receive(MousePacket(kind: .switchDesktop, token: session, side: .left), from: "X")
    f.a.receive(MousePacket(kind: .switchDesktop, token: session, side: .left), from: "B")
    try Check.that(f.gestures.count == 6, "changed binding, stale session, wrong sender and wrong role cannot switch")
    f.a.secureInputEnabled = { true }; f.a.tick(now: f.now); try f.pump()
    try Check.that(!f.a.localKey(action: .down, keyCode: 123, flags: flags), "source protection keeps its keys local")
    f.b.receive(MousePacket(kind: .switchDesktop, token: session, side: .left), from: "A")
    try Check.that(f.gestures.count == 6, "receiver respects the source Mac's protection")
    f.a.secureInputEnabled = { false }; f.a.tick(now: f.now); try f.pump()
    _ = f.a.localKey(action: .down, keyCode: 123, flags: flags | CGEventFlags.maskShift.rawValue)
    _ = f.a.localKey(action: .up, keyCode: 123)
    try f.pump()
    try Check.that(f.gestures.count == 6 && f.keys.count == 2, "other shortcut combinations keep the keyboard path")
    f.a.receive(MousePacket(kind: .availability, enabled: true, keyboardEnabled: true), from: "B")
    _ = f.a.localKey(action: .down, keyCode: 123, flags: flags)
    _ = f.a.localKey(action: .up, keyCode: 123)
    try f.pump()
    try Check.that(f.gestures.count == 6 && f.keys.count == 4, "a build 60 receiver gets ordinary arrow packets")
    f.b.receive(MousePacket(kind: .availability, enabled: true, keyboardEnabled: true), from: "A")
    f.b.receive(MousePacket(kind: .switchDesktop, token: session, side: .left), from: "A")
    try Check.that(f.gestures.count == 6, "a sender without desktop shortcut support cannot request a step")
    f.b.endSession()
    f.b.receive(MousePacket(kind: .switchDesktop, token: session, side: .left), from: "A")
    try Check.that(f.gestures.count == 6, "ending a session invalidates desktop commands")
}

func inputBoundaryTests() throws {
    try remoteSecureKeyboardTests()
    try desktopShortcutTransitionTests()
    try arrowShortcutTests()
    try browserKeyboardTests()
    try secureDockSwipeTests()
    try securePointerEntryTests()
    try keyboardResumeTests()
    for action in [MousePacket.Action.move, .down, .scroll] {
        let f = try InputFixture(); try f.enter(); let token = try f.token()
        let count = f.inputs.count
        f.b.secureInputEnabled = { true }
        f.b.receive(MousePacket(kind: .input, token: token, action: action, dx: 1, dy: 1), from: "A", now: f.now)
        try Check.that(f.inputs.count == count + (action == .scroll ? 0 : 1) && f.b.keyboardPausedForSecureInput,
            "secure input allows plain pointer motion and clicks, and blocks scroll")
        try f.pump()
        try Check.that(f.a.keyboardPausedForSecureInput && !f.a.keyboardActive, "both peers switch to pointer only")
        f.b.receiveKeyboard(KeyboardPacket(token: token, action: .down, keyCode: 0), from: "A")
        f.b.secureInputEnabled = { false }; f.b.tick(now: f.now); try f.pump()
        f.b.receiveKeyboard(KeyboardPacket(token: token, action: .up, keyCode: 0), from: "A")
        try Check.that(f.keys.isEmpty && f.b.keyboardPausedForSecureInput, "old-token keys stay blocked after secure input clears")
        f.b.receive(MousePacket(kind: .input, token: token, action: .move, dx: 4, flags: 0x20000), from: "A")
        try Check.that(f.inputs.last?.flags == 0, "pointer only strips keyboard modifiers")
    }
    let f = try InputFixture()
    try f.enter()
    let token = try f.token()
    f.b.secureInputEnabled = { true }
    f.b.tick(now: f.now); try f.pump()
    for (dx, delay) in [(60.0, 0.0), (-100.0, 0.05), (-4.0, 0.22)] {
        f.b.receive(MousePacket(kind: .input, token: token, action: .move, dx: dx), from: "A", now: f.now.addingTimeInterval(delay))
    }
    try f.pump()
    try Check.that(f.a.mode == .local && f.b.mode == .local && f.a.lastEndReason == .returnEdge, "pointer returns home across the edge while Secure Input remains active")
}

func inputInterruptionTests() throws {
    do {
        let f = try InputFixture()
        try f.enter()
        let token = try f.token()
        f.b.setFileApprovalPending(true)
        try f.pump()
        try Check.that(f.b.mode == .receiving && f.a.mode == .controlling && f.a.remoteEnabled, "approval preserves active pointer control")
        let count = f.inputs.count
        f.b.receive(MousePacket(kind: .input, token: token, action: .down), from: "unpaired")
        f.b.receive(MousePacket(kind: .input, token: UUID(), action: .down), from: "A")
        try Check.that(f.inputs.count == count, "save sheet rejects unknown peers and stale sessions")
        for action in [MousePacket.Action.move, .down, .up] {
            f.b.receive(MousePacket(kind: .input, token: token, action: action, dx: action == .move ? 10 : 0), from: "A")
        }
        _ = f.a.localKey(action: .down, keyCode: 36)
        _ = f.a.localKey(action: .up, keyCode: 36)
        try f.pump()
        try Check.that(f.inputs.count == count + 3 && f.keys.count == 2, "paired mouse click and Return reach the save sheet")
        f.b.setFileApprovalPending(false); try f.pump()
        try Check.that(f.b.mode == .receiving && f.a.mode == .controlling, "closing the sheet preserves pointer control")
        f.b.setFileApprovalPending(true)
        f.b.suspend(.screenLock); try f.pump()
        f.b.setFileApprovalPending(false); try f.pump()
        try Check.that(!f.b.enabled && !f.a.remoteEnabled, "closing approval cannot override screen lock")
    }
    do {
        let f = try InputFixture()
        f.a.setFileApprovalPending(true)
        try f.enter()
        f.a.setFileApprovalPending(false); try f.pump()
        try Check.that(f.a.mode == .controlling && f.b.mode == .receiving, "receiver keeps controlling other Mac throughout approval")
    }
    for reason in [MouseSharing.Suspension.sleep, .displaySleep, .screenLock, .inactiveSession] {
        let f = try InputFixture(); try f.enter(); let token = try f.token()
        var released: Set<Int> = []
        f.b.onKeysReleased = { released = $0 }
        _ = f.a.localGesture(DockSwipePacket(token: token, axis: 2, phase: 1, progress: 0.2))
        _ = f.a.localKey(action: .down, keyCode: 0)
        try f.pump()
        f.b.suspend(reason); try f.pump()
        try Check.that(f.b.mode == .local && !f.b.enabled && f.b.sharingRequested,
            "\(reason) suspends capture while retaining the peer-scoped choice")
        try Check.that(released == [0] && f.gestures.last?.phase == 8,
            "\(reason) releases held keys and cancels the native swipe")
        let gestures = f.gestures.count, inputs = f.inputs.count
        let late = DockSwipePacket(token: token, axis: 2, phase: 2, progress: 0.5)
        f.b.receiveGesture(late, from: "A", now: f.now)
        f.b.receive(MousePacket(kind: .input, token: token, action: .down), from: "A", now: f.now)
        f.b.resume(reason); try f.pump()
        f.b.receiveGesture(late, from: "A", now: f.now)
        try Check.that(f.b.enabled && f.b.mode == .local && f.gestures.count == gestures && f.inputs.count == inputs,
            "\(reason) restores readiness without reviving old input or control")
    }
    let f = try InputFixture()
    f.b.suspend(.sleep); f.b.suspend(.screenLock)
    try f.b.setEnabled(false)
    f.b.resume(.sleep); f.b.resume(.screenLock)
    try Check.that(!f.b.enabled && !f.b.sharingRequested, "explicit off during overlapping suspension stays off after all resumes")
}

func fileRaceTests() throws {
    let folder = try testFolder(); defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("collision.bin")
    var writer: ReceivedFile? = try ReceivedFile(destination: destination)
    try writer?.append(Data([1, 2]), offset: 0, size: 2)
    try Data([9]).write(to: destination)
    try Check.rejects("destination created after acceptance is never overwritten") {
        try writer!.finish(size: 2, digest: Data(SHA256.hash(data: Data([1, 2]))))
    }
    writer = nil
    try Check.that(try Data(contentsOf: destination) == Data([9]), "racing destination keeps its original bytes")
    try Check.that(!(try FileManager.default.contentsOfDirectory(atPath: folder.path)).contains { $0.hasSuffix(".part") }, "failed atomic commit cleans partial data")
    let source = folder.appendingPathComponent("source.bin"); try Data([1, 2, 3]).write(to: source)
    let worker = FileTransferWorker(); defer { worker.stop() }
    var packets: [FilePacket] = [], completions: [(Bool) -> Void] = []
    worker.send = { _, packet, reply in packets.append(packet); completions.append(reply) }
    try worker.offer(url: source, to: "B")
    let old = worker.activeID!; worker.cancel()
    try worker.offer(url: source, to: "B"); let current = worker.activeID!
    completions[0](false)
    worker.receive(FilePacket(kind: .cancel, id: old), from: "B")
    worker.receive(FilePacket(kind: .cancel, id: current), from: "stranger")
    try Check.that(worker.busy && worker.activeID == current, "late send failure, stale cancel, and unknown peer cannot cancel a new transfer")
    worker.receive(FilePacket(kind: .accept, id: current), from: "B")
    worker.receive(FilePacket(kind: .ack, id: current, offset: 2), from: "B")
    try Check.that(!worker.busy, "wrong chunk acknowledgement cancels instead of skipping data")
    for growth in [true, false] {
        try Data([1, 2, 3]).write(to: source)
        try worker.offer(url: source, to: "B"); let id = worker.activeID!
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: growth ? 4 : 1); try handle.close()
        worker.receive(FilePacket(kind: .accept, id: id), from: "B")
        if let offset = packets.last(where: { $0.id == id && $0.kind == .chunk }).map({ ($0.offset ?? 0) + Int64($0.bytes?.count ?? 0) }) {
            worker.receive(FilePacket(kind: .ack, id: id, offset: offset), from: "B")
        }
        try Check.that(!worker.busy && !packets.contains { $0.id == id && $0.kind == .finish },
            "source \(growth ? "growth" : "truncation") is rejected before completion")
    }
}

func clipboardBoundaryTests() throws {
    let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
    for marker in ClipboardCodec.ignored {
        board.clearContents(); board.setString("fixture confidential value", forType: .string)
        board.setData(Data(), forType: .init(marker))
        try Check.that(try ClipboardCodec.read(board) == nil && ClipboardCodec.read(board, allowRemote: true) == nil,
            "sensitive marker \(marker) is excluded from automatic and explicit sending")
    }
    board.clearContents(); board.setString("keep this fixture", forType: .string)
    let originalCount = board.changeCount
    try Check.rejects("invalid UTF-8 never replaces the local clipboard") {
        try ClipboardCodec.write(ClipPayload(type: "public.utf8-plain-text", data: Data([0xC0, 0xAF])), to: board, id: UUID())
    }
    let png = try fixturePNG()
    try Check.rejects("truncated PNG with readable dimensions is rejected") {
        try ClipboardCodec.write(ClipPayload(type: "public.png", data: png.dropLast(20)), to: board, id: UUID())
    }
    try Check.that(board.changeCount == originalCount && board.string(forType: .string) == "keep this fixture",
        "rejected text and image leave existing clipboard intact")
}

func finalBoundaryTests() throws {
    let png = try fixturePNG()
    try Check.that(ClipboardCodec.completePNG(png), "complete PNG chunk stream is accepted")
    try Check.that((0..<png.count).allSatisfy { !ClipboardCodec.completePNG(Data(png.prefix($0))) },
        "every truncated prefix is rejected without native clipboard access")
    var oversized = png; oversized.replaceSubrange(8..<12, with: [255, 255, 255, 255])
    try Check.that(!ClipboardCodec.completePNG(oversized), "oversized PNG chunk length is rejected before indexing or allocation")
    let f = try InputFixture(); try f.enter(); let token = try f.token()
    for axis in [1, 2] {
        for phase in [1, 2, 4] {
            try Check.that(f.a.localGesture(DockSwipePacket(token: token, axis: axis, phase: phase, progress: Double(phase) / 4)),
                "normal axis \(axis) phase \(phase) remains owned by remote control")
            try f.pump()
        }
    }
    try Check.that(f.gestures.map(\.phase) == [1, 2, 4, 1, 2, 4], "completed horizontal and vertical swipes can run back to back")
    let count = f.gestures.count
    f.b.tick(now: f.now.addingTimeInterval(9))
    try Check.that(f.gestures.count == count, "completed gestures are never cancelled twice on later session timeout")
}
