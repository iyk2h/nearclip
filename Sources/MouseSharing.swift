import AppKit
import ApplicationServices
import Carbon
import OSLog
import QuartzCore

struct MousePermissions: Equatable {
    let accessibility: Bool
    let posting: Bool
    let monitoring: Bool
    var granted: Bool { accessibility && posting && monitoring }
    var missing: [String] {
        var items: [String] = []
        if !accessibility { items.append(ui("Accessibility")) }
        else if !posting { items.append(ui("Accessibility input control")) }
        if !monitoring { items.append(ui("Input Monitoring")) }
        return items
    }
    var statusText: String {
        let control = accessibility && posting ? ui("Allowed") : accessibility ? ui("Check input control") : ui("Required")
        return ui("Accessibility: %1$@ · Input Monitoring: %2$@\nNearClip checks again when you return from Settings.", "\(control)", "\(monitoring ? ui("Allowed") : ui("Required"))")
    }
    var explanation: String {
        ui("Check %1$@ in System Settings, then turn on sharing again. Restart NearClip only if macOS asks.", "\(missing.joined(separator: " · "))")
    }
}

// The state machine is also exercised with native=false: no event taps, cursor
// movement, accessibility prompts or generated system input are used in tests.
// The leading sample goes straight to WindowServer. Only follow-up events
// inside the same frame use display pacing, with a bounded timer fallback.
struct PointerPacing {
    static func wait(elapsed: Double, period: Double) -> Double {
        guard elapsed >= 0, elapsed < period * 0.7 else { return 0 }
        return min(0.008, period - elapsed)
    }
}

