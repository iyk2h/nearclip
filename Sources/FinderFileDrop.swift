import AppKit
import OSLog
import ImageIO
import UniformTypeIdentifiers

// Finder can trigger a Files & Folders prompt even for metadata. Never wait for
// that prompt inside AppKit drag tracking or the shared mouse event tap.
final class DropAccess<Value> {
    private(set) var value: Value?
    private var finished = false
    private var completion: ((Value?) -> Void)?

    init(queue: DispatchQueue = .global(qos: .userInitiated), _ check: @escaping () -> Value?) {
        // Capturing self in the outer closure would keep a cancelled request
        // alive while the main queue starts delivering the result.
        queue.async { [weak self] in
            let result = check()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.value = result
                self.finished = true
                self.completion?(result)
                self.completion = nil
            }
        }
    }

    // One consumer, on main. The offer can arrive before or after access resolves.
    func whenReady(_ block: @escaping (Value?) -> Void) {
        if finished { block(value) }
        else { completion = block }
    }
}

// A source app may advertise image bytes without a file URL. Keep that copy
// alive until the transfer worker opens it, including after Finder ends the drag.
final class DragSourceFile {
    let url: URL
    private let temporary: Bool
    // Periodic draggingUpdated callbacks poll this one request. An expired drag
    // never starts a handoff when a late permission response arrives.
    private(set) lazy var sizeCheck: DropAccess<Int> = DropAccess { [url] in
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
        return values.fileSize
    }
    init?(from board: NSPasteboard) {
        guard board.pasteboardItems?.count == 1 else { return nil }
        if let file = FinderFileDrop.fileURL(from: board) { url = file; temporary = false; return }
        guard Self.hasImage(on: board), let type = board.availableType(from: [.png, .tiff]),
              let data = board.data(forType: type), !data.isEmpty, data.count <= FilePacket.maxPreviewSourceBytes else { return nil }
        let name = type == .png ? "Image.png" : "Image.tiff"
        guard let path = try? AppFileDrop.stage(name, in: FileManager.default.temporaryDirectory) else { return nil }
        do { try data.write(to: path, options: .withoutOverwriting) }
        catch { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()); return nil }
        url = path; temporary = true
    }
    static func hasImage(on board: NSPasteboard) -> Bool {
        guard let types = board.types, !types.contains(.fileURL),
              !types.contains(where: { ClipboardCodec.ignored.contains($0.rawValue) }) else { return false }
        return types.contains(.png) || types.contains(.tiff)
    }
    deinit { if temporary { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
}

final class FinderFileDrop: NSView {
    var enter: ((DragSourceFile, CGPoint) -> Bool)?
    var drop: ((URL) -> Bool)?
    var exit: ((_ ended: Bool) -> Void)?
    private var candidate: (sequence: Int, revision: Int, source: DragSourceFile?)?
    private var accepted = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }
    required init?(coder: NSCoder) { nil }

    static func fileURL(from pasteboard: NSPasteboard) -> URL? {
        guard let items = pasteboard.pasteboardItems, items.count == 1,
              let raw = items[0].string(forType: .fileURL), let url = URL(string: raw),
              url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/"), FilePacket.safeName(url.lastPathComponent) else { return nil }
        return url
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        candidate = nil; accepted = false
        return draggingUpdated(sender)
    }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Finder parks the drag here while the pointer moves on the other Mac.
        sender.resetSpringLoading()
        guard sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        let board = sender.draggingPasteboard
        if candidate?.source == nil || candidate?.sequence != sender.draggingSequenceNumber || candidate?.revision != board.changeCount {
            guard !accepted else { return [] }
            let source = DragSourceFile(from: board)
            candidate = (sender.draggingSequenceNumber, board.changeCount, source)
        }
        if !accepted, let source = candidate?.source, let window, let screen = window.screen,
           let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            let location = window.convertPoint(toScreen: sender.draggingLocation)
            let bounds = CGDisplayBounds(display)
            let point = CGPoint(x: bounds.minX + (location.x - screen.frame.minX) * bounds.width / screen.frame.width,
                                y: bounds.minY + (screen.frame.maxY - location.y) * bounds.height / screen.frame.height)
            accepted = enter?(source, point) == true
        }
        return accepted ? .copy : []
    }
    func finishPickup(id: UUID, url: URL) -> Bool {
        guard accepted, candidate?.source?.url == url, CGPreflightPostEventAccess(),
              CGEventSource.buttonState(.combinedSessionState, button: .left), let window, window.isVisible,
              NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber,
              let point = CGEvent(source: nil)?.location,
              let up = MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .up), at: point, pressed: []) else { return false }
        // Finish the Finder session without changing the hardware button stream we track.
        up.post(tap: .cgSessionEventTap)
        return true
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        accepted && candidate?.sequence == sender.draggingSequenceNumber &&
        candidate?.revision == sender.draggingPasteboard.changeCount && sender.draggingSourceOperationMask.contains(.copy)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard prepareForDragOperation(sender), let source = candidate?.source else { return false }
        if sender.draggingPasteboard.types?.contains(.fileURL) == true,
           Self.fileURL(from: sender.draggingPasteboard) != source.url { return false }
        candidate = nil; accepted = false
        return drop?(source.url) == true
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { candidate = nil; accepted = false; exit?(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { candidate = nil; accepted = false; exit?(true) }
}

final class FileEdgePanel: NSPanel {
    let target = FinderFileDrop(frame: NSRect(x: 0, y: 0, width: ScreenGeometry.fileEdgeWidth, height: 64))
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: target.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = false
        hidesOnDeactivate = false; level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // WindowServer needs a nonzero surface at the edge to route Finder's native drag.
        backgroundColor = NSColor.black.withAlphaComponent(1.0 / 255.0)
        contentView = target
    }

    private var dismissTimer: Timer?
    func dismissWhenDragEnds(remoteButtonDown: @escaping () -> Bool = { false }) {
        guard dismissTimer == nil else { return }
        var releasedOnPreviousTick = false
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let released = NSEvent.pressedMouseButtons & 1 == 0 && !remoteButtonDown()
            if !self.isVisible || (released && releasedOnPreviousTick) {
                if self.isVisible { self.target.exit?(true); self.orderOut(nil) }
                timer.invalidate(); self.dismissTimer = nil
            }
            releasedOnPreviousTick = released
        }
        dismissTimer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    func present(at point: CGPoint, side: ScreenSide) {
        guard !isVisible, let screen = NSScreen.screens.first(where: { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayBounds(id).insetBy(dx: -1, dy: -1).contains(point)
        }) else { return }
        let x = side == .left ? screen.frame.minX : screen.frame.maxX - frame.width
        setFrame(NSRect(x: x, y: screen.frame.minY, width: frame.width, height: screen.frame.height), display: false)
        orderFrontRegardless()
    }
}

// Finder exposes ordinary folder icons through AXURL and folder windows through AXDocument.
// A virtual Finder location (for example Recents) falls back to the normal save panel.
func finderFolder(at point: CGPoint, isFinder: inout Bool) -> URL? {
    isFinder = false
    var element: AXUIElement?
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.15)
    guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
          let element else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success,
          NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" else { return nil }
    isFinder = true
    func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success ? result : nil
    }
    func directory(_ value: CFTypeRef?) -> URL? {
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        // Validate the captured URL with O_DIRECTORY on the access worker.
        guard let url, url.isFileURL else { return nil }
        return url
    }
    AXUIElementSetMessagingTimeout(element, 0.15)
    var current = element
    var overItem = false
    for _ in 0..<8 {
        let role = attribute(current, kAXRoleAttribute) as? String
        if let value = attribute(current, kAXURLAttribute) { return directory(value) }
        if [kAXRowRole, kAXCellRole, kAXImageRole, kAXButtonRole, kAXStaticTextRole, kAXTextFieldRole].contains(role ?? "") { overItem = true }
        if let document = attribute(current, kAXDocumentAttribute) { return overItem ? nil : directory(document) }
        if role == kAXApplicationRole { break }
        guard let parent = attribute(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
        current = parent as! AXUIElement
    }
    guard !overItem else { return nil }
    if let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
       !windows.contains(where: { info in
           guard info[kCGWindowLayer as String] as? Int == 0,
                 let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                 let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
           return rect.contains(point)
       }) {
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
    }
    return nil
}

final class DraggedFileBadge: NSPanel {
    private let label = NSTextField(labelWithString: "")
    private let pill = NSVisualEffectView()
    private let thumbnail = NSImageView()
    private(set) var preview: NSImage?
    private var pointer: CGPoint?
    private var fallback: DispatchWorkItem?