private final class PointerClock: NSObject {
    var fire: (() -> Void)?
    private var stop: (() -> Void)?
    private var pause: ((Bool) -> Void)?
    private var screen = CGRect.null
    private var period = 0.0
    private var last = -Double.infinity
    private var fallback: DispatchWorkItem?
    func reset() {
        cancel()
        stop?(); stop = nil; pause = nil
        screen = .null; period = 0; last = -.infinity
    }
    deinit { reset() }
    func cancel() { fallback?.cancel(); fallback = nil; pause?(true) }
    func presented() { last = ProcessInfo.processInfo.systemUptime }
    @objc private func frame() {
        guard fallback != nil else { return }
        cancel()
        fire?()
    }
    func deferMove(at point: CGPoint) -> Bool {
        guard #available(macOS 14.0, *) else { return false }
        if !screen.contains(point) {
            reset()
            for display in NSScreen.screens {
                guard let id = display.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
                let bounds = CGDisplayBounds(id.uint32Value)
                guard bounds.contains(point) else { continue }
                screen = bounds
                period = 1 / Double(max(1, display.maximumFramesPerSecond))
                let link = display.displayLink(target: PointerTick(self), selector: #selector(PointerTick.tick(_:)))
                link.isPaused = true
                pause = { link.isPaused = $0 }
                link.add(to: .main, forMode: .common)
                stop = { link.invalidate() }
                break
            }
            return false
        }
        if fallback != nil { return true }
        let wait = PointerPacing.wait(elapsed: ProcessInfo.processInfo.systemUptime - last, period: period)
        guard wait > 0 else { return false }
        let work = DispatchWorkItem { [weak self] in self?.frame() }
        fallback = work
        pause?(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        return true
    }
    @available(macOS 14.0, *)
    private final class PointerTick: NSObject {
        weak var clock: PointerClock?
        init(_ clock: PointerClock) { self.clock = clock }
        @objc func tick(_ link: CADisplayLink) {
            if link.duration > 0 { clock?.period = link.duration }
            clock?.frame()
        }
    }
}

final class MouseSharing {
    enum Mode: String { case local, requesting, controlling, receiving }
    enum Suspension: Hashable { case phone, sleep, displaySleep, inactiveSession, screenLock, shortcutRecording, pairingConfirmation }
    private var suspensions: Set<Suspension> = []
    private var requestedPeer: String?
    var sharingRequested: Bool { requestedPeer != nil || enabled }
    private(set) var mode: Mode = .local
    private(set) var enabled = false
    private(set) var remoteEnabled = false
    private(set) var offReason: InputOffReason = .userOff
    private(set) var remoteOffReason: InputOffReason?
    private(set) var secureInputBlocked = false
    private(set) var remoteSecureInputBlocked = false
    private(set) var keyboardPausedForSecureInput = false
    private var supportsBrowserKeyboard = false
    private var supportsRemoteSecureKeyboard = false
    private var localBrowserField = false
    private var remoteBrowserField = false
    var browserKeyboardActive: Bool {
        keyboardActive && ((mode == .receiving && localBrowserField && !remoteSecureInputBlocked) ||
            (mode == .controlling && remoteBrowserField && !secureInputBlocked))
    }
    private var supportsSecureDockSwipe = false
    private var remoteDesktopShortcuts: [ScreenSide]?
    private var advertisedDesktopShortcuts: [ScreenSide] = []
    private var consumedDesktopArrows: Set<Int> = []
    var desktopShortcuts: () -> [ScreenSide] = { [] }

    // Mission Control stores the left/right bindings under symbolic hotkeys 79 and 81.
    // Missing overrides and enabled entries without a value both use the system defaults.
    static func defaultDesktopShortcuts(in settings: [String: Any]) -> [ScreenSide] {
        let bindings: [(String, Int, ScreenSide)] = [("79", kVK_LeftArrow, .left), ("81", kVK_RightArrow, .right)]
        return bindings.compactMap { id, code, side in
            guard let override = settings[id] else { return side }
            guard let entry = override as? [String: Any], entry["enabled"] as? Bool == true else { return nil }
            guard let value = entry["value"] else { return side }
            guard let binding = value as? [String: Any], binding["type"] as? String == "standard",
                  let params = binding["parameters"] as? [Int], params.count == 3, params[1] == code else { return nil }
            let arrowAttributes = Int(CGEventFlags.maskSecondaryFn.union(.maskNumericPad).rawValue)
            return params[2] & ~arrowAttributes == Int(CGEventFlags.maskControl.rawValue) ? side : nil
        }
    }
    private var enabledDesktopShortcuts: [ScreenSide] {
        enabled && supportsSecureDockSwipe ? desktopShortcuts() : []
    }
    var protectedInputLabel: String { supportsSecureDockSwipe ? ui("Keyboard paused") : ui("Mouse only") }
    private var offersDesktopNavigation: Bool {
        guard let remoteDesktopShortcuts, mode == .controlling || mode == .receiving else { return false }
        let receiverBindings = mode == .receiving ? advertisedDesktopShortcuts : remoteDesktopShortcuts
        let sourceProtected = mode == .receiving ? remoteSecureInputBlocked : secureInputBlocked
        return !sourceProtected && !receiverBindings.isEmpty
    }
    private var supportsSecurePointerEntry = false
    var protectedPointerAvailable: Bool { supportsSecurePointerEntry && (secureInputBlocked || remoteSecureInputBlocked) }
    private var willPauseOnEntry: Bool {
        protectedPointerAvailable && (secureInputBlocked || !supportsRemoteSecureKeyboard)
    }
    private var supportsKeyboardResume = false
    // Only a desktop step may finish crossing the boundary of this keyboard epoch.
    private var pausedKeyboardToken: UUID?
    private var localKeyboardOffer: UUID?
    private var peerKeyboardOffer: UUID?
    var inputPauseMessage: String? {
        if keyboardPausedForSecureInput && offersDesktopNavigation {
            return ui("Desktop shortcuts, the pointer, and trackpad swipes stay available. Keyboard sharing resumes automatically.")
        }
        if keyboardPausedForSecureInput && supportsSecureDockSwipe { return ui("Pointer and trackpad swipes stay active. Type the password on the Mac that shows the field. Keyboard sharing resumes automatically.") }
        if keyboardPausedForSecureInput && supportsKeyboardResume { return ui("Mouse only during Secure Input. Type on the Mac with the password field. Keyboard sharing resumes automatically when Secure Input ends on both Macs.") }
        if keyboardPausedForSecureInput { return ui("Mouse only. Enter passwords on the Mac with the password field. Return to your screen and cross again to share the keyboard.") }
        if browserKeyboardActive || (supportsBrowserKeyboard && protectedPointerAvailable && mode == .local) { return nil }
        if protectedPointerAvailable { return secureInputBlocked ? ui("Secure Input on this Mac. Move the pointer across the edge as usual. Type passwords on this Mac.") : ui("Secure Input on the other Mac. Move the pointer across the edge as usual. Type passwords on that Mac.") }
        if secureInputBlocked { return ui("Secure Input on this Mac paused input sharing. Finish entering your password or leave the protected app, then move to the edge again.") }
        if remoteSecureInputBlocked { return ui("Secure Input on the other Mac paused input sharing. Finish entering your password there, then move to the edge again.") }
        return nil
    }
    private(set) var keyboardSupported = false
    private(set) var gesturesSupported = false
    private var sentGesture: DockSwipePacket?
    private var receivedGesture: DockSwipePacket?
    private var lastGestureHeard: Date?
    private var lastGestureObservation: TimeInterval = -10
    var sendGesture: ((String, DockSwipePacket, @escaping (Bool) -> Void) -> Void)?
    var onGesture: ((DockSwipePacket) -> Void)?
    private(set) var remoteKeyboardEnabled = false
    var keyboardActive: Bool { !keyboardPausedForSecureInput && enabled && keyboardSupported && remoteKeyboardEnabled }
    private(set) var lastEndReason: MouseEndReason?
    private(set) var endedByPeer = false
    var lastEndMessage: String? {
        guard let reason = lastEndReason else { return nil }
        return ui("Last return: %1$@ · %2$@", "\(endedByPeer ? ui("other Mac") : ui("this Mac"))", "\(reason.explanation)")
    }
    private(set) var layout: ScreenLayout?
    private(set) var peer: String?
    private let local: String
    private let native: Bool
    private var token: UUID?
    private var lastHeard = Date()
    private var lastBeat = Date.distantPast
    private var cooldown = Date.distantPast
    private var edgePush = EdgePush()
    var bindings = InputBindings()
    private(set) var peerSupportsNumberedSwitch = false
    private var requestedAtPointer = false
    private var handoffStart = 0.0
    private var consumedSwitchKeys: Set<Int> = []
    private var sourceShortcutModifiers: UInt64 = 0
    var placeCursor: (CGPoint) -> Void = { _ in }
    var pinSourceCursor: (CGPoint) -> Bool = { _ in true }
    var cursorLocation: () -> CGPoint? = { CGEvent(source: nil)?.location }
    private var origin = CGPoint.zero
    private var originRect = CGRect.zero
    private(set) var draggedFileName: String?
    private(set) var fileDropReleased = false
    private var fileDragAnchor: CGPoint?
    private var sourceCursorNeedsPin = false
    var finishedLocalPickup: Bool { mode == .controlling && !returningFile && draggedFileName != nil && fileDragAnchor == nil }
    var finishLocalPickup: ((UUID) -> Bool)?
    var hardwareLeftDown = { CGEventSource.buttonState(.hidSystemState, button: .left) }
    var presentingAppDrag: (UUID) -> Bool = { _ in false }
    private var sawHeldHardwareButton = false
    private var hardwareUpSince: Date?
    private var suppressLateDragUp = false
    private var dropDeadline: Date?
    private var supportsFileDrag = false
    private var supportsReturnFile = false
    private(set) var returningFile = false
    private var controllerButtons: Set<Int> = []
    private var releasedReturn: UUID?
    var canPickUpRemoteDrag: Bool {
        !keyboardPausedForSecureInput && supportsReturnFile && mode == .receiving && pressed == [0] && draggedFileName == nil &&
            pressedKeys.isEmpty && receivedKeyFlags & 0x1E0000 == 0 && !remoteSecureInputBlocked && !secureInputBlocked
    }
    var onFileEdge: ((CGPoint, ScreenSide) -> Void)?
    var onFileDragAccepted: ((UUID) -> Void)?
    var onFileDragMove: ((CGPoint) -> Bool)?
    var onFileDropPosition: ((UUID, CGPoint) -> Bool)?
    var onFileDropReady: ((UUID, Bool) -> Void)?
    private var entrySide: ScreenSide = .left
    private var entryRect = CGRect.zero
    private var position = CGPoint.zero
    private var returnArmed = false
    private var draggingAtReturnEdge = false
    private var pressed: Set<Int> = []
    private var pressedKeys: Set<Int> = []
    private var receivedKeyFlags: UInt64 = 0
    private var localHeldKeys: Set<Int> = []
    private var consumedReturnKey: Int?
    private lazy var eventSource = CGEventSource(stateID: .privateState)
    private var pendingX: Double = 0
    private var pendingY: Double = 0
    private var pendingFlags: UInt64 = 0
    private var movesInFlight = 0
    private var burstStarted: Date?
    private static let moveInterval = 1.0 / 120
    private var tap: CFMachPort?
    private var runSource: CFRunLoopSource?
    private var timer: Timer?
    private var inputActivity: NSObjectProtocol?
    private let logger = Logger(subsystem: "dev.nearclip.mac", category: "input")
    private var controlStarted: TimeInterval?
    private var sentMoves = 0
    private var receivedMoves = 0
    private var combinedMoves = 0
    private var batchingInput = false
    private let pointerClock = PointerClock()
    private var latestMotion: (packet: MousePacket, point: CGPoint)?
    private var tail: DispatchWorkItem?
    private var motionCadence = MotionCadence()
    private var lastCadenceLog = -Double.infinity
    var motionTimingLabel: String? { motionCadence.label }
    private var lastTick: TimeInterval?
    private var maxTimerDelayMS = 0.0
    var maintenanceInterval: TimeInterval? {
        if !enabled {
            guard let requestedPeer, requestedPeer == peer, suspensions.isEmpty else { return nil }
            return 2
        }
        return mode == .controlling ? Self.moveInterval : mode == .local ? 1 : 0.1
    }
    var hideSourceCursor: () -> CGDirectDisplayID? = { nil }
    var showSourceCursor: (CGDirectDisplayID) -> Void = { _ in }
    private var hiddenOn: CGDirectDisplayID?
    private var lastPermissionCheck = Date.distantPast
    static let marker: Int64 = {
        var value: Int64 = 0
        if SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<Int64>.size, &value) == errSecSuccess, value != 0 {
            return value
        }
        return Int64(bitPattern: UInt64(getpid()) ^ 0x4E434C49505F4D4B)
    }()
    private var screenObserver: NSObjectProtocol?
    private static func readDisplayBounds() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32); var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }.reduce(into: [CGRect]()) {
            if !$0.contains($1) { $0.append($1) }
        }
    }
    var displays: () -> [CGRect]
    var send: ((String, MousePacket, @escaping (Bool) -> Void) -> Void)?
    var sendKeyboard: ((String, KeyboardPacket, @escaping (Bool) -> Void) -> Void)?
    var onChange: (() -> Void)?
    var onConsentChange: ((String?) -> Void)?
    // A second, independently authenticated input session. Only the original
    // controller owns the upstream token. The downstream PC gets a fresh one.
    typealias RelaySend = (FeaturePacket, @escaping (Bool) -> Void) -> Void
    var relayDestination: ((ScreenSide) -> RelaySend?)?
    private var relayPush = EdgePush()
    private var relay: (id: UUID, send: RelaySend, accepted: Bool, heard: Date, beat: Date)?
    var relaying: Bool { relay != nil }
    var windowsPeer = false
    private var acceptsPointerEntry = false
    private func forward(_ packet: FeaturePacket) {
        guard let route = relay else { return }
        route.send(packet) { [weak self] ok in
            if !ok, let self, self.relay?.id == route.id { self.endSession(reason: .connectionChanged) }
        }
    }
    private func closeRelay() {
        relayPush = EdgePush()
        guard let route = relay else { return }
        relay = nil
        route.send(FeaturePacket(mouse: MousePacket(kind: .leave, token: route.id))) { _ in }
    }
    func relayReply(_ packet: MousePacket, now: Date = Date()) {
        guard let route = relay, packet.token == route.id else { return }
        switch packet.kind {
        case .accepted, .heartbeat:
            if packet.kind == .accepted { relay?.accepted = true }
            relay?.heard = now
        case .leave, .deny:
            relay = nil
            position = ScreenGeometry.project(CGPoint(x: position.x + (entrySide == .left ? -24 : 24), y: position.y), displays: displays())
            placeCursor(position)
            if native { logger.notice("input_relay_return") }
        default: break
        }
    }
    private func tryRelay(_ packet: MousePacket, now: Date) -> Bool {
        guard let destination = relayDestination, !windowsPeer, keyboardActive, !secureInputBlocked,
              !remoteSecureInputBlocked, draggedFileName == nil, !returningFile, pressed.isEmpty,
              pressedKeys.isEmpty, receivedKeyFlags == 0, packet.flags == 0, receivedGesture == nil,
              let rect = ScreenGeometry.exit(at: position, deltaX: packet.dx, side: entrySide.opposite, displays: displays())
        else { relayPush = EdgePush(); return false }
        guard relayPush.advance(delta: packet.dx, at: now) >= 1 else { return false }
        relayPush = EdgePush()
        guard let send = destination(entrySide.opposite) else { return false }
        flushPresentation()
        let id = UUID()
        relay = (id, send, false, now, now)
        if native { logger.notice("input_relay_request") }
        forward(FeaturePacket(mouse: MousePacket(kind: .enter, token: id, side: entrySide,
                                                  fraction: ScreenGeometry.fraction(position.y, in: rect))))
        return true
    }
    var onPhoneEdge: ((CGPoint,Double,Double,Date) -> Bool)?
    var onOtherEdge: ((ScreenSide, CGPoint, Double, Double) -> Void)?
    var onEdgeProgress: ((CGPoint?, ScreenSide, Double) -> Void)?
    var onLayout: ((ScreenLayout) -> Void)?
    var onInput: ((MousePacket, CGPoint) -> Void)?
    var onRelease: ((Set<Int>) -> Void)?
    var onKeyboardInput: ((KeyboardPacket) -> Void)?
    var onKeysReleased: ((Set<Int>) -> Void)?
    var browserPasswordFocused: () -> Bool = MouseSharing.focusedBrowserPassword
    // Inspect only accessibility roles. Never read a field value, URL, or window title.
    private static func focusedBrowserPassword() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
              ["com.apple.Safari", "com.google.Chrome"].contains(app.bundleIdentifier) else { return false }
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value
        }
        func element(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        let browser = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(browser, 0.05)
        let desktop = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(desktop, 0.05)
        guard var field = element(attribute(browser, kAXFocusedUIElementAttribute)),
              let focused = element(attribute(desktop, kAXFocusedUIElementAttribute)), CFEqual(field, focused),
              attribute(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole else { return false }
        for _ in 0..<32 {
            guard let parent = element(attribute(field, kAXParentAttribute)) else { break }
            if attribute(parent, kAXRoleAttribute) as? String == "AXWebArea" { return true }
            field = parent
        }
        return false
    }
    var secureInputEnabled: () -> Bool = { false }
    var incomingFileDragID: UUID? {
        guard draggedFileName != nil, let token, isReceivingDrop(token) else { return nil }
        return token
    }
    var indicatorPoint: CGPoint { mode == .receiving || returningFile ? position : origin }
    var side: ScreenSide { layout?.peerSide(for: local) ?? .right }
    var active: Bool { mode != .local }
    init(local: String, native: Bool = true) {
        let screens = DisplayBoundsCache(read: Self.readDisplayBounds)
        displays = screens.bounds
        self.local = local; self.native = native
        pointerClock.fire = { [weak self] in self?.flushPresentation() }
        if native {
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
                if screens.refresh() { self?.screensChanged() }
            }
        }
        if native {
            hideSourceCursor = {
                let id = CGMainDisplayID()
                return CGDisplayHideCursor(id) == .success ? id : nil
            }
            showSourceCursor = { CGDisplayShowCursor($0) }
            placeCursor = { CGWarpMouseCursorPosition($0) }
            pinSourceCursor = { CGWarpMouseCursorPosition($0) == .success }
            secureInputEnabled = { IsSecureEventInputEnabled() }
            desktopShortcuts = {
                let bindings = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString)
                return Self.defaultDesktopShortcuts(in: bindings as? [String: Any] ?? [:])
            }
        }
    }
    func setPeer(_ peer: String?, savedLayout: ScreenLayout? = nil, supportsKeyboard: Bool = false, supportsGestures: Bool = false, supportsFileDrag: Bool = false, supportsReturnFile: Bool = false, supportsKeyboardResume: Bool = false, supportsSecurePointerEntry: Bool = false, supportsSecureDockSwipe: Bool = false, supportsBrowserKeyboard: Bool = false, supportsRemoteSecureKeyboard: Bool = false) {
        if self.peer != peer && enabled { try? applyEnabled(false, reason: .connectionChanged) }
        if let peer, requestedPeer != nil, requestedPeer != peer { requestedPeer = nil; onConsentChange?(nil) }
        endSession(notify: false, reason: .connectionChanged); self.peer = peer; remoteEnabled = false; remoteSecureInputBlocked = false
        remoteOffReason = nil; peerSupportsNumberedSwitch = false
        peerDisplays = []; crossing = nil; alignedEdges = false
        localBrowserField = false; remoteBrowserField = false
        remoteDesktopShortcuts = nil; advertisedDesktopShortcuts = []
        self.supportsBrowserKeyboard = supportsKeyboard && supportsKeyboardResume && supportsBrowserKeyboard
        self.supportsRemoteSecureKeyboard = self.supportsBrowserKeyboard && supportsSecurePointerEntry && supportsRemoteSecureKeyboard
        motionCadence = MotionCadence()
        self.supportsFileDrag = supportsFileDrag
        self.supportsReturnFile = supportsFileDrag && supportsReturnFile
        self.supportsKeyboardResume = supportsKeyboard && supportsKeyboardResume
        self.supportsSecurePointerEntry = self.supportsKeyboardResume && supportsSecurePointerEntry
        keyboardSupported = supportsKeyboard; remoteKeyboardEnabled = false
        gesturesSupported = supportsGestures && DockSwipeAdapter.available
        self.supportsSecureDockSwipe = gesturesSupported && self.supportsSecurePointerEntry && supportsSecureDockSwipe
        if native { logger.notice("gesture_capability peer_present=\(peer != nil, privacy: .public) negotiated=\(supportsGestures, privacy: .public) enabled=\(self.gesturesSupported, privacy: .public)") }
        if let peer {
            if let savedLayout, savedLayout.isValid(local: local, peer: peer) { layout = savedLayout }
            else { layout = ScreenLayout(revision: 0, author: local, left: local, right: peer) }
            let wasEnabled = enabled
            restoreIfReady()
            // Restoring a saved choice already announces readiness. Send a
            // single accurate state even if installing capture takes time.
            if wasEnabled == enabled { advertise() }
            publishLayout()
        } else { layout = nil; updateTimer() }
        onChange?()
    }
    private(set) var peerDisplays: [CGRect] = []
    private var crossing: ScreenGeometry.Crossing?
    var hasDisplayMap: Bool { !peerDisplays.isEmpty && ScreenGeometry.validMap(displays()) }

    private(set) var alignedEdges = false
    private func alignment(_ offset: CGFloat) -> ScreenGeometry.Alignment? {
        guard alignedEdges, hasDisplayMap else { return nil }
        return ScreenGeometry.Alignment(left: side == .right ? displays() : peerDisplays,
                                        right: side == .right ? peerDisplays : displays(),
                                        layout: layout, offset: offset)
    }
    func setVerticalOffset(_ offset: CGFloat) {
        guard !active, let layout, layout.revision < UInt64.max - 101,
              let map = alignment(offset), map.offset != (layout.verticalOffset ?? 0) else { return }
        let next = ScreenLayout(revision: layout.revision + 1, author: local, left: layout.left, right: layout.right,
                                leftDisplay: layout.leftDisplay, rightDisplay: layout.rightDisplay, verticalOffset: map.offset)
        self.layout = next; onLayout?(next); publishLayout(); onChange?()
    }
    private func refreshCrossing() {
        edgePush = EdgePush()
        if let map = alignment(layout?.verticalOffset ?? 0) {
            crossing = side == .right ? map.left : map.right
            return
        }
        crossing = hasDisplayMap && displays().count > 1
            ? ScreenGeometry.crossing(displays(), toward: side, preferred: layout?.selected(side.opposite)) : nil
    }
    func screensChanged() {
        if active { endSession(reason: .layoutChanged) }
        edgePush = EdgePush()
        if peer != nil { publishLayout() }
        onChange?()
    }
    private func publishLayout() {
        refreshCrossing()
        let frames = displays()
        let valid = ScreenGeometry.validMap(frames)
        emit(MousePacket(kind: .layout, layout: layout, displayFrames: valid ? frames : nil, alignedEdges: valid ? true : nil))
    }
    func selectDisplay(_ rect: CGRect, slot: ScreenSide) {
        guard !active, hasDisplayMap, let layout, layout.revision < UInt64.max - 101 else { return }
        let frames = slot == side ? peerDisplays : displays()
        guard frames.count > 1,
              ScreenGeometry.crossing(frames, toward: slot.opposite, preferred: rect)?.screen == rect,
              ScreenGeometry.crossing(frames, toward: slot.opposite, preferred: layout.selected(slot))?.screen != rect else { return }
        let next = ScreenLayout(revision: layout.revision + 1, author: local, left: layout.left, right: layout.right,
                                leftDisplay: slot == .left ? rect : layout.leftDisplay,
                                rightDisplay: slot == .right ? rect : layout.rightDisplay)
        self.layout = next; onLayout?(next); publishLayout(); onChange?()
    }
    private func acceptsEdge(_ point: CGPoint, _ rect: CGRect) -> Bool {
        crossing?.accepts(point, on: rect) ?? true
    }
    private func entry(_ fraction: Double) -> (CGPoint, CGRect)? {
        if let crossing, let (point, _) = ScreenGeometry.entry(side: side, fraction: fraction, displays: [crossing.band]) {
            return (point, crossing.screen)
        }
        return ScreenGeometry.entry(side: side, fraction: fraction, displays: displays())
    }
    func setSide(_ side: ScreenSide) {
        guard let peer else { return }
        endSession(reason: .layoutChanged)
        let revision = (layout?.revision ?? 0) + 1
        guard revision < UInt64.max - 100 else { return }
        let layout = ScreenLayout(revision: revision, author: local, left: side == .right ? local : peer, right: side == .right ? peer : local)
        self.layout = layout; onLayout?(layout)
        publishLayout(); onChange?()
    }
    static var permissions: MousePermissions {
        MousePermissions(accessibility: AXIsProcessTrusted(), posting: CGPreflightPostEventAccess(), monitoring: CGPreflightListenEventAccess())
    }
    static var permissionsGranted: Bool { permissions.granted }
    static func requestPermissions() {
        let current = permissions
        // Request only the missing permission, from an explicit enable action.
        if !current.accessibility {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        } else if !current.posting {
            _ = CGRequestPostEventAccess()
        } else if !current.monitoring {
            _ = CGRequestListenEventAccess()
        }
    }
    func setEnabled(_ value: Bool, reason: InputOffReason = .userOff) throws {
        if value { reconcileSuspensions() }
        if value, !suspensions.isEmpty { throw ClipError.invalid(ui("Input sharing resumes after wake or unlock.")) }
        if !value { requestedPeer = nil }
        try applyEnabled(value, reason: reason)
        if value { requestedPeer = peer }
        onConsentChange?(requestedPeer)
        onChange?()
    }
    // Restore only a stored local choice. This does not restore remote consent,
    // session tokens, or held input, and cannot bypass native permissions.
    func restoreConsent(for peer: String) {
        guard !enabled, self.peer == nil else { return }
        requestedPeer = peer
    }
    // Explicit user choice while the authenticated peer's input socket recovers.
    // Do not install an event tap or reuse the previous remote consent/session.
    func requestSharingWhenConnected(to peer: String) {
        guard !enabled, self.peer == nil else { return }
        requestedPeer = peer
        onConsentChange?(peer)
        onChange?()
    }
    func retryRequestedSharing() { restoreIfReady() }
    // Suspend capture, not the user's choice. Consent is scoped to this peer
    // and its pairing; a new device or an explicit stop never inherits it.
    // A save sheet uses the existing paired input session. Avoid overlapping
    // file drags and release any held input when the sheet first appears.
    private var fileApprovalPending = false
    func setFileApprovalPending(_ pending: Bool) {
        guard pending != fileApprovalPending else { return }
        fileApprovalPending = pending
        if pending && mode == .receiving && (!pressed.isEmpty || !pressedKeys.isEmpty ||
            receivedKeyFlags != 0 || receivedGesture != nil || draggedFileName != nil || returningFile) {
            endSession(reason: .disabled)
        }
        onChange?()
    }
    func suspend(_ reason: Suspension) {
        if native { logger.notice("input_suspend reason=\(String(describing: reason), privacy: .public)") }
        suspensions.insert(reason); try? applyEnabled(false, reason: .suspended)
    }
    func resume(_ reason: Suspension) {
        suspensions.remove(reason); restoreIfReady(); onChange?()
        if native { logger.notice("input_resume reason=\(String(describing: reason), privacy: .public) ready=\(self.enabled, privacy: .public)") }
    }
    func reconcileSuspensions() {
        guard native, !suspensions.isEmpty else { return }
        var removed = false
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            let locked = (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
            let activeConsole = (session[kCGSessionOnConsoleKey as String] as? Bool) ?? true
            if !locked, suspensions.remove(.screenLock) != nil { removed = true }
            if activeConsole, suspensions.remove(.inactiveSession) != nil { removed = true }
        }
        if CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
            if suspensions.remove(.displaySleep) != nil { removed = true }
            if suspensions.remove(.sleep) != nil { removed = true }
        }
        if removed {
            if native { logger.notice("suspensions_reconciled remaining=\(self.suspensions.count, privacy: .public)") }
            restoreIfReady(); onChange?()
        }
    }
    private func restoreIfReady() {
        defer { updateTimer() }
        guard !enabled, suspensions.isEmpty, let peer, peer == requestedPeer else { return }
        // Retry only this peer's saved choice, without a permission prompt.
        try? applyEnabled(true)
    }
    private func applyEnabled(_ value: Bool, reason: InputOffReason = .userOff) throws {
        if value && native {
            let current = Self.permissions
            guard current.granted else { throw ClipError.invalid(current.explanation) }
            try installTap()
        }
        if !value {
            offReason = reason
            endSession(reason: .disabled); removeTap(); localHeldKeys = []; consumedReturnKey = nil
            consumedSwitchKeys.removeAll(); sourceShortcutModifiers = 0
        }
        enabled = value; edgePush = EdgePush(); cooldown = Date().addingTimeInterval(0.7)
        updateTimer()
        if native { logger.notice("input_enabled value=\(value, privacy: .public) reason=\(value ? "ready" : reason.rawValue, privacy: .public)") }
        observeSecureInput(); advertise(); onChange?()
    }
    private func updateTimer() {
        guard native else { return }
        if active, inputActivity == nil {
            inputActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Interactive input sharing")
        } else if !active, let activity = inputActivity {
            ProcessInfo.processInfo.endActivity(activity); inputActivity = nil
        }
        guard let interval = maintenanceInterval else { timer?.invalidate(); timer = nil; lastTick = nil; return }
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate(); lastTick = nil
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        if interval >= 0.1 { timer.tolerance = min(0.2, interval * 0.2) }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func beganControl() {
        combinedMoves = 0
        motionCadence = MotionCadence(); lastCadenceLog = -Double.infinity
        controlStarted = ProcessInfo.processInfo.systemUptime
        sentMoves = 0; receivedMoves = 0; maxTimerDelayMS = 0
        updateTimer()
        if native { logger.notice("control_begin role=\(self.mode.rawValue, privacy: .public)") }
    }
    func prepareForDeviceHandoff() {
        guard mode == .local, enabled, remoteEnabled else { return }
        cooldown = .distantPast
    }
    func stop() { try? setEnabled(false) }
    deinit {
        removeTap()
        timer?.invalidate(); timer = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let inputActivity { ProcessInfo.processInfo.endActivity(inputActivity) }
    }
    private func advertise() {
        advertisedDesktopShortcuts = enabledDesktopShortcuts
        emit(MousePacket(kind: .availability, enabled: enabled, offReason: enabled ? nil : offReason.rawValue, keyboardEnabled: enabled && keyboardSupported,
                         secureInputActive: secureInputBlocked, acceptsBrowserKeyboard: localBrowserField ? true : nil,
                         desktopShortcuts: enabled && supportsSecureDockSwipe ? advertisedDesktopShortcuts : nil, switchAtPointer: true))
    }
    private func protectActiveInput() {
        if relaying { endSession(reason: .disabled); return }
        if mode == .receiving && !keyboardPausedForSecureInput { pausedKeyboardToken = localKeyboardOffer ?? token }
        localKeyboardOffer = nil
        peerKeyboardOffer = nil
        guard active, !keyboardPausedForSecureInput else { return }
        guard mode != .requesting || supportsSecurePointerEntry, draggedFileName == nil, !returningFile,
              supportsSecureDockSwipe || (sentGesture == nil && receivedGesture == nil),
              supportsKeyboardResume || (localHeldKeys.isEmpty && pressedKeys.isEmpty && receivedKeyFlags == 0),
              controllerButtons.isSubset(of: [0]), pressed.isSubset(of: [0]) else {
            endSession(reason: .secureInput)
            return
        }
        keyboardPausedForSecureInput = true
        localHeldKeys.removeAll()
        releaseRemoteKeys(token: token)
        pendingX = 0; pendingY = 0; pendingFlags = 0
    }
    // Echo each other's fresh offers on the ordered input channel. A key from
    // before either Mac's pause cannot match the receiver's new keyboard token.
    private func resumeKeyboard(with packet: MousePacket? = nil) {
        guard supportsKeyboardResume, keyboardPausedForSecureInput, enabled, remoteEnabled, remoteKeyboardEnabled,
              mode == .controlling || mode == .receiving, let token,
              (!secureInputBlocked || (mode == .receiving && localBrowserField)),
              (!remoteSecureInputBlocked || (mode == .controlling && remoteBrowserField)) else { return }
        let firstOffer = localKeyboardOffer == nil
        let offer = localKeyboardOffer ?? UUID()
        localKeyboardOffer = offer
        let newPeerOffer = packet?.keyboardOffer.map { $0 != peerKeyboardOffer } ?? false
        if let remote = packet?.keyboardOffer { peerKeyboardOffer = remote }
        if firstOffer || newPeerOffer {
            emit(MousePacket(kind: .keyboardReady, token: token, keyboardOffer: offer, keyboardEcho: peerKeyboardOffer))
        }
        if packet?.keyboardEcho == offer, localKeyboardOffer == offer, peerKeyboardOffer != nil {
            pausedKeyboardToken = nil
            keyboardPausedForSecureInput = false
            onChange?()
        }
    }
    @discardableResult
    private func observeSecureInput(checkBrowserFocus: Bool = false) -> Bool {
        let blocked = enabled && secureInputEnabled()
        let canReceive = blocked && supportsBrowserKeyboard && mode == .receiving && draggedFileName == nil && !returningFile
        let browserField = canReceive && (supportsRemoteSecureKeyboard || (checkBrowserFocus || !secureInputBlocked ? browserPasswordFocused() : localBrowserField))
        guard blocked != secureInputBlocked || browserField != localBrowserField else { return blocked }
        let leftBrowserField = localBrowserField && !browserField
        localBrowserField = browserField
        if blocked { releasedReturn = nil; consumedDesktopArrows.removeAll() }
        secureInputBlocked = blocked
        if (blocked && !browserField) || leftBrowserField { protectActiveInput() }
        edgePush = EdgePush()
        onEdgeProgress?(nil, side, 0)
        if !blocked {
            // Secure input can hide key-up events. Keep keys that are still
            // physically down, but never let a missed release block re-entry.
            localHeldKeys = localHeldKeys.filter { native && CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) }
        }
        if native { logger.notice("secure_input changed blocked=\(blocked, privacy: .public) browser_field=\(browserField, privacy: .public) role=\(self.mode.rawValue, privacy: .public)") }
        advertise(); resumeKeyboard(); onChange?()
        return blocked
    }
    func receive(_ packet: MousePacket, from sender: String, now: Date = Date()) {
        guard sender == peer, (try? packet.validate()) != nil else { return }
        if packet.kind != .input || packet.action != .move || packet.flags != 0 { flushPresentation() }
        if packet.kind == .layout {
            guard let next = packet.layout, next.isValid(local: local, peer: sender) else { return }
            let newer = layout.map { next.isNewer(than: $0) } ?? true
            let frames = packet.displayFrames ?? []
            if newer || frames != peerDisplays || alignedEdges != (packet.alignedEdges == true) {
                if active { endSession(reason: .layoutChanged) }
                edgePush = EdgePush()
                alignedEdges = packet.alignedEdges == true
                peerDisplays = frames
                if newer { layout = next; onLayout?(next) }
                refreshCrossing(); onChange?()
            }
            return
        }
        if packet.kind == .availability {
            let reason = packet.offReason.flatMap(InputOffReason.init(rawValue:))
            if native, remoteEnabled != (packet.enabled == true) || remoteOffReason != reason {
                logger.notice("input_peer_enabled value=\(packet.enabled == true, privacy: .public) reason=\(reason?.rawValue ?? (packet.enabled == true ? "ready" : "unknown"), privacy: .public)")
            }
            acceptsPointerEntry = packet.switchAtPointer == true
            peerSupportsNumberedSwitch = acceptsPointerEntry || windowsPeer
            remoteOffReason = reason
            remoteEnabled = packet.enabled == true
            remoteDesktopShortcuts = packet.desktopShortcuts
            let blocked = packet.secureInputActive == true
            let browserField = supportsBrowserKeyboard && blocked && packet.acceptsBrowserKeyboard == true
            let acceptsKeys = (browserField && mode == .controlling) ||
                (supportsRemoteSecureKeyboard && mode == .requesting && draggedFileName == nil && !returningFile)
            let rotateKeys = (blocked && !acceptsKeys && (!remoteSecureInputBlocked || remoteBrowserField != browserField)) ||
                (remoteBrowserField && !browserField)
            remoteSecureInputBlocked = blocked
            remoteBrowserField = browserField
            if rotateKeys { protectActiveInput() }
            let wasKeyboardEnabled = remoteKeyboardEnabled
            remoteKeyboardEnabled = keyboardSupported && packet.keyboardEnabled == true
            if wasKeyboardEnabled && !remoteKeyboardEnabled { endSession(reason: .disabled, byPeer: true) }
            if !remoteEnabled { endSession(notify: false, reason: .disabled, byPeer: true) }
            resumeKeyboard()
            onChange?(); return
        }
        if packet.kind == .enter {
            if fileApprovalPending && packet.draggedFileName != nil {
                emit(MousePacket(kind: .deny, token: packet.token)); return
            }
            observeSecureInput()
            let receiverOnlySecure = secureInputBlocked && !remoteSecureInputBlocked && packet.pointerOnlyEntry != true &&
                supportsRemoteSecureKeyboard && packet.draggedFileName == nil
            let protectedEntry = (!receiverOnlySecure && secureInputBlocked) || remoteSecureInputBlocked || packet.pointerOnlyEntry == true
            if protectedEntry && (!supportsSecurePointerEntry || packet.draggedFileName != nil) {
                emit(MousePacket(kind: .leave, token: packet.token, endReason: MouseEndReason.secureInput.rawValue)); return
            }
            let atPointer = packet.switchAtPointer == true
            guard enabled, remoteEnabled, mode == .local, atPointer || now >= cooldown,
                  packet.draggedFileName == nil || supportsFileDrag, let side = packet.side,
                  let (edge, rect) = entry(packet.fraction ?? 0.5) else {
                emit(MousePacket(kind: .deny, token: packet.token)); return
            }
            var point = edge
            if atPointer {
                guard !protectedEntry, peerSupportsNumberedSwitch, keyboardActive, side == self.side,
                      localHeldKeys.isEmpty, !hasPhysicalButtonDown, let cursor = cursorLocation(),
                      displays().contains(where: { $0.contains(cursor) }) else {
                    emit(MousePacket(kind: .deny, token: packet.token)); return
                }
                point = cursor
            }
            releasedReturn = nil
            draggedFileName = packet.draggedFileName
            token = packet.token; mode = .receiving; position = point; entryRect = rect; entrySide = side
            if protectedEntry { protectActiveInput() }
            beganControl()
            returnArmed = atPointer; edgePush = EdgePush()
            lastEndReason = nil
            lastHeard = now; lastBeat = .distantPast
            if !atPointer { placeCursor(point) }
            emit(MousePacket(kind: .accepted, token: token, pointerOnlyEntry: keyboardPausedForSecureInput ? true : nil))
            observeSecureInput()
            resumeKeyboard(); onChange?(); return
        }
        guard let token, token == packet.token, enabled else { return }
        observeSecureInput()
        guard self.token == token else { return }
        if relaying && packet.kind == .switchDesktop { return }
        if packet.kind == .switchDesktop {
            if let side = packet.side { performDesktopStep(side, now: now) }
            return
        }
        if packet.kind == .keyboardReady { resumeKeyboard(with: packet); return }
        if keyboardPausedForSecureInput && ![.accepted, .input, .heartbeat, .leave, .deny].contains(packet.kind) { return }
        lastHeard = now
        switch packet.kind {
        case .accepted:
            guard mode == .requesting else { return }
            if native {
                let ms = Int((ProcessInfo.processInfo.systemUptime - handoffStart) * 1000)
                logger.notice("handoff_accepted round_trip_ms=\(ms, privacy: .public)")
            }
            if packet.pointerOnlyEntry == true {
                guard supportsSecurePointerEntry, draggedFileName == nil else { endSession(reason: .secureInput); return }
                protectActiveInput()
            }
            mode = .controlling; lastBeat = .distantPast
            resumeKeyboard()
            beganControl()
            hiddenOn = hideSourceCursor()
            if draggedFileName == nil, !holdSourceCursor() { return }
            if draggedFileName != nil {
                if fileDragAnchor != nil, finishLocalPickup?(token) == true { fileDragAnchor = nil }
                onFileDragAccepted?(token)
            }
            onChange?()
        case .returnFile:
            guard mode == .controlling, supportsReturnFile, !returningFile, draggedFileName == nil else { return }
            guard controllerButtons == [0], localHeldKeys.isEmpty, remoteEnabled, !remoteSecureInputBlocked,
                  let fraction = packet.fraction else { endSession(reason: .handoffCancelled); return }
            returningFile = true
            draggedFileName = packet.draggedFileName
            pendingX = 0; pendingY = 0
            position = returnPosition(fraction: fraction, enteredAtPointer: requestedAtPointer, inset: 1)
            placeCursor(position)
            revealSourceCursor()
            if native { logger.notice("return_drag_controller_accepted") }
            emit(MousePacket(kind: .returnAccepted, token: token))
            onChange?()
        case .returnAccepted:
            guard mode == .receiving, returningFile, pressed == [0] else { return }
            // Finish Finder's copy onto the edge panel while the hardware button stays down on the other Mac.
            pressed.remove(0)
            if native { post(MousePacket(kind: .input, token: token, action: .up), at: position) }
            onFileDragAccepted?(token)
        case .dropFile:
            guard mode == .receiving, !returningFile, draggedFileName != nil, !fileDropReleased else { return }
            fileDropReleased = true
            if native { logger.notice("file_drop_received") }
            let prepared = onFileDropPosition?(token, position) == true
            draggedFileName = nil; fileDropReleased = false
            emit(MousePacket(kind: .dropReady, token: token, preparedImage: prepared ? true : nil))
        case .dropReady:
            if returningFile, mode == .receiving, pressed.isEmpty {
                fileDropReleased = true
                onFileDropReady?(token, packet.preparedImage == true)
                endSession(notify: false, reason: .returnEdge)
                return
            }
            guard mode == .controlling, draggedFileName != nil, fileDropReleased else { return }
            if native { logger.notice("file_drop_acknowledged") }
            onFileDropReady?(token, packet.preparedImage == true)
            fileDragAnchor = nil
            draggedFileName = nil; fileDropReleased = false; dropDeadline = nil
            guard holdSourceCursor() else { return }
            onChange?()
        case .input:
            guard mode == .receiving, !returningFile, draggedFileName == nil || (packet.action == .move && !fileDropReleased) else { return }
            if let route = relay {
                guard route.accepted else { return }
                var input = packet
                input.token = route.id
                forward(FeaturePacket(mouse: input))
                return
            }
            if keyboardPausedForSecureInput {
                guard packet.action == .move || ((packet.action == .down || packet.action == .up) && packet.button == 0) else { return }
                var mouse = packet
                mouse.flags = 0
                apply(mouse, now: now)
            } else { apply(packet, now: now) }
        case .leave: endSession(notify: false, fraction: packet.fraction, reason: packet.endReason.flatMap(MouseEndReason.init(rawValue:)) ?? .peerEnded, byPeer: true)
        case .deny: if mode == .requesting { endSession(notify: false, reason: .notReady, byPeer: true) }
        case .heartbeat: break
        default: break
        }
    }
    // Filtering an event from local apps does not pin the hardware cursor.
    // A Finder drag keeps its own anchor until its local drag session ends.
    private func holdSourceCursor() -> Bool {
        guard pinSourceCursor(origin) else {
            endSession(reason: .cursorCaptureFailed)
            return false
        }
        return true
    }

    // Return true only while local mouse events must be suppressed.
    func localMove(point: CGPoint, dx: Double, dy: Double, flags: UInt64 = 0, buttonsDown: Bool = false, now: Date = Date()) -> Bool {
        guard enabled else { return false }
        observeSecureInput()
        if secureInputBlocked && !keyboardPausedForSecureInput && !protectedPointerAvailable { return false }
        let flags = keyboardPausedForSecureInput || (protectedPointerAvailable && !browserKeyboardActive) ? 0 : flags
        if mode == .receiving {
            // A position-only event is not evidence of local input. In particular,
            // it must not undo a newly accepted handoff with no physical motion.
            if dx != 0 || dy != 0 { endSession(reason: .localMotion) }
            return false
        }
        if mode == .controlling {
            if returningFile {
                position = point
                return true
            }
            if fileDropReleased { return true }
            // The event tap must return to WindowServer before asking it to move the cursor.
            if fileDragAnchor == nil && (dx != 0 || dy != 0) { sourceCursorNeedsPin = true }
            if pendingFlags != flags & 0x1E0000 { flushMove(force: true) }
            // Flush sustained 500–1000 Hz bursts on the next sample after
            // 2 ms. A one-shot deadline drains the tail without extra
            // idle wakeups. A single outstanding move still applies backpressure.
            let elapsed = burstStarted.map { now.timeIntervalSince($0) } ?? .infinity
            pendingX = max(-4096, min(4096, pendingX + dx)); pendingY = max(-4096, min(4096, pendingY + dy)); pendingFlags = flags & 0x1E0000
            // A 125 or 240 Hz device already spaces its events. Send them on arrival;
            // only dense bursts need the timer. Socket backpressure still coalesces motion.
            if elapsed >= 0.0019 || elapsed < 0 {
                burstStarted = now
                flushMove()
            } else {
                scheduleTail(after: 0.002 - elapsed)
            }
            return true
        }
        if mode == .requesting {
            let edge = side == .left ? originRect.minX : originRect.maxX
            let allowedDistance: CGFloat = fileDragAnchor == nil ? 8 : ScreenGeometry.fileEdgeWidth
            if (!requestedAtPointer && abs(point.x - edge) > allowedDistance) || (buttonsDown && draggedFileName == nil) { endSession(reason: .handoffCancelled) }
            return false
        }
        pruneStaleLocalHeldKeys()
        if mode == .local, !buttonsDown, localHeldKeys.isEmpty, flags == 0, now >= cooldown,
           onPhoneEdge?(point,dx,dy,now) == true {
            if edgePush.active { onEdgeProgress?(nil,side,0) }
            edgePush = EdgePush()
            return false
        }
        if mode == .local, !buttonsDown, localHeldKeys.isEmpty, flags == 0, now >= cooldown,
           let onOtherEdge, ScreenGeometry.exit(at: point, deltaX: dx, side: side.opposite, displays: displays()) != nil {
            onOtherEdge(side.opposite, point, dx, dy)
            return false
        }
        guard mode == .local, remoteEnabled, !remoteSecureInputBlocked || protectedPointerAvailable, peer != nil, !buttonsDown, localHeldKeys.isEmpty || willPauseOnEntry, flags == 0, now >= cooldown,
              let rect = ScreenGeometry.exit(at: point, deltaX: dx, side: side, displays: displays()), acceptsEdge(point, rect) else {
            if edgePush.active { onEdgeProgress?(nil, side, 0) }
            edgePush = EdgePush(); return false
        }
        let progress = edgePush.advance(delta: dx, at: now)
        onEdgeProgress?(point, side, progress)
        guard progress >= 1 else { return false }
        requestHandoff(at: point, rect: rect, now: now)
        return false
    }
    func isReceivingDrop(_ id: UUID) -> Bool {
        guard enabled, remoteEnabled, !remoteSecureInputBlocked, !observeSecureInput(), !keyboardPausedForSecureInput else { return false }
        if releasedReturn == id { return true }
        return token == id && (returningFile ? mode == .controlling : mode == .receiving)
    }

    func startFileDrag(named name: String, at point: CGPoint, now: Date = Date()) -> Bool {
        if canPickUpRemoteDrag, enabled, remoteEnabled, !observeSecureInput(), FilePacket.safeName(name),
           let token, let rect = ScreenGeometry.fileExit(at: point, side: entrySide, displays: displays()),
           rect == entryRect, acceptsEdge(point, rect) {
            returningFile = true; draggedFileName = name; position = point
            if native { logger.notice("return_drag_source_captured") }
            emit(MousePacket(kind: .returnFile, token: token, fraction: ScreenGeometry.fraction(point.y, in: crossing?.band ?? rect), draggedFileName: name))
            return returningFile
        }
        pruneStaleLocalHeldKeys()
        guard supportsFileDrag, enabled, remoteEnabled, mode == .local, now >= cooldown, !observeSecureInput(),
              !remoteSecureInputBlocked, localHeldKeys.isEmpty, FilePacket.safeName(name),
              let rect = ScreenGeometry.fileExit(at: point, side: side, displays: displays()), acceptsEdge(point, rect) else { return false }
        fileDragAnchor = point
        draggedFileName = name
        requestHandoff(at: point, rect: rect, now: now)
        return draggedFileName != nil
    }
    func releaseFileDrag() -> Bool {
        guard mode == .controlling, draggedFileName != nil, !fileDropReleased else { return false }
        flushMove(force: true)
        guard mode == .controlling, !observeSecureInput() else { return false }
        fileDropReleased = true; dropDeadline = Date().addingTimeInterval(2)
        if native { logger.notice("file_drop_released") }
        emit(MousePacket(kind: .dropFile, token: token))
        return true
    }
    private func requestHandoff(at point: CGPoint, rect: CGRect, now: Date, atPointer: Bool = false) {
        handoffStart = ProcessInfo.processInfo.systemUptime
        requestedAtPointer = atPointer
        origin = ScreenGeometry.project(point, displays: [rect]); originRect = rect
        releasedReturn = nil
        token = UUID(); mode = .requesting; edgePush = EdgePush(); lastHeard = now; lastEndReason = nil
        if willPauseOnEntry || (protectedPointerAvailable && draggedFileName != nil) { protectActiveInput() }
        updateTimer()
        if native { logger.notice("control_request") }
        emit(MousePacket(kind: .enter, token: token, side: side.opposite, fraction: atPointer ? nil : ScreenGeometry.fraction(point.y, in: crossing?.band ?? rect),
                         pointerOnlyEntry: keyboardPausedForSecureInput ? true : nil, draggedFileName: draggedFileName, switchAtPointer: atPointer ? true : nil))
        onChange?()
    }
    func localButton(action: MousePacket.Action, button: Int, clicks: Int = 1, flags: UInt64 = 0, at point: CGPoint? = nil) -> Bool {
        observeSecureInput()
        if button == 0 && suppressLateDragUp {
            suppressLateDragUp = false
            if action == .up { return true }
        }
        // Only the sender releases this file. A new press still lets the receiver take over.
        if mode == .receiving, !returningFile, action == .up, button == 0,
           draggedFileName != nil || token.map(presentingAppDrag) == true { return true }
        if keyboardPausedForSecureInput && mode == .controlling && button != 0 { return true }
        let flags = keyboardPausedForSecureInput ? 0 : flags
        if returningFile, mode == .controlling, let token {
            guard action == .up, button == 0, controllerButtons == [0], !observeSecureInput() else {
                endSession(reason: .handoffCancelled); return true
            }
            let prepared = onFileDropPosition?(token, point ?? position) == true
            emit(MousePacket(kind: .dropReady, token: token, preparedImage: prepared ? true : nil))
            if self.token == token {
                endSession(notify: false, reason: .returnEdge)
                releasedReturn = token
            }
            return true
        }
        if draggedFileName != nil, mode == .requesting || mode == .controlling {
            let consumed = finishedLocalPickup
            if action == .up && button == 0 && mode == .controlling {
                if !fileDropReleased && !releaseFileDrag() { endSession(reason: .handoffCancelled) }
            } else { endSession(reason: .localButton) }
            return consumed // A still-active Finder drag needs the hardware release.
        }
        if mode == .receiving || mode == .requesting {
            if native, draggedFileName != nil {
                logger.notice("file_drag_interrupted action=\(action.rawValue, privacy: .public) button=\(button, privacy: .public)")
            }
            endSession(reason: .localButton); return false
        }
        guard enabled, mode == .controlling else { return false }
        flushMove(force: true)
        if action == .down { controllerButtons.insert(button) } else { controllerButtons.remove(button) }
        emit(MousePacket(kind: .input, token: token, action: action, button: button, clicks: max(1, min(3, clicks)), flags: flags & 0x1E0000))
        return true
    }
    // Only normalized Dock swipe fields cross the network, never opaque CGEvent data.
    func localGesture(_ packet: DockSwipePacket) -> Bool {
        guard draggedFileName == nil, enabled, (try? packet.validate()) != nil else { return false }
        if mode == .receiving || mode == .requesting { endSession(reason: .localScroll); return false }
        observeSecureInput()
        guard mode == .controlling, gesturesSupported, remoteEnabled, !keyboardPausedForSecureInput || supportsSecureDockSwipe, let token,
              let peer, let sendGesture else { return false }
        // Once a swipe belongs to the remote Mac, malformed sequence updates
        // must not leak into the source Dock. Ignore them but keep ownership.
        guard packet.phase == 1 ? sentGesture == nil : sentGesture?.axis == packet.axis else { return sentGesture != nil }
        if native, packet.phase == 1 || packet.isTerminal {
            logger.notice("gesture_send phase=\(packet.phase, privacy: .public) axis=\(packet.axis, privacy: .public)")
        }
        var outgoing = packet; outgoing.token = token
        flushMove(force: true)
        guard self.token == token, mode == .controlling, !keyboardPausedForSecureInput || supportsSecureDockSwipe else { return false }
        sentGesture = packet.isTerminal ? nil : outgoing
        sendGesture(peer, outgoing) { [weak self] success in
            guard let self, !success, self.token == token else { return }
            self.endSession(notify: false, reason: .sendFailed)
        }
        return true
    }
    func receiveGesture(_ packet: DockSwipePacket, from sender: String, now: Date = Date()) {
        flushPresentation()
        guard !relaying, draggedFileName == nil, enabled, remoteEnabled, gesturesSupported, mode == .receiving,
              sender == peer, packet.token == token, (try? packet.validate()) != nil else { return }
        observeSecureInput()
        guard mode == .receiving, token == packet.token, !keyboardPausedForSecureInput || supportsSecureDockSwipe else { return }
        guard packet.phase == 1 ? receivedGesture == nil : receivedGesture?.axis == packet.axis else { return }
        lastHeard = now
        if native, packet.phase == 1 || packet.isTerminal {
            logger.notice("gesture_receive phase=\(packet.phase, privacy: .public) axis=\(packet.axis, privacy: .public)")
        }
        receivedGesture = packet.isTerminal ? nil : packet
        lastGestureHeard = packet.isTerminal ? nil : now
        onGesture?(packet)
        if native { postGesture(packet) }
    }
    private func postGesture(_ packet: DockSwipePacket) {
        let events = DockSwipeAdapter.events(packet, at: position, marker: Self.marker)
        for event in events { event.post(tap: .cgSessionEventTap) }
        if packet.phase == 1 || packet.isTerminal {
            logger.notice("gesture_post phase=\(packet.phase, privacy: .public) axis=\(packet.axis, privacy: .public) events=\(events.count, privacy: .public) keyboard_paused=\(self.keyboardPausedForSecureInput, privacy: .public)")
        }
    }
    private func performDesktopStep(_ side: ScreenSide, now: Date) {
        guard let token, mode == .receiving, enabled, remoteEnabled, remoteKeyboardEnabled, !remoteSecureInputBlocked,
              !returningFile, draggedFileName == nil, pressed.isEmpty, receivedGesture == nil,
              remoteDesktopShortcuts != nil, advertisedDesktopShortcuts.contains(side), enabledDesktopShortcuts.contains(side) else { return }
        lastHeard = now
        if native { logger.notice("desktop_switch requested keyboard_paused=\(self.keyboardPausedForSecureInput, privacy: .public)") }
        for phase in DockSwipeAdapter.desktopStep(side, token: token) {
            onGesture?(phase)
            if native { postGesture(phase) }
        }
    }

    private func eligibleDesktopShortcut(code: Int, flags: UInt64) -> ScreenSide? {
        guard mode == .controlling,
              let side = KeyboardPacket.desktopDirection(keyCode: code, flags: flags),
              supportsSecureDockSwipe, remoteEnabled, remoteKeyboardEnabled, remoteDesktopShortcuts?.contains(side) == true,
              !returningFile, controllerButtons.isEmpty, sentGesture == nil,
              !localHeldKeys.contains(kVK_Function), !native || !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Function)) else { return nil }
        return side
    }

    private var hasPhysicalButtonDown: Bool {
        native && (0...2).contains { CGEventSource.buttonState(.combinedSessionState, button: CGMouseButton(rawValue: UInt32($0))!) }
    }

    private func selectMac(_ destination: ScreenSide, keyCode: Int, modifiers: UInt64) -> Bool {
        guard peerSupportsNumberedSwitch, remoteEnabled, layout != nil,
              draggedFileName == nil, !returningFile, !hasPhysicalButtonDown, controllerButtons.isEmpty,
              sentGesture == nil, localHeldKeys.allSatisfy({ (KeyboardPacket.modifierMasks[$0] ?? 0) & modifiers != 0 }) else { return false }
        if destination == side && (mode == .local || mode == .receiving) {
            guard keyboardActive, !remoteSecureInputBlocked || supportsRemoteSecureKeyboard,
                  let point = cursorLocation(), let rect = displays().first(where: { $0.contains(point) }) else { return false }
            if mode == .receiving { endSession() }
            // The local app saw these modifiers go down. Give it their releases as well.
            sourceShortcutModifiers = modifiers
            localHeldKeys.removeAll()
            requestHandoff(at: point, rect: rect, now: Date(), atPointer: acceptsPointerEntry)
        } else if destination != side && mode != .local {
            endSession(reason: .returnShortcut)
        }
        consumedSwitchKeys.insert(keyCode)
        return true
    }

    func emergencyStop() { try? setEnabled(false, reason: .emergencyStop) }
    // Called only by the enabled input tap. Key codes follow the receiving Mac's
    // input source; text and keyboard history are never collected.
    func localKey(action: KeyboardPacket.Action, keyCode: Int, flags: UInt64 = 0, isRepeat: Bool = false) -> Bool {
        guard enabled, (0...127).contains(keyCode) else { return false }
        if mode == .local, edgePush.active { edgePush = EdgePush(); onEdgeProgress?(nil, side, 0) }
        let chord = action == .down && !isRepeat ? InputChord.fromEvent(code: keyCode, flags: flags) : nil
        if chord == bindings.stop { emergencyStop(); return true }
        if consumedReturnKey == keyCode {
            if action == .up { consumedReturnKey = nil; return true }
            if isRepeat { return true }
            consumedReturnKey = nil
        }
        if mode == .controlling, chord == bindings.bringBack {
            consumedReturnKey = keyCode
            endSession(reason: .returnShortcut)
            return true
        }
        if consumedSwitchKeys.contains(keyCode) {
            if action == .up { consumedSwitchKeys.remove(keyCode); return true }
            if isRepeat { return true }
            consumedSwitchKeys.remove(keyCode)
        }
        let previousModifiers = sourceShortcutModifiers
        sourceShortcutModifiers &= flags
        if action == .modifiers, let mask = KeyboardPacket.modifierMasks[keyCode], previousModifiers & mask != 0 {
            return false
        }
        if let chord, chord == bindings.left || chord == bindings.right, !observeSecureInput(),
           selectMac(chord == bindings.left ? .left : .right, keyCode: keyCode, modifiers: chord.flags) { return true }
        let flags = flags & ~sourceShortcutModifiers
        if mode == .receiving, (canPickUpRemoteDrag || returningFile), action == .modifiers,
           !localHeldKeys.contains(keyCode), flags & (KeyboardPacket.modifierMasks[keyCode] ?? 0) == 0 {
            return false // A modifier release without a local press does not take over a Finder drag.
        }
        if draggedFileName != nil { endSession(reason: .localKeyboard); return false }
        if observeSecureInput() { return false }
        if consumedDesktopArrows.contains(keyCode) {
            if action == .up { consumedDesktopArrows.remove(keyCode) }
            return true
        }
        let desktop = eligibleDesktopShortcut(code: keyCode, flags: flags)
        let desktopPress = action == .down && !isRepeat ? desktop : nil
        // Flush before choosing the route: sending pending motion can change the session or pause the keyboard.
        if mode == .controlling {
            flushMove(force: true)
            guard mode == .controlling else { return true }
            if secureInputBlocked { return false }
        }
        // While the pointer belongs to the peer, a password intended for that
        // peer must not fall through into the foreground app on this Mac.
        if keyboardPausedForSecureInput {
            if let desktopPress, let token {
                consumedDesktopArrows.insert(keyCode)
                emit(MousePacket(kind: .switchDesktop, token: token, side: desktopPress))
            }
            return mode == .controlling
        }
        if localKeyboardOffer != nil {
            // A release or repeat from the protected interval belongs to the local Mac.
            if (action == .up || isRepeat) && !localHeldKeys.contains(keyCode) { return isRepeat && mode == .controlling }
            if action == .modifiers, let mask = KeyboardPacket.modifierMasks[keyCode],
               flags & mask == 0 && !localHeldKeys.contains(keyCode) && keyCode != 57 { return false }
        }
        switch action {
        case .down: localHeldKeys.insert(keyCode)
        case .up: localHeldKeys.remove(keyCode)
        case .modifiers:
            guard let mask = KeyboardPacket.modifierMasks[keyCode] else { return false }
            if flags & mask == 0 { localHeldKeys = localHeldKeys.filter { KeyboardPacket.modifierMasks[$0] != mask } }
            else if keyCode != 57 {
                if localHeldKeys.contains(keyCode) { localHeldKeys.remove(keyCode) } else { localHeldKeys.insert(keyCode) }
            }
        }
        if mode == .receiving || mode == .requesting { endSession(reason: .localKeyboard); return false }
        guard mode == .controlling else { return false }
        guard keyboardActive else { endSession(reason: .localKeyboard); return false }
        guard let token, let peer, mode == .controlling, let sendKeyboard else { endSession(reason: .sendFailed); return true }
        var keyFlags = flags & KeyboardPacket.allowedFlags
        if peerKeyboardOffer != nil {
            let heldModifiers = localHeldKeys.reduce(UInt64(0)) { $0 | (KeyboardPacket.modifierMasks[$1] ?? 0) }
            var eventAttributes: CGEventFlags = [.maskAlphaShift, .maskNumericPad]
            // macOS can mark an arrow as a function key without a physical Fn press.
            if (kVK_LeftArrow...kVK_UpArrow).contains(keyCode) { eventAttributes.insert(.maskSecondaryFn) }
            keyFlags &= heldModifiers | eventAttributes.rawValue
        }
        // Control may still be held across a pause. Preserve it only for this configured desktop shortcut.
        if desktop != nil { keyFlags |= CGEventFlags.maskControl.rawValue }
        let packet = KeyboardPacket(token: peerKeyboardOffer ?? token, action: action, keyCode: keyCode,
                                    flags: keyFlags, isRepeat: isRepeat, allowsDesktopFallback: desktopPress == nil ? nil : true)
        guard (try? packet.validate()) != nil else { endSession(reason: .localKeyboard); return false }
        sendKeyboard(peer, packet) { [weak self] success in
            guard let self, !success, self.token == token else { return }
            self.endSession(notify: false, reason: .sendFailed)
        }
        return true
    }
    func receiveKeyboard(_ packet: KeyboardPacket, from sender: String, now: Date = Date()) {
        flushPresentation()
        guard draggedFileName == nil, sender == peer, mode == .receiving,
              (try? packet.validate()) != nil else { return }
        observeSecureInput(checkBrowserFocus: true)
        if keyboardPausedForSecureInput, packet.allowsDesktopFallback == true,
           packet.token == pausedKeyboardToken || packet.token == localKeyboardOffer,
           let side = KeyboardPacket.desktopDirection(keyCode: packet.keyCode, flags: packet.flags) {
            performDesktopStep(side, now: now)
            return
        }
        guard keyboardActive, !remoteSecureInputBlocked, !secureInputBlocked || localBrowserField,
              packet.token == (localKeyboardOffer ?? token) else { return }
        lastHeard = now
        if let route = relay {
            guard route.accepted else { return }
            forward(FeaturePacket(keyboard: KeyboardPacket(token: route.id, action: packet.action, keyCode: packet.keyCode,
                                                          flags: packet.flags, isRepeat: packet.isRepeat)))
            return
        }
        switch packet.action {
        case .down:
            if packet.isRepeat { guard pressedKeys.contains(packet.keyCode) else { return } }
            else { guard pressedKeys.insert(packet.keyCode).inserted else { return } }
        case .up: guard pressedKeys.remove(packet.keyCode) != nil else { return }
        case .modifiers:
            let mask = KeyboardPacket.modifierMasks[packet.keyCode]!
            if packet.flags & mask == 0 { pressedKeys = pressedKeys.filter { KeyboardPacket.modifierMasks[$0] != mask } }
            else if packet.keyCode != 57 {
                if pressedKeys.contains(packet.keyCode) { pressedKeys.remove(packet.keyCode) } else { pressedKeys.insert(packet.keyCode) }
            }
        }
        receivedKeyFlags = packet.flags
        onKeyboardInput?(packet)
        if native { postKeyboard(packet) }
    }
    private func pruneStaleLocalHeldKeys() {
        guard native, !localHeldKeys.isEmpty else { return }
        localHeldKeys = localHeldKeys.filter { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) }
    }
    func tick(now: Date = Date()) {
        guard enabled else { restoreIfReady(); return }
        if let route = relay {
            if now.timeIntervalSince(route.heard) > (route.accepted ? 2 : 1) { endSession(reason: .timeout); return }
            if route.accepted && now.timeIntervalSince(route.beat) >= 0.4 {
                relay?.beat = now
                forward(FeaturePacket(mouse: MousePacket(kind: .heartbeat, token: route.id)))
            }
        }
        if !active { pruneStaleLocalHeldKeys() }
        if active {
            let uptime = ProcessInfo.processInfo.systemUptime
            if let lastTick { maxTimerDelayMS = max(maxTimerDelayMS, max(0, uptime - lastTick - (maintenanceInterval ?? 0)) * 1000) }
            lastTick = uptime
        }
        if native, now.timeIntervalSince(lastPermissionCheck) > 1 {
            lastPermissionCheck = now
            if !Self.permissionsGranted { try? applyEnabled(false, reason: .permissions); return }
            if peer != nil && enabledDesktopShortcuts != advertisedDesktopShortcuts { advertise() }
        }
        observeSecureInput(checkBrowserFocus: true)
        guard active else { return }
        if let dropDeadline, now > dropDeadline { endSession(reason: .timeout); return }
        // Heartbeats prove liveness, not progress of an interactive Dock swipe.
        // Bound a missing ended/cancelled event so its animation cannot stay open.
        if receivedGesture != nil, let lastGestureHeard, now.timeIntervalSince(lastGestureHeard) > 8 {
            endSession(reason: .timeout); return
        }
        if now.timeIntervalSince(lastHeard) > (mode == .requesting ? 1 : 2) { endSession(reason: .timeout); return }
        if finishedLocalPickup && !fileDropReleased {
            // Finder's synthetic release ends its drag. Its combined button state no longer
            // represents the trackpad. Recover a missed hardware up only after observing down.
            if hardwareLeftDown() {
                sawHeldHardwareButton = true
                hardwareUpSince = nil
            } else if sawHeldHardwareButton {
                if let since = hardwareUpSince {
                    if now.timeIntervalSince(since) >= 0.04 && releaseFileDrag() {
                        suppressLateDragUp = true
                        if native { logger.notice("file_drag_hardware_release_recovered") }
                    }
                } else { hardwareUpSince = now }
            }
        }
        if sourceCursorNeedsPin {
            sourceCursorNeedsPin = false
            if mode == .controlling, !returningFile, !fileDropReleased, fileDragAnchor == nil, !holdSourceCursor() { return }
        }
        flushMove()
        if now.timeIntervalSince(lastBeat) >= 0.5 {
            lastBeat = now; emit(MousePacket(kind: .heartbeat, token: token))
        }
    }
    // A short burst can stop between maintenance ticks. Drain its tail on
    // the same 2 ms deadline as continuous motion, only while data is pending.
    private func scheduleTail(after delay: TimeInterval) {
        guard native, tail == nil, movesInFlight == 0, pendingX != 0 || pendingY != 0 else { return }
        let work = DispatchWorkItem { [weak self, session = token] in
            guard let self, self.token == session else { return }
            self.tail = nil
            self.flushMove()
        }
        tail = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func flushMove(force: Bool = false) {
        tail?.cancel(); tail = nil
        guard mode == .controlling, force || movesInFlight == 0, pendingX != 0 || pendingY != 0 else { return }
        observeSecureInput()
        guard mode == .controlling, pendingX != 0 || pendingY != 0 else { return }
        let dx = pendingX, dy = pendingY; pendingX = 0; pendingY = 0
        sentMoves += 1
        movesInFlight += 1
        let session = token
        emit(MousePacket(kind: .input, token: token, action: .move, dx: dx, dy: dy, flags: pendingFlags, motionSentAt: ProcessInfo.processInfo.systemUptime)) { [weak self] success in
            guard let self, self.token == session else { return }
            self.movesInFlight = max(0, self.movesInFlight - 1)
            // Drain accumulated motion as soon as the socket accepts input.
            // Waiting for the next display-rate tick adds avoidable latency.
            if success { self.flushMove() }
        }
    }
    private func apply(_ packet: MousePacket, now: Date) {
        guard let action = packet.action else { return }
        switch action {
        case .move:
            receivedMoves += 1
            let uptime = ProcessInfo.processInfo.systemUptime
            motionCadence.record(sent: packet.motionSentAt, arrived: uptime)
            if native, motionCadence.count >= 10, uptime - lastCadenceLog >= 5 {
                lastCadenceLog = uptime
                logger.notice("motion_cadence samples=\(self.motionCadence.count, privacy: .public) source_p95_ms=\(self.motionCadence.sourceP95, privacy: .public) arrival_p95_ms=\(self.motionCadence.arrivalP95, privacy: .public) excess_p95_ms=\(self.motionCadence.excessP95, privacy: .public) bursts=\(self.motionCadence.bursts, privacy: .public)")
            }
            let next = CGPoint(x: position.x + packet.dx, y: position.y + packet.dy)
            let atReturnEdge = entrySide == .left ? next.x <= entryRect.minX + 1 && packet.dx < 0 : next.x >= entryRect.maxX - 1 && packet.dx > 0
            // Entry is only four points inside the screen. Do not interpret a
            // single reverse delta there as an intentional return. First move
            // into the display, then push its edge continuously, as on entry.
            if returnArmed, atReturnEdge, pressed.isEmpty, entryRect.contains(position), acceptsEdge(position, entryRect) {
                if edgePush.advance(delta: packet.dx, at: now) >= 1 {
                    endSession(fraction: ScreenGeometry.fraction(position.y, in: crossing?.band ?? entryRect), reason: .returnEdge); return
                }
            } else {
                edgePush = EdgePush()
            }
            position = entryRect.contains(next) ? next : ScreenGeometry.project(next, displays: displays())
            if tryRelay(packet, now: now) { return }
            let pickup = !pressed.isEmpty && packet.flags == 0 && canPickUpRemoteDrag && acceptsEdge(position, entryRect)
            draggingAtReturnEdge = pickup &&
                ScreenGeometry.fileExit(at: position, side: entrySide, displays: displays()) == entryRect
            if pickup,
               ScreenGeometry.exit(at: position, deltaX: packet.dx, side: entrySide, displays: displays(), distance: 120) == entryRect {
                onFileEdge?(position, entrySide)
            }
            let depth = entrySide == .left ? position.x - entryRect.minX : entryRect.maxX - position.x
            if depth >= min(24, entryRect.width / 4) { returnArmed = true }
        case .down:
            guard !pressed.contains(packet.button) else { return }; pressed.insert(packet.button)
            edgePush = EdgePush()
        case .up:
            guard pressed.remove(packet.button) != nil else { return }
            if packet.button == 0 && draggingAtReturnEdge {
                // Finder did not accept this pickup. Trailing motion must not return an empty cursor.
                returnArmed = false; edgePush = EdgePush(); draggingAtReturnEdge = false
                if native { logger.notice("return_edge_released_without_pickup") }
            }
        case .scroll: break
        }
        if packet.flags != 0 { receivedKeyFlags |= (packet.flags & KeyboardPacket.allowedFlags) }
        // Always project each delta first, including off-screen movement.
        // Only plain cursor motion may skip intermediate WindowServer posts.
        if action == .move, pressed.isEmpty, draggedFileName == nil, packet.flags == 0,
           batchingInput || (native && pointerClock.deferMove(at: position)) {
            if let x = latestMotion?.packet.dx, let y = latestMotion?.packet.dy {
                let dx = x + packet.dx
                let dy = y + packet.dy
                if abs(dx) <= 4096 && abs(dy) <= 4096 {
                    latestMotion?.packet.dx = dx
                    latestMotion?.packet.dy = dy
                    latestMotion?.packet.motionSentAt = packet.motionSentAt
                    latestMotion?.point = position
                    combinedMoves += 1
                    return
                }
                flushPresentation()
            }
            latestMotion = (packet, position)
            return
        }
        flushPresentation()
        present(packet, at: position)
    }
    func setInputBatch(_ active: Bool) {
        batchingInput = active
        if !active, let motion = latestMotion {
            if native && pointerClock.deferMove(at: motion.point) { return }
            flushPresentation()
        }
    }
    private func flushPresentation() {
        guard let motion = latestMotion else { return }
        latestMotion = nil
        pointerClock.cancel()
        guard mode == .receiving, token == motion.packet.token else { return }
        present(motion.packet, at: motion.point)
    }
    private func present(_ packet: MousePacket, at position: CGPoint) {
        onInput?(packet, position)
        if native {
            let action = packet.action
            if action == .move { pointerClock.presented() }
            if action == .move, draggedFileName != nil, onFileDragMove?(position) == true { return }
            post(packet, at: position)
        }
    }
    private func revealSourceCursor() {
        if let id = hiddenOn { showSourceCursor(id); hiddenOn = nil }
    }

    private func returnPosition(fraction: Double, enteredAtPointer: Bool, inset: CGFloat = 24) -> CGPoint {
        if enteredAtPointer || crossing != nil, let (edge, rect) = entry(fraction) {
            var point = ScreenGeometry.clamp(edge, to: rect, inset: inset)
            if alignedEdges { point.y = edge.y }
            return point
        }
        return ScreenGeometry.clamp(CGPoint(x: origin.x, y: originRect.minY + originRect.height * fraction), to: originRect, inset: inset)
    }

    private func releaseRemoteKeys(token oldToken: UUID?) {
        if !pressedKeys.isEmpty || receivedKeyFlags != 0 {
            onKeysReleased?(pressedKeys)
            if native, let oldToken {
                var released = Set<Int>()
                for key in pressedKeys.sorted() {
                    released.insert(key)
                    postKeyboard(KeyboardPacket(token: oldToken, action: KeyboardPacket.modifierMasks[key] == nil ? .up : .modifiers, keyCode: key))
                }
                for (key, mask) in KeyboardPacket.modifierMasks.sorted(by: { $0.key < $1.key })
                where (receivedKeyFlags & mask) != 0 && !released.contains(key) {
                    postKeyboard(KeyboardPacket(token: oldToken, action: .modifiers, keyCode: key))
                }
                // Clear flags even when only Caps Lock was carried by an event.
                postKeyboard(KeyboardPacket(token: oldToken, action: .modifiers, keyCode: 55))
            }
            pressedKeys = []; receivedKeyFlags = 0
        }
    }
    func endSession(notify: Bool = true, fraction: Double? = nil, reason: MouseEndReason = .stopped, byPeer: Bool = false) {
        closeRelay()
        let old = mode, oldToken = token, wasAtPointer = requestedAtPointer
        requestedAtPointer = false
        pausedKeyboardToken = nil
        consumedDesktopArrows.removeAll()
        keyboardPausedForSecureInput = false
        localKeyboardOffer = nil; peerKeyboardOffer = nil
        let cursorReturned = returningFile && old == .controlling
        returningFile = false; controllerButtons.removeAll(); releasedReturn = nil
        if let gesture = receivedGesture {
            let cancelled = gesture.cancelled
            onGesture?(cancelled)
            if native { postGesture(cancelled) }
        }
        sentGesture = nil; receivedGesture = nil; lastGestureHeard = nil
        if old != .local, native {
            let duration = Int((ProcessInfo.processInfo.systemUptime - (controlStarted ?? ProcessInfo.processInfo.systemUptime)) * 1000)
            logger.notice("control_end role=\(old.rawValue, privacy: .public) reason=\(reason.rawValue, privacy: .public) peer_ended=\(byPeer, privacy: .public) duration_ms=\(duration, privacy: .public) sent_moves=\(self.sentMoves, privacy: .public) received_moves=\(self.receivedMoves, privacy: .public) combined_moves=\(self.combinedMoves, privacy: .public) max_timer_delay_ms=\(Int(self.maxTimerDelayMS), privacy: .public)")
        }
        sourceCursorNeedsPin = false
        pointerClock.reset()
        latestMotion = nil; tail?.cancel(); tail = nil
        controlStarted = nil; sentMoves = 0; receivedMoves = 0; maxTimerDelayMS = 0
        if old != .local { lastEndReason = reason; endedByPeer = byPeer }
        fileDragAnchor = nil
        sawHeldHardwareButton = false; hardwareUpSince = nil
        draggedFileName = nil; fileDropReleased = false; dropDeadline = nil
        mode = .local; token = nil; pendingX = 0; pendingY = 0; edgePush = EdgePush(); movesInFlight = 0
        updateTimer()
        burstStarted = nil
        returnArmed = false
        draggingAtReturnEdge = false
        cooldown = Date().addingTimeInterval(0.7)
        onEdgeProgress?(nil, side, 0)
        releaseRemoteKeys(token: oldToken)
        if !pressed.isEmpty {
            onRelease?(pressed)
            if native { for button in pressed { post(MousePacket(kind: .input, token: oldToken, action: .up, button: button), at: position) } }
            pressed = []
        }
        if old == .controlling, !cursorReturned {
            let point: CGPoint
            if let fraction {
                point = returnPosition(fraction: fraction, enteredAtPointer: wasAtPointer)
            } else {
                let home = wasAtPointer || reason == .returnShortcut ? origin : ScreenGeometry.clamp(origin, to: originRect, inset: 24)
                point = ScreenGeometry.project(home, displays: displays())
            }
            let before = reason == .returnShortcut ? cursorLocation() : nil
            if before != point { placeCursor(point) }
            if native, let before {
                let distance = hypot(before.x - point.x, before.y - point.y)
                logger.notice("shortcut_return correction_pt=\(distance, format: .fixed(precision: 2), privacy: .public)")
            }
        }
        revealSourceCursor()
        if notify, let oldToken { emit(MousePacket(kind: .leave, token: oldToken, fraction: fraction, endReason: reason.rawValue)) }
        if localBrowserField {
            localBrowserField = false
            if notify { advertise() }
        }
        if old != .local { onChange?() }
    }
    private func emit(_ packet: MousePacket, completion: ((Bool) -> Void)? = nil) {
        guard let peer, let send else { completion?(false); return }
        let session = token
        send(peer, packet) { [weak self] success in
            completion?(success)
            guard let self, !success, self.peer == peer, self.token == session else { return }
            self.endSession(notify: false, reason: .sendFailed)
        }
    }
    private func installTap() throws {
        guard tap == nil else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown, .keyUp, .flagsChanged]
        let gestureMask: CGEventMask = DockSwipeAdapter.available ? DockSwipeAdapter.eventMask : 0
        let mask = types.reduce(gestureMask) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                return Unmanaged<MouseSharing>.fromOpaque(context).takeUnretainedValue().handle(type, event: event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            throw ClipError.invalid(ui("Couldn’t start mouse input. Allow access, then restart NearClip."))
        }
        self.tap = tap
        runSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runSource, .commonModes); CGEvent.tapEnable(tap: tap, enable: true)
    }
    private func removeTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let runSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runSource, .commonModes) }
        tap = nil; runSource = nil
    }
    func handle(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout {
            if enabled { try? applyEnabled(false, reason: .tapTimeout) }
            return Unmanaged.passUnretained(event)
        }
        if type == .tapDisabledByUserInput {
            try? setEnabled(false, reason: .systemStop)
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.marker { return Unmanaged.passUnretained(event) }
        if type == .leftMouseDown || type == .leftMouseUp, token.map(presentingAppDrag) == true,
           event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) {
            // AppKit can emit its own drag events without our Quartz marker.
            return Unmanaged.passUnretained(event)
        }
        if type == .keyDown || type == .keyUp || type == .flagsChanged {
            if observeSecureInput() { return Unmanaged.passUnretained(event) }
            let action: KeyboardPacket.Action = type == .flagsChanged ? .modifiers : type == .keyDown ? .down : .up
            let blocked = localKey(action: action, keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)),
                                   flags: event.flags.rawValue, isRepeat: type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
            return blocked ? nil : Unmanaged.passUnretained(event)
        }
        if type.rawValue == 29 || type.rawValue == 30 {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastGestureObservation >= 5 {
                lastGestureObservation = now
                let nativeType = DockSwipeAdapter.nativeType(event)
                let hid = event.getIntegerValueField(CGEventField(rawValue: 110)!)
                let phase = event.getIntegerValueField(CGEventField(rawValue: 132)!)
                let axis = event.getIntegerValueField(CGEventField(rawValue: 123)!)
                logger.notice("gesture_observed type=\(nativeType, privacy: .public) hid=\(hid, privacy: .public) phase=\(phase, privacy: .public) axis=\(axis, privacy: .public) role=\(self.mode.rawValue, privacy: .public) supported=\(self.gesturesSupported, privacy: .public)")
            }
            if DockSwipeAdapter.nativeType(event) == 29, mode == .controlling, sentGesture != nil { return nil }
            if DockSwipeAdapter.nativeType(event) == 30, let packet = DockSwipeAdapter.read(event, token: token ?? UUID()) {
                if localGesture(packet) {
                    if let terminal = DockSwipeAdapter.localTermination(event, packet: packet) {
                        return Unmanaged.passUnretained(terminal)
                    }
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }
        }
        let flags = event.flags.rawValue & 0x1E0000 & ~sourceShortcutModifiers
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let needsButtonState = mode == .local || mode == .requesting
            let down = needsButtonState && (type != .mouseMoved || (0...2).contains {
                CGEventSource.buttonState(.combinedSessionState, button: CGMouseButton(rawValue: UInt32($0))!)
            })
            if mode == .local, type == .leftMouseDragged, supportsFileDrag, remoteEnabled, !secureInputBlocked, !remoteSecureInputBlocked,
               flags == 0, let candidate = ScreenGeometry.exit(at: event.location, deltaX: event.getDoubleValueField(.mouseEventDeltaX), side: side, displays: displays(), distance: 120), acceptsEdge(event.location, candidate) {
                onFileEdge?(event.location, side)
            }
            let blocked = localMove(point: event.location, dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY), flags: flags, buttonsDown: down)
            if blocked {
                if returningFile && mode == .controlling {
                    if onFileDragMove?(event.location) == true { return nil }
                    event.type = .mouseMoved
                    return Unmanaged.passUnretained(event)
                }
                if let anchor = fileDragAnchor, type == .leftMouseDragged {
                    // Move the remote pointer while keeping Finder over the source drop target.
                    event.location = anchor
                    return Unmanaged.passUnretained(event)
                }
                return nil
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            guard (0...2).contains(button) else { if active { endSession(reason: .localButton) }; return Unmanaged.passUnretained(event) }
            if type == .leftMouseUp, mode == .controlling, let anchor = fileDragAnchor { event.location = anchor }
            let down = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type)
            if localButton(action: down ? .down : .up, button: button, clicks: Int(event.getIntegerValueField(.mouseEventClickState)), flags: flags, at: event.location) { return nil }
        case .scrollWheel:
            observeSecureInput()
            if keyboardPausedForSecureInput && mode == .controlling { return nil }
            if returningFile { endSession(reason: .localScroll); return nil }
            if mode == .receiving { endSession(reason: .localScroll) }
            if mode == .controlling {
                flushMove(force: true)
                let x = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
                let y = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
                let phase = Int(event.getIntegerValueField(.scrollWheelEventScrollPhase))
                let momentum = Int(event.getIntegerValueField(.scrollWheelEventMomentumPhase))
                emit(MousePacket(kind: .input, token: token, action: .scroll, dx: max(-4096, min(4096, x)), dy: max(-4096, min(4096, y)), flags: flags,
                                 scrollPhase: [0, 1, 2, 4, 8, 128].contains(phase) ? phase : 0,
                                 momentumPhase: (0...3).contains(momentum) ? momentum : 0)); return nil
            }
        default: break
        }
        return Unmanaged.passUnretained(event)
    }
    private func post(_ packet: MousePacket, at point: CGPoint) {
        Self.makeEvent(packet, at: point, pressed: pressed, source: eventSource)?.post(tap: .cgSessionEventTap)
    }
    private func postKeyboard(_ packet: KeyboardPacket) {
        Self.makeKeyboardEvent(packet, source: eventSource)?.post(tap: .cgSessionEventTap)
    }
    static func makeKeyboardEvent(_ packet: KeyboardPacket, source: CGEventSource? = nil) -> CGEvent? {
        guard (try? packet.validate()) != nil else { return nil }
        let down = packet.action == .down || (packet.action == .modifiers && packet.flags & (KeyboardPacket.modifierMasks[packet.keyCode] ?? 0) != 0)
        guard let event = CGEvent(keyboardEventSource: source ?? CGEventSource(stateID: .privateState), virtualKey: CGKeyCode(packet.keyCode), keyDown: down) else { return nil }
        if packet.action == .modifiers { event.type = .flagsChanged }
        event.flags = CGEventFlags(rawValue: packet.flags)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: packet.isRepeat ? 1 : 0)
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        return event
    }
    // Creating an event has no system input effect; tests inspect this adapter without posting.
    static func makeEvent(_ packet: MousePacket, at point: CGPoint, pressed: Set<Int>, source: CGEventSource? = nil) -> CGEvent? {
        guard packet.kind == .input, packet.action != nil, (try? packet.validate()) != nil else { return nil }
        let event: CGEvent?
        let source = source ?? CGEventSource(stateID: .privateState)
        if packet.action == .scroll {
            event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(packet.dy), wheel2: Int32(packet.dx), wheel3: 0)
            if let phase = packet.scrollPhase { event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase)) }
            if let momentum = packet.momentumPhase { event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum)) }
        } else {
            let type: CGEventType
            if packet.action == .down { type = packet.button == 0 ? .leftMouseDown : (packet.button == 1 ? .rightMouseDown : .otherMouseDown) }
            else if packet.action == .up { type = packet.button == 0 ? .leftMouseUp : (packet.button == 1 ? .rightMouseUp : .otherMouseUp) }
            else { type = pressed.contains(0) ? .leftMouseDragged : (pressed.contains(1) ? .rightMouseDragged : (pressed.contains(2) ? .otherMouseDragged : .mouseMoved)) }
            let button = packet.action == .move ? (pressed.min() ?? 0) : packet.button
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: CGMouseButton(rawValue: UInt32(button))!)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(packet.clicks))
            event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(packet.dx)); event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(packet.dy))
        }
        event?.flags = CGEventFlags(rawValue: packet.flags)
        event?.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        return event
    }
}