    func setThumbnail(_ image: NSImage?) {
        preview = image
        thumbnail.image = image
        fallback?.cancel(); fallback = nil
        layoutBadge()
        if let point = pointer {
            if image == nil { pointer = nil; orderOut(nil) }
            show(label.stringValue, at: point)
        }
    }
    func hide() {
        fallback?.cancel(); fallback = nil; pointer = nil
        orderOut(nil)
    }
    func dismiss() {
        hide()
        preview = nil; thumbnail.image = nil; label.stringValue = ""
    }
    private func layoutBadge() {
        let isImage = thumbnail.image != nil
        label.isHidden = isImage
        pill.isHidden = isImage
        if let image = thumbnail.image {
            backgroundColor = .clear
            hasShadow = true
            let size = Self.previewSize(image)
            setContentSize(size)
            thumbnail.frame = NSRect(origin: .zero, size: size)
        } else {
            backgroundColor = .clear
            hasShadow = true
            let width = min(240, max(64, label.intrinsicContentSize.width + 18))
            setContentSize(NSSize(width: width, height: 24))
            pill.frame = NSRect(x: 0, y: 0, width: width, height: 24)
            label.frame = NSRect(x: 9, y: 3, width: width - 18, height: 18)
        }
    }
    static func previewSize(_ image: NSImage) -> NSSize {
        let scale = 52 / max(1, max(image.size.width, image.size.height))
        return NSSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 150, height: 24), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        ignoresMouseEvents = true; hidesOnDeactivate = false; level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false; hasShadow = true; thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.wantsLayer = true; thumbnail.layer?.cornerRadius = 6; thumbnail.layer?.masksToBounds = true
        pill.material = .hudWindow; pill.blendingMode = .behindWindow; pill.state = .active
        pill.wantsLayer = true; pill.layer?.cornerRadius = 7; pill.layer?.masksToBounds = true
        pill.layer?.borderWidth = 1; pill.layer?.borderColor = NSColor.separatorColor.cgColor
        label.lineBreakMode = .byTruncatingMiddle; label.maximumNumberOfLines = 1
        contentView?.addSubview(pill)
        contentView?.addSubview(thumbnail); contentView?.addSubview(label)
    }
    func show(_ name: String, at point: CGPoint) {
        guard let primary = NSScreen.screens.first else { return }
        let changed = label.stringValue != name
        let first = pointer == nil || changed
        pointer = point
        if changed { label.stringValue = name }
        if first, thumbnail.image == nil, let type = UTType(filenameExtension: (name as NSString).pathExtension), type.conforms(to: .image) {
            // Show pixels as soon as they arrive. Older peers and large files still get a file icon.
            let item = DispatchWorkItem { [weak self] in
                guard let self, let point = self.pointer, self.label.stringValue == name, self.preview == nil else { return }
                self.fallback = nil
                self.thumbnail.image = NSWorkspace.shared.icon(for: type)
                self.show(name, at: point)
            }
            fallback = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
        }
        if fallback != nil { return }
        if !isVisible || changed { layoutBadge() }
        let appKitY = primary.frame.maxY - point.y
        let targetScreen = NSScreen.screens.first(where: { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayBounds(id).insetBy(dx: -1, dy: -1).contains(point)
        }) ?? primary
        let bounds = targetScreen.visibleFrame
        let rawX = point.x + 12
        let rawY = appKitY - frame.height - 8
        let clampedX = max(bounds.minX + 8, min(rawX, bounds.maxX - frame.width - 8))
        let clampedY = max(bounds.minY + 8, min(rawY, bounds.maxY - frame.height - 8))
        setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
        if !isVisible { orderFrontRegardless() }
    }
}

// The hover advertises a reserved local URL. The verified file appears at release. Some apps read it
// later (for example, when a draft is sent), so keep it in the user's caches.
private final class FileDragSourceView: NSView {
    var begin: ((NSEvent) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) == MouseSharing.marker else { return }
        let start = begin; begin = nil; start?(event)
    }
}

final class AppFileDrop: NSObject, NSDraggingSource {
    let id: UUID
    let name: String
    let date = Date()
    private var point: CGPoint
    private let logger = Logger(subsystem: "dev.nearclip.mac", category: "input")
    private let target: AXUIElement?
    private let windowNumber: Int
    private let targetPID: pid_t
    private let capturedAt = ProcessInfo.processInfo.systemUptime
    private var panel: NSPanel?
    private var session: NSDraggingSession?
    private var heldPoint: CGPoint?
    private var postedDown = false
    private var aborting = false
    private var releaseElement: AXUIElement?
    private var releasePoint: CGPoint?
    private(set) var pinnedTarget: AppFileDrop?
    private(set) var releasedVerifiedFile = false
    private var targetReturnedOperation = false
    func outcome(accepted: Bool, verifiedFile: Bool) -> DropReceipt.Outcome {
        guard targetReturnedOperation, verifiedFile else { return .unconfirmed }
        return accepted ? .appAccepted : .appDeclined
    }
    var didBegin: (() -> Void)?
    var isDragging: Bool { session != nil }
    private var authorized: (() -> Bool)?
    private var completion: ((Bool) -> Void)?
    private(set) var destination: URL?

    private static func hit(_ point: CGPoint) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var item: AXUIElement?
        return AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &item) == .success ? item : nil
    }
    private func appKitPoint(_ location: CGPoint) -> CGPoint {
        CGPoint(x: location.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - location.y)
    }
    private func originalWindow(at location: CGPoint) -> Bool {
        NSWindow.windowNumber(at: appKitPoint(location), belowWindowWithWindowNumber: 0) == windowNumber
    }
    private static func owner(of element: AXUIElement?) -> pid_t? {
        var pid: pid_t = 0
        guard let element, AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }
    private static func acceptsAppDrop(_ pid: pid_t) -> Bool {
        guard pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.activationPolicy == .regular && app.bundleIdentifier != "com.apple.finder"
    }
    func canReleaseHeld(at location: CGPoint) -> Bool {
        guard isDragging, let cursor = CGEvent(source: nil)?.location,
              hypot(cursor.x - location.x, cursor.y - location.y) <= 8 else { return false }
        // The system drag image can cover the window being hit-tested during an active drag.
        if let pid = Self.owner(of: Self.hit(location)) { return Self.acceptsAppDrop(pid) }
        return originalWindow(at: location)
    }
    func pinRelease(at location: CGPoint) -> Bool {
        guard canReleaseHeld(at: location) else { return false }
        releaseElement = Self.hit(location)
        releasePoint = location
        pinnedTarget = AppFileDrop(id: id, name: name, point: location)
        return true
    }
    func releaseWhenVerified() -> Bool {
        guard let point = releasePoint, authorized?() == true else {
            logger.notice("file_drop_release_expired id=\(self.id.uuidString, privacy: .public)"); return false
        }
        guard canReleaseHeld(at: point) else {
            logger.notice("file_drop_release_target_unavailable id=\(self.id.uuidString, privacy: .public)"); return false
        }
        if let releaseElement {
            let current = Self.hit(point)
            // Web views replace the hovered child when they display their attachment area.
            // During a native drag, bind that replacement to the window and content
            // process under the physical release, including out-of-process web views.
            let sameElement = current.map { CFEqual($0, releaseElement) } == true
            guard pinnedTarget?.originalWindow(at: point) != false,
                  sameElement || pinnedTarget?.matchesRebuiltComposer(current, at: point) == true else {
                logger.notice("file_drop_release_element_changed id=\(self.id.uuidString, privacy: .public)"); return false
            }
        } else if !originalWindow(at: point) {
            logger.notice("file_drop_release_window_changed id=\(self.id.uuidString, privacy: .public)"); return false
        }
        releasedVerifiedFile = true
        releaseHeld(at: point)
        return true
    }
    init?(id: UUID, name: String, point: CGPoint, expectedPID: pid_t? = nil) {
        guard FilePacket.safeName(name), let primary = NSScreen.screens.first else { return nil }
        let number = NSWindow.windowNumber(at: CGPoint(x: point.x, y: primary.frame.maxY - point.y), belowWindowWithWindowNumber: 0)
        guard number > 0 else { return nil }
        let target = Self.hit(point)
        let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]])?.first
        guard let pid = (info?[kCGWindowOwnerPID as String] as? pid_t) ?? Self.owner(of: target),
              expectedPID == nil || expectedPID == pid, Self.acceptsAppDrop(pid) else { return nil }
        self.id = id; self.name = name; self.point = point; self.target = target; windowNumber = number; targetPID = pid
    }

    static func stage(_ name: String, in base: URL) throws -> URL {
        guard FilePacket.safeName(name) else { throw ClipError.invalid(ui("Choose a valid filename.")) }
        let folder = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder.appendingPathComponent(name)
    }
    static func cacheURL(for name: String) throws -> URL {
        let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return try stage(name, in: base.appendingPathComponent("dev.nearclip.mac/Drops", isDirectory: true))
    }
    static func pruneExpiredDropCache(olderThan age: TimeInterval = 24 * 3600, keeping activeIDs: Set<UUID> = []) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let base = try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false) else { return }
            let root = base.appendingPathComponent("dev.nearclip.mac/Drops", isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
            let cutoff = Date().addingTimeInterval(-age)
            for item in items {
                if let id = UUID(uuidString: item.lastPathComponent), activeIDs.contains(id) { continue }
                let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if modified < cutoff { try? fm.removeItem(at: item) }
            }
        }
    }
    static func clearAllDropCache() {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let base = try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false) else { return }
            let root = base.appendingPathComponent("dev.nearclip.mac/Drops", isDirectory: true)
            try? fm.removeItem(at: root)
        }
    }
    func stage() throws -> URL {
        let url = try Self.cacheURL(for: name)
        destination = url
        return url
    }
    deinit {
        // Remove empty directories left by interrupted transfers. Retain completed files.
        if let destination { _ = rmdir(destination.deletingLastPathComponent().path) }
    }
    private func matchesRebuiltComposer(_ element: AXUIElement?, at location: CGPoint) -> Bool {
        guard ProcessInfo.processInfo.systemUptime - capturedAt <= 2.5,
              let cursor = CGEvent(source: nil)?.location, hypot(cursor.x - point.x, cursor.y - point.y) < 4,
              originalWindow(at: cursor), originalWindow(at: location),
              let priorOwner = Self.owner(of: target), Self.owner(of: element) == priorOwner else { return false }
        return true
    }
    private func deliveryPoint() -> CGPoint? {
        guard let cursor = CGEvent(source: nil)?.location, originalWindow(at: point), originalWindow(at: cursor) else {
            logger.notice("file_drop_window_changed"); return nil
        }
        let distance = hypot(cursor.x - point.x, cursor.y - point.y)
        guard distance <= 32 else { logger.notice("file_drop_cursor_moved"); return nil }
        let current = Self.hit(cursor)
        if let target, let current, CFEqual(target, current) { return cursor }
        if target == nil && distance < 5 { return point }
        // A composer may rebuild under the button-up. Honor that release only at its original spot.
        if distance < 4, ProcessInfo.processInfo.systemUptime - capturedAt <= 0.5,
           Self.owner(of: current) == targetPID { return point }
        logger.notice("file_drop_element_changed")
        return nil
    }
    func deliver(file: URL? = nil, preview: NSImage? = nil, returningDrag: Bool = false, authorized: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        guard let destination = file ?? destination, destination.lastPathComponent == name else {
            logger.notice("file_drop_file_unavailable"); completion(false); return
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        func start() {
            guard !aborting, authorized() else { logger.notice("file_drop_authorization_ended"); completion(false); return }
            guard CGPreflightPostEventAccess() else { logger.notice("file_drop_permission_missing"); completion(false); return }
            // A synthetic button-up may still be queued after AppKit ends the hover.
            // Never wait for a user's held button or start over a different target.
            let buttons = NSEvent.pressedMouseButtons
            if preview == nil, buttons == 1, !CGEventSource.buttonState(.hidSystemState, button: .left),
               ProcessInfo.processInfo.systemUptime < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016, execute: start)
                return
            }
            guard buttons == 0 || (returningDrag && preview != nil && buttons == 1) else {
                logger.notice("file_drop_button_busy"); completion(false); return
            }
            beginDelivery(destination, preview: preview, returningDrag: returningDrag, authorized: authorized, completion: completion)
        }
        start()
    }
    private func beginDelivery(_ destination: URL, preview: NSImage?, returningDrag: Bool, authorized: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        self.authorized = authorized
        func buttonsReady() -> Bool {
            let buttons = NSEvent.pressedMouseButtons
            return buttons == 0 || (returningDrag && preview != nil && buttons == 1)
        }
        guard let cursor = deliveryPoint() else {
            logger.notice("file_drop_target_changed"); completion(false); return
        }
        point = cursor
        heldPoint = preview == nil ? nil : cursor
        let origin = appKitPoint(cursor)
        let frame = NSRect(x: origin.x - 5, y: origin.y - 5, width: 10, height: 10)
        let panel = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.05); panel.hasShadow = false
        panel.level = .popUpMenu; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = FileDragSourceView(frame: NSRect(origin: .zero, size: frame.size))
        self.panel = panel; self.completion = completion
        view.begin = { [weak self, weak view] event in
            guard let self, let view else { return }
            let item = NSDraggingItem(pasteboardWriter: destination as NSURL)
            if let preview {
                let size = DraggedFileBadge.previewSize(preview)
                item.setDraggingFrame(NSRect(x: 13, y: -size.height, width: size.width, height: size.height), contents: preview)
            } else {
                item.setDraggingFrame(view.bounds, contents: NSImage(size: view.bounds.size))
            }
            self.session = view.beginDraggingSession(with: [item], event: event, source: self)
            self.session?.animatesToStartingPositionsOnCancelOrFail = false
        }
        panel.contentView = view; panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
            guard view.begin != nil else { return }
            guard authorized(), buttonsReady(), let cursor = CGEvent(source: nil)?.location, hypot(cursor.x - point.x, cursor.y - point.y) < 5,
                  NSWindow.windowNumber(at: appKitPoint(point), belowWindowWithWindowNumber: 0) == panel.windowNumber,
                  NSWindow.windowNumber(at: appKitPoint(point), belowWindowWithWindowNumber: panel.windowNumber) == windowNumber else {
                logger.notice("file_drop_source_changed")
                self.abort(); return
            }
            postedDown = true
            MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .down, button: 0), at: point, pressed: [])?.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in
            guard view.begin != nil else { return }
            self.abort()
        }
    }
    func moveHeld(to location: CGPoint) {
        heldPoint = location
        if isDragging {
            MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .move), at: location, pressed: [0])?.post(tap: .cghidEventTap)
        }
    }
    func releaseHeld(at location: CGPoint) {
        guard isDragging, heldPoint != nil else { return }
        moveHeld(to: location)
        postUp(at: location)
    }
    private func postUp(at location: CGPoint) {
        guard postedDown else { return }
        postedDown = false
        MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .up, button: 0), at: location, pressed: [])?.post(tap: .cghidEventTap)
    }
    func abort() {
        guard !aborting else { return }
        aborting = true
        (panel?.contentView as? FileDragSourceView)?.begin = nil
        authorized = nil
        if isDragging && postedDown {
            for action in [KeyboardPacket.Action.down, .up] {
                MouseSharing.makeKeyboardEvent(KeyboardPacket(token: id, action: action, keyCode: 53))?.post(tap: .cghidEventTap)
            }
        }
        postUp(at: CGEvent(source: nil)?.location ?? point)
        panel?.orderOut(nil)
        if isDragging {
            // endedAt owns the actual result. Starting a replacement drag before it
            // arrives races the old mouse-up and can also attach the same file twice.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [self] in
                guard isDragging, let finished = completion else { return }
                logger.notice("file_drop_end_unconfirmed")
                completion = nil; finished(false)
            }
            return
        }
        let finished = completion; completion = nil
        finished?(false)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        authorized?() == true ? .copy : []
    }
    private func stillOverTarget() -> Bool {
        guard authorized?() == true, let cursor = CGEvent(source: nil)?.location else { return false }
        return hypot(cursor.x - point.x, cursor.y - point.y) <= 8 && originalWindow(at: cursor) && originalWindow(at: point)
    }
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        self.session = session
        panel?.orderOut(nil)
        if let heldPoint {
            didBegin?()
            moveHeld(to: heldPoint)
        } else {
            MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .move), at: point, pressed: [0])?.post(tap: .cghidEventTap)
        }
        // Web drop zones negotiate acceptance on dragover, after their first dragenter.
        for (delay, offset) in [(0.035, 2.0), (0.085, 0.0)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
                let hover = CGPoint(x: point.x + offset, y: point.y)
                guard self.session === session, postedDown, heldPoint == nil || heldPoint == point, stillOverTarget(), originalWindow(at: hover) else { return }
                MouseSharing.makeEvent(MousePacket(kind: .input, token: id, action: .move), at: hover, pressed: [0])?.post(tap: .cghidEventTap)
            }
        }
        guard heldPoint == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [self] in
            guard self.session === session else { return }
            // Apps may replace the hovered element with a drop zone on draggingEntered.
            if stillOverTarget() {
                postUp(at: point)
            } else {
                logger.notice("file_drop_target_changed_during_drag")
                for action in [KeyboardPacket.Action.down, .up] {
                    MouseSharing.makeKeyboardEvent(KeyboardPacket(token: id, action: action, keyCode: 53))?.post(tap: .cghidEventTap)
                }
                postUp(at: point)
            }
        }
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        targetReturnedOperation = true
        postedDown = false; self.session = nil; panel?.orderOut(nil); panel = nil
        let finished = completion; completion = nil; authorized = nil
        if !operation.contains(.copy) { logger.notice("file_drop_not_accepted") }
        finished?(operation.contains(.copy))
    }
}

// The private copy is disposable until the user releases the drag over an app.
final class PreparedDragFile {
    let transferURL: URL
    let usesFileTransfer: Bool
    private(set) var releasedAt: Date?
    let id: UUID
    let url: URL
    var nextHoverCheck: TimeInterval = 0
    var verified = false
    var released = false
    private var retained = false

    convenience init(offer: FilePacket) throws {
        guard offer.kind == .offer, let name = offer.name, FilePacket.canPrepareImage(name: name, size: offer.size) else {
            throw ClipError.invalid(ui("Invalid file message."))
        }
        try self.init(name: name, id: offer.id, usesFileTransfer: false)
    }
    static func stagedFileType(_ name: String) -> UTType? {
        guard FilePacket.safeName(name),
              let type = UTType(filenameExtension: (name as NSString).pathExtension),
              type.conforms(to: .movie) || type == .zip else { return nil }
        return type
    }
    convenience init?(fileNamed name: String, id: UUID) {
        guard Self.stagedFileType(name) != nil else { return nil }
        try? self.init(name: name, id: id, usesFileTransfer: true)
    }
    private init(name: String, id: UUID, usesFileTransfer: Bool) throws {
        let destination = try AppFileDrop.cacheURL(for: name)
        let folder = destination.deletingLastPathComponent()
        let incoming = folder.appendingPathComponent(".incoming", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data().write(to: destination, options: .withoutOverwriting)
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
        transferURL = incoming.appendingPathComponent(name)
        self.usesFileTransfer = usesFileTransfer
        self.id = id; url = destination
    }
    func commitReceivedFile(_ received: URL) throws {
        guard released, !verified, received == transferURL, releasedAt == nil,
              rename(received.path, url.path) == 0 else { throw ClipError.invalid(ui("Couldn’t save the file safely here. Choose another folder.")) }
        _ = rmdir(received.deletingLastPathComponent().path)
        verified = true
    }
    func releaseForTransfer(now: Date = Date()) {
        guard usesFileTransfer, !released else { return }
        released = true; releasedAt = now
    }
    func consumeTransferOffer(_ offer: FilePacket, now: Date = Date()) -> Bool {
        guard let date = releasedAt, (0..<5).contains(now.timeIntervalSince(date)),
              offer.kind == .offer, offer.id == id, offer.name == url.lastPathComponent,
              (try? offer.validate()) != nil else { return false }
        releasedAt = nil
        return true
    }
    func take() -> URL? {
        guard released, verified, !retained else { return nil }
        retained = true; return url
    }
    deinit {
        if !retained { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }
    static func encodePreview(_ image: CGImage) -> Data? {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              png.count <= FilePacket.maxPreviewBytes else { return nil }
        return png
    }
    static func thumbnail(url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(from: source, isPreview: false)
    }
    static func thumbnail(_ data: Data, isPreview: Bool = false) -> CGImage? {
        if isPreview, data.count > FilePacket.maxPreviewBytes || !ClipboardCodec.completePNG(data) { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source, isPreview: isPreview)
    }
    private static func thumbnail(from source: CGImageSource, isPreview: Bool) -> CGImage? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int,
              (1...16000).contains(w), (1...16000).contains(h), w * h <= 40_000_000,
              !isPreview || (w <= 64 && h <= 64 && CGImageSourceGetCount(source) == 1) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary)
    }
}
