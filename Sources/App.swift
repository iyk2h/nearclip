import AppKit
import Darwin
import OSLog
import ServiceManagement

final class WindowBackground: NSView {
    override func draw(_ dirtyRect: NSRect) { NSColor.windowBackgroundColor.setFill(); dirtyRect.fill() }
}

final class DeviceList: NSStackView { override var isFlipped: Bool { true } }

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPathControlDelegate {
    private let files = FileTransfer()
    private let dragImages = FileTransfer()
    private var preparingImageID: UUID?
    private var heldDrop: AppFileDrop?
    private var preparedDrop: PreparedDragFile?
    private var mouse: MouseSharing!
    private let edgeIndicator = ControlEdgeIndicator()
    private lazy var fileEdge = FileEdgePanel()
    private lazy var fileBadge = DraggedFileBadge()
    private var draggingFile: (source: DragSourceFile, connection: UUID)?
    private var showingFileEdge = false
    private var fileDestination: (id: UUID, name: String, folder: URL?, directory: DropAccess<ReceiveDirectory>?, date: Date)?
    private var approvedDropDirectory: ReceiveDirectory?
    private var pendingFolderAccess: DropAccess<ReceiveDirectory>?
    private var lastFileDropID: UUID?
    private let dropLog = Logger(subsystem: "dev.nearclip.mac", category: "drop")
    private var outgoingReceipts = PendingDropReceipts()
    private var incomingReceipts = PendingDropReceipts()
    private var folderDropID: UUID?
    private var appDrop: AppFileDrop?
    private var featurePeer: ConnectedPeer?
    private let peerVersionLabel = NSTextField(wrappingLabelWithString: "")
    private let healthLabel = NSTextField(wrappingLabelWithString: ui("Input latency appears after you connect."))
    private var inputHealth: InputHealth?
    private let updateChecker = UpdateChecker()
    private var updateTimer: Timer?
    private var updateAvailable = false
    private var openingUpdater = false
    private let updateLabel = NSTextField(wrappingLabelWithString: "")
    private var updateButton: NSButton!
    private var autoUpdateToggle: NSButton!
    private var idleInstallToggle: NSButton!
    private let idleInstaller = IdleUpdateInstaller()
    private var idleInstallTimer: Timer?
    private var idleGate = IdleUpdateGate(now: ProcessInfo.processInfo.systemUptime)
    private var idlePeerCount = 0
    private var automaticRestartRequested = false
    private var quitQuery: UUID?
    private var updateMenus: [NSMenuItem] = []
    private var fileButton: NSButton!
    private var fileCancel: NSButton!
    private var fileActions: NSView!
    private let retryFile = NSPathControl()
    private var revealButton: NSButton!
    private var mouseToggle: NSSwitch!
    private let inputTitle = NSTextField(labelWithString: ui("Mouse & Keyboard"))
    private let inputStatusDot = NSView()
    private let inputStatusLabel = NSTextField(labelWithString: ui("Off"))
    private var permissionActions: NSView!
    private var inlinePermissionActions: NSView!
    private var inlineNetworkSettings: NSButton!
    private var connectionNoticeRow: NSStackView!
    private var connectionHint = NSTextField(wrappingLabelWithString: "")
    private let phone = PhoneLink()
    private var phoneItem: NSMenuItem?
    private var unpairedAndroidButton: NSButton!
    private struct StoredPhoneShortcut: Codable { let chord: InputChord? }
    private static let phoneShortcutKey = "androidSwitchShortcut.v1"
    private static let defaultPhoneSwitchChord = InputChord(code: PhoneHotkey.default.code, flags: PhoneHotkey.default.flags)
    private let phoneShortcut = PhoneShortcut()
    private var phoneSwitchChord: InputChord? = AppDelegate.defaultPhoneSwitchChord
    private var phoneShortcutButton: NSButton!
    private var phoneShortcutsSummary: NSTextField!
    private var phoneOptions: NSStackView!
    private var phoneOptionsButton: NSButton!
    @objc private func togglePhoneOptions(_ sender: NSButton) {
        phoneOptions.isHidden.toggle()
        sender.title = phoneOptions.isHidden ? ui("Options ▸") : ui("Options ▾")
        updateWindowSize()
    }
    private let phoneHint = NSTextField(labelWithString:"")
    private let phoneSpeedValue = NSTextField(labelWithString:"")
    private var phoneControlRow: NSView!
    private func syncPhoneShortcut() {
        let conflict = phoneSwitchChord.map { c in ShortcutAction.allCases.contains { mouse.bindings[$0] == c } } ?? false
        let effective = conflict ? nil : phoneSwitchChord
        let hotkey = effective.map { PhoneHotkey(code: $0.code, flags: $0.flags, label: $0.label) }
        phone.switchChord = hotkey
        phoneShortcut.enable(phone.connected && hotkey != nil && !preview, chord: hotkey)
        let activeLabel = effective?.label
        phoneHint.stringValue = activeLabel.map { ui("%1$@ to switch", $0) } ?? ui("⌥Esc to return")
        phoneControlMenu?.title = ui("Control Android") + (activeLabel.map { "  " + $0 } ?? "")
        phoneShortcutsSummary?.stringValue = activeLabel.map {
            ui("⌘1 Home · ⌘2 Apps · ⌘3 Alerts · Esc/⌘[ Back · %1$@/⌥Esc Return", $0)
        } ?? ui("⌘1 Home · ⌘2 Apps · ⌘3 Alerts · Esc/⌘[ Back · ⌥Esc Return")
    }
    @objc private func setPhoneSpeed(_ sender: NSSlider) {
        let speed = PhoneMovement.clamp((sender.doubleValue * 20).rounded() / 20)
        phone.speed = speed
        phoneSpeedValue.stringValue = String(format:"%.2f×",speed)
        if !preview { UserDefaults.standard.set(speed,forKey:"androidPointerSpeed") }
    }
    private var phoneControlMenu: NSMenuItem?
    private var controllingPhone = false
    @objc private func controlAndroid() {
        guard phone.connected, !controllingPhone else { return }
        if !phone.control() { alert(ui("Return control to this Mac and finish any pending pairing or transfer, then try again.")) }
    }
    private func setPhoneControl(_ active: Bool) {
        guard controllingPhone != active else { return }
        controllingPhone = active
        if active { mouse.suspend(.phone) } else { mouse.resume(.phone) }
        for key in sessions.keys { standby(key) }
        updateStatusBarIcon()
        updateSharingUI()
    }
    private var androidButton: NSButton!
    private let androidCode = NSImageView()
    private var androidRow: NSStackView!
    private var previousQRSharing: NSWindow.SharingType?
    @objc private func connectPhone() {
        if phone.connected { phone.disconnectByUser(); return }
        if phone.running { phone.stop(); return }
        guard enabled, !mouse.active, !updateWorkInProgress else { alert(ui("Return control and resume sharing first.")); return }
        guard let address = preview ? "127.0.0.1" : Self.localLANIPv4Address() else { alert(ui("Connect this Mac to a local network first.")); return }
        let inline = access.isOpen && window.isVisible
        if inline { renewInvitation() }
        do { try phone.open(address:address, inline:inline) } catch { alert(error.localizedDescription) }
    }
    private let selectedIcon = NSImageView()
    private var addDeviceBtn: NSButton!
    private let arrangement = ScreenArrangementView(frame: .zero)
    private var swapScreens: NSButton!
    private let arrangementHint = NSTextField(wrappingLabelWithString: ui("Drag the screens to match your desk."))
    private let mouseHint = NSTextField(wrappingLabelWithString: ui("Turn on mouse sharing on both Macs."))
    private let gestureHint = NSTextField(wrappingLabelWithString: "")
    private static let fileHint = ui("With mouse sharing on, drag a file from Finder to the other Mac.")
    private let fileLabel = NSTextField(wrappingLabelWithString: AppDelegate.fileHint)
    private var progressDelay: Timer?
    private var pendingProgress: (text: String, value: Double?)?
    private var directDrop = false
    // Hold a released file's staging directory independently of the mouse session.
    private var releasedStage: PreparedDragFile?
    private var retryDestination: URL?
    private var idleIcon: NSImage?
    private var menuTransfer: NSMenuItem?
    private var progressPercent: Int?
    private var transferHint: NSPanel?
    private var announcedTransfer: UUID?
    private var transferTooltip: String?
    private func showTransferHint(_ message: String) {
        guard !headlessDiagnostics, let anchor = statusItem?.button?.window,
              let screen = anchor.screen else { return }
        transferHint?.orderOut(nil)
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.sizeToFit()
        let width = min(320, label.frame.width + 28)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 34),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.transient, .canJoinAllSpaces, .fullScreenAuxiliary]
        let backdrop = NSVisualEffectView(frame: panel.contentView!.bounds)
        backdrop.material = .popover
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 10
        backdrop.layer?.masksToBounds = true
        label.frame = NSRect(x: 14, y: 9, width: width - 28, height: 16)
        backdrop.addSubview(label)
        panel.contentView = backdrop
        let bounds = screen.visibleFrame
        panel.setFrameTopLeftPoint(NSPoint(x: max(bounds.minX + 8, min(anchor.frame.midX - width/2, bounds.maxX - width - 8)), y: bounds.maxY - 6))
        transferHint = panel
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self, weak panel] in
            guard let self, let panel, self.transferHint === panel else { return }
            panel.orderOut(nil)
            self.transferHint = nil
        }
    }
    private func menuProgress(_ value: Double?, status: String?) {
        guard let button = statusItem?.button else { return }
        let percent = value.map { min(99, max(0, Int($0 * 100))) }
        let title: String?
        if let percent {
            let size = files.transferSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            let summary = files.sending ? ui("Sending") : ui("Receiving")
            let detail = [summary, size].compactMap { $0 }.joined(separator: " ")
            title = detail + " · " + String(percent) + "%"
            if let id = files.activeID, announcedTransfer != id, (files.transferSize ?? 0) >= 16 * 1024 * 1024 {
                announcedTransfer = id
                showTransferHint(detail)
            }
        } else { title = status }
        menuTransfer?.title = title ?? ""
        menuTransfer?.isHidden = title == nil
        transferTooltip = title
        let tooltip = "NearClip · " + (title ?? menuStatus.title)
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        guard percent != progressPercent else { return }
        progressPercent = percent
        guard let percent else { updateStatusBarIcon(); return }
        let ring = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            let track = NSBezierPath(ovalIn: NSRect(x: 1.5, y: 1.5, width: 13, height: 13))
            track.lineWidth = 2
            NSColor.black.withAlphaComponent(0.25).setStroke()
            track.stroke()
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: 8, y: 8), radius: 6.5, startAngle: 90,
                          endAngle: 90 - 3.6 * CGFloat(max(1, percent)), clockwise: true)
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
            arc.stroke()
            return true
        }
        ring.isTemplate = true
        button.image = ring
        button.appearsDisabled = false
    }
    private let fileProgress = NSProgressIndicator()
    private var receivePanel: NSSavePanel?
    private var sendPanel: NSOpenPanel?
    private var receivedFile: URL?
    private var menuMouseStop: NSMenuItem!
    private var menuMouseToggle: NSMenuItem!
    private var menuScreenOrder: NSMenuItem!
    private var menuSwapScreens: NSMenuItem!
    private var statusItem: NSStatusItem!
    private var window: NSWindow!
    private var sync: ClipboardSync!
    private var transport: LocalTransport?
    private var sessions: [String: LocalTransport] = [:]
    private var recovery: DispatchWorkItem?
    private var recentGroups = [String]()
    private var selectionGraceUntil: TimeInterval = 0
    private var routingEdge = false

    private func scheduleReplacement() {
        guard !preview, sessions.count > 1, peers.isEmpty, enabled, !awaitingWake, !terminating,
              sessions.values.contains(where: { $0.peerCount == 1 }), recovery == nil else { return }
        let work = DispatchWorkItem { [weak self, lost = code] in
            guard let self else { return }
            self.recovery = nil
            guard self.code == lost, self.peers.isEmpty, self.enabled, !self.awaitingWake, !self.terminating,
                  self.sessions[lost]?.peerCount == 0, !self.controllingPhone else { return }
            if self.access.isOpen || self.switching || self.updateWorkInProgress {
                self.scheduleReplacement()
                return
            }
            guard let group = try? PairCode.group(lost),
                  let next = self.topology.replacement(for: group, recent: self.recentGroups),
                  let key = self.sessions.keys.first(where: { (try? PairCode.group($0)) == next.id }) else { return }
            self.routeInput(key)
        }
        recovery = work
        let grace = max(0.45, selectionGraceUntil - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + grace, execute: work)
    }
    private var computers: [String: SavedComputer] = [:]
    private var groupClipboard = false
    private var relayMenu: NSMenuItem?
    private var relayPair: (source: String, target: String, id: String)? {
        guard computers.count == 2,
              let pc = computers.first(where: { $0.value.windows == true })?.key,
              let mac = computers.keys.first(where: { $0 != pc }),
              let a = try? PairCode.group(mac), let b = try? PairCode.group(pc) else { return nil }
        return (mac, pc, a + "." + b)
    }
    private func refreshRelay() {
        guard let menu = relayMenu else { return }
        menu.isHidden = true
        guard let route = relayPair, let a = computers[route.source], let b = computers[route.target] else { return }
        menu.title = ui("Allow %1$@ to control %2$@ through this Mac", a.name, b.name)
        menu.representedObject = route.id
        menu.isHidden = false
        menu.state = UserDefaults.standard.string(forKey: "inputRelayPair") == route.id ? .on : .off
    }
    @objc private func toggleRelay(_ sender: NSMenuItem) {
        guard !preview, let route = relayPair, sender.representedObject as? String == route.id else { return }
        if sender.state == .on {
            UserDefaults.standard.removeObject(forKey: "inputRelayPair")
            if mouse.relaying { mouse.endSession() }
        } else {
            guard !mouse.active else { return }
            UserDefaults.standard.set(route.id, forKey: "inputRelayPair")
        }
        refreshRelay()
    }
    private func relaySender(_ side: ScreenSide) -> MouseSharing.RelaySend? {
        guard !controllingPhone, !preview, !switching, !awaitingWake, !terminating, !access.isOpen, !updateWorkInProgress,
              let route = relayPair, code == route.source, hasConsent(code), hasConsent(route.target),
              UserDefaults.standard.string(forKey: "inputRelayPair") == route.id,
              sideFor(route.target) == side, let session = sessions[route.target], !session.selected,
              session.availability?.enabled == true, session.availability?.keyboardEnabled == true,
              let pc = session.currentPeers.first, pc.inputReady, pc.features.contains("windows-keys-v1"),
              pc.device == computers[route.target]?.device else { return nil }
        return { [weak session] packet, done in
            guard let session else { done(false); return }
            session.relayInput(packet, connection: pc.connection, completion: done)
        }
    }
    private var recentCopies: [UUID] = []
    private var extraDevices = DeviceList()
    private var deviceRows: [String] = []
    private var mappingLabel = NSTextField(labelWithString: "")
    private var mappingPicker = NSPopUpButton()
    private var pairInput = false
    private var incomingMap: Int {
        mouse?.relaying == true ? 0 : ModifierMap.index(computers[code]?.mapping, windows: computers[code]?.windows == true)
    }
    private func mappingTitles(_ windows: Bool) -> [String] {
        let labels = windows ? "Win · Alt · Ctrl" : "⌘ · ⌥ · ⌃"
        let symbols = [55:"⌘",58:"⌥",59:"⌃"]
        let items = [ui("Automatic") + (windows ? "  (Ctrl → ⌘)" : "  (⌘ → ⌘)")] + ModifierMap.choices.map { keys in
            labels + "   →   " + keys.map { symbols[$0]! }.joined(separator:" · ")
        }
        return items
    }
    private func mappingButton(_ group: String? = nil) -> NSButton {
        let gear = button("", action: #selector(openMapping(_:)))
        gear.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: ui("Keyboard mapping"))
        gear.isBordered = false
        gear.identifier = group.map { NSUserInterfaceItemIdentifier($0) }
        gear.toolTip = ui("Keyboard mapping")
        return gear
    }
    @objc private func openMapping(_ sender: NSButton) {
        guard let group = sender.identifier?.rawValue ?? (try? PairCode.group(code)),
              let key = computers.keys.first(where: { (try? PairCode.group($0)) == group }),
              let profile = computers[key] else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: ui("Keyboard mapping") + " · " + profile.name, action: nil, keyEquivalent: "").isEnabled = false
        for (index, title) in mappingTitles(profile.windows == true).enumerated() {
            let choice = menu.addItem(withTitle: title, action: #selector(setMapping(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = group
            choice.tag = index
            choice.state = index == (profile.mapping ?? -1) + 1 ? .on : .off
            choice.isEnabled = mouse?.active != true && !switching
        }
        menu.popUp(positioning: nil, at: .zero, in: sender)
    }
    @objc private func setMapping(_ sender: NSMenuItem) {
        guard mouse?.active != true, !switching, let group = sender.representedObject as? String,
              let key = computers.keys.first(where: { (try? PairCode.group($0)) == group }),
              (0...ModifierMap.choices.count).contains(sender.tag) else { return }
        computers[key]?.mapping = sender.tag == 0 ? nil : sender.tag - 1
        storeProfile(key)
        refreshMapping()
    }
    private func refreshMapping() {
        let windows = computers[code]?.windows == true
        mappingLabel.stringValue = ui("Keyboard mapping") + " · " + (pairedName ?? ui("Offline"))
        mappingLabel.lineBreakMode = .byTruncatingTail
        let items = mappingTitles(windows)
        if mappingPicker.itemTitles != items { mappingPicker.removeAllItems(); mappingPicker.addItems(withTitles: items) }
        mappingPicker.selectItem(at: computers[code]?.mapping == nil ? 0 : incomingMap+1)
        mappingPicker.isEnabled = computers[code] != nil && mouse?.active != true
    }
    @objc private func changeMapping() {
        guard !mouse.active, computers[code] != nil else { refreshMapping(); return }
        let index = mappingPicker.indexOfSelectedItem - 1
        computers[code]?.mapping = ModifierMap.choices.indices.contains(index) ? index : nil
        storeProfile(code); refreshMapping()
    }
    private func remember(_ id: UUID) -> Bool {
        if recentCopies.contains(id) { return false }
        if recentCopies.count >= 256 { recentCopies.removeFirst() }
        recentCopies.append(id); return true
    }
    private func distribute(_ clip: ClipMessage) {
        guard enabled else { return }
        if clip.stamp.device == device { guard remember(clip.id) else { return } }
        else if !groupClipboard { return }
        let outgoing = ClipMessage(id: clip.id, stamp: ClipStamp(counter: clip.stamp.counter, device: device), payload: clip.payload)
        for session in sessions.values where session.peerCount == 1 && (groupClipboard || session.selected)
            && session.currentPeers.first?.device != clip.stamp.device { session.send(outgoing) }
    }
    @objc private func toggleGroup(_ button: NSButton) {
        groupClipboard = button.state == .on
        if !preview { UserDefaults.standard.set(groupClipboard, forKey: "groupClipboard") }
        for session in sessions.values {
            session.groupClipboard = groupClipboard
            if !groupClipboard && !session.selected { session.cancelClipboard() }
        }
        sync?.connected = groupClipboard ? sessions.values.contains { $0.peerCount > 0 } : !peers.isEmpty
    }
    private func hasConsent(_ key: String) -> Bool {
        guard enabled, let profile = computers[key], let id = profile.device, let data = profile.consent,
              let consent = try? JSONDecoder().decode(InputConsent.self, from: data) else { return false }
        return consent.peer(for: key) == id
    }
    private func standby(_ key: String) {
        guard let session = sessions[key], !session.selected else { return }
        let allowed = !controllingPhone && hasConsent(key) && !awaitingWake && !terminating
        session.advertiseStandby(MousePacket(kind: .availability, enabled: allowed, keyboardEnabled: allowed))
    }
    private func routeInput(_ key: String) {
        guard !controllingPhone, key != code, !switching, !preview, !awaitingWake, !terminating, !access.isOpen,
              !updateWorkInProgress, hasConsent(key), let session = sessions[key],
              session.currentPeers.first?.inputReady == true, session.availability?.enabled == true else { return }
        selectComputer(key)
        mouse.prepareForDeviceHandoff()
    }
    private var topology: DeviceTopology {
        let nodes: [DeviceTopology.Node] = computers.compactMap { key, profile in
            guard let id = try? PairCode.group(key) else { return nil }
            let session = sessions[key]
            return .init(id:id, name:profile.name, platform:profile.windows == true ? .windows : .mac,
                         edge:sideFor(key) == .left ? .left : .right,
                         displays:session?.remoteLayout?.displayFrames ?? [],
                         connected:session?.peerCount == 1 || (preview && key == code && !peers.isEmpty),
                         allowsInput:hasConsent(key) && session?.availability?.enabled == true && session?.currentPeers.first?.inputReady == true)
        }
        guard phone.connected else { return DeviceTopology(neighbors:nodes) }
        let mobile = DeviceTopology.Node(id:"phone",name:"Android",platform:.android,edge:.top,displays:[],connected:true,allowsInput:true)
        return DeviceTopology(neighbors:nodes+[mobile])
    }
    private func sideFor(_ key: String) -> ScreenSide {
        let stored = computers[key]?.layout.flatMap { try? JSONDecoder().decode(ScreenLayout.self, from: $0) }
        let live = sessions[key]?.remoteLayout?.layout
        let best = [stored,live].compactMap { $0 }.filter { $0.isValid(local: device, peer: computers[key]?.device ?? "") }
            .sorted { $0.isNewer(than: $1) }.first
        return best?.peerSide(for: device) ?? .right
    }
    private func showSavedDevices() {
        refreshMapping()
        refreshNeighbors()
        let entries = computerMenu.submenu?.items.filter { $0.state == .off } ?? []
        selectedIcon.image = NSImage(systemSymbolName: computers[code]?.windows == true ? "desktopcomputer" : "laptopcomputer", accessibilityDescription: nil)
        var profiles = [String: SavedComputer]()
        for (key, profile) in computers {
            if let group = try? PairCode.group(key) { profiles[group] = profile }
        }
        let names = entries.compactMap { entry -> String? in
            guard let group = entry.representedObject as? String else { return nil }
            return group + entry.title + (profiles[group]?.windows == true ? "pc" : "mac")
        }
        guard names != deviceRows else { return }
        deviceRows = names
        extraDevices.arrangedSubviews.forEach { extraDevices.removeArrangedSubview($0); $0.removeFromSuperview() }
        for entry in entries {
            guard let group = entry.representedObject as? String, let profile = profiles[group] else { continue }
            let online = sessions.contains { key, session in
                session.peerCount == 1 && (try? PairCode.group(key)) == group
            }
            let action = button(online ? ui("Switch") : ui("Connect"), action: #selector(pickDevice(_:)))
            action.controlSize = .small
            action.identifier = NSUserInterfaceItemIdentifier(group)
            let suffix = " · " + (online ? ui("Connected") : ui("Offline"))
            let name = label(String(entry.title.dropLast(suffix.count)), size: 13, color: online ? .labelColor : .secondaryLabelColor, weight: .medium)
            let detail = label(online ? ui("Connected") : ui("Offline"), size: 11, color: .secondaryLabelColor)
            name.lineBreakMode = .byTruncatingTail
            let line = row([symbol(profile.windows == true ? "desktopcomputer" : "laptopcomputer", size: 20),
                            flexible(column([name, detail], spacing: 2)), action, mappingButton(group)])
            extraDevices.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: extraDevices.widthAnchor).isActive = true
        }
        extraDevices.isHidden = extraDevices.arrangedSubviews.isEmpty
    }
    @objc private func pickDevice(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let entry = computerMenu.submenu?.items.first(where: { $0.representedObject as? String == id }), entry.isEnabled else { return }
        switchComputer(entry)
    }
    private var computerMenu: NSMenuItem!
    private var pendingDevice: String?
    private var reservation: SyncPortReservation?
    private var switching = false

    private func storeProfile(_ key: String) {
        guard !preview, let group = try? PairCode.group(key) else { return }
        let data = computers[key].flatMap { try? JSONEncoder().encode($0) }
        UserDefaults.standard.set(data, forKey: "computer." + group)
    }
    private func loadProfiles() throws {
        let defaults = UserDefaults.standard
        let keys = try KeyStore.loadCodes()
        for key in keys {
            let group = try PairCode.group(key)
            if let data = defaults.data(forKey: "computer." + group) {
                computers[key] = try JSONDecoder().decode(SavedComputer.self, from: data)
            } else if keys.count == 1, defaults.string(forKey: "selectedGroup") == nil {
                let route = defaults.data(forKey: "directPeer").flatMap { try? JSONDecoder().decode(DirectPeer.self, from: $0) }
                let id = defaults.string(forKey: "pairedMacDeviceID") ?? route?.device
                if let name = defaults.string(forKey: "pairedMacName") ?? route?.host {
                    computers[key] = SavedComputer(name: name, device: id, route: route,
                        port: UInt16(clamping: defaults.integer(forKey: "transferPort")),
                        consent: defaults.data(forKey: "inputConsent"), layout: defaults.data(forKey: "screenLayout"))
                    storeProfile(key)
                }
            } else {
                computers[key] = SavedComputer(name: ui("Saved Mac"), port: 0)
            }
        }
        let selected = defaults.string(forKey: "selectedGroup")
        code = try keys.first(where: { (try? PairCode.group($0)) == selected }) ?? keys.first ?? PairCode.create()
        if keys.isEmpty { try KeyStore.saveCodes([code]) }
        loadSelection()
        access = PairingAccess(hasTrustedPeer: computers[code] != nil, previouslyPaired: defaults.bool(forKey: "previouslyPaired"))
    }
    private func loadSelection() {
        let profile = computers[code]
        pairedName = profile?.name; pairedDevice = profile?.device; pairedInputDevice = pairedDevice
        if profile != nil && !preview {
            UserDefaults.standard.set(try? PairCode.group(code), forKey: "selectedGroup")
            for legacy in ["pairedMacName","pairedMacDeviceID","directPeer","transferPort","inputConsent","screenLayout"] {
                UserDefaults.standard.removeObject(forKey: legacy)
            }
        }
    }
    private func restoreInputChoice() {
        if enabled, let data = computers[code]?.consent,
           let choice = try? JSONDecoder().decode(InputConsent.self, from: data),
           let peer = choice.peer(for: code), peer == pairedDevice { mouse.restoreConsent(for: peer) }
    }
    private func selectComputer(_ key: String) {
        recovery?.cancel(); recovery = nil
        let previousKey = code
        switching = true
        clearTransfers(); mouse.setPeer(nil); mouse.stop()
        mouse.setInputBatch(false); transport?.cancelClipboard(); transport?.selected = false
        updateFeaturePeer([]); peers = []; sync.connected = false; sync.resetSession()
        networkNote = nil; lastActivity = ui("Anything you copy after connecting is shared.")
        code = key; loadSelection(); restoreInputChoice()
        transport = sessions[key]; transport?.selected = true
        if groupClipboard { sync.connected = sessions.values.contains { $0.peerCount > 0 } }
        switching = false
        standby(previousKey)
        transport?.replayPeerState()
        if peers.isEmpty { transport?.reconnectNow(refreshDiscovery: true) }
        refresh()
    }
    private func rebuildComputerMenu() {
        guard let computerMenu, let menu = computerMenu.submenu else { return }
        computerMenu.isHidden = computers.isEmpty
        menu.removeAllItems()
        defer { showSavedDevices(); refreshRelay() }
        for (key, profile) in computers.sorted(by: { $0.value.name.localizedStandardCompare($1.value.name) == .orderedAscending }) {
            let online = sessions[key]?.peerCount == 1
            let duplicate = computers.values.filter { $0.name == profile.name }.count > 1
            let suffix = duplicate ? " · " + String((profile.device ?? "").prefix(6)) : ""
            let entry = item(profile.name + suffix + " · " + (online ? ui("Connected") : ui("Offline")), #selector(switchComputer(_:)), menu: menu)
            entry.representedObject = try? PairCode.group(key)
            entry.state = key == code ? .on : .off
            entry.isEnabled = !confirmingForget && pairing?.busy != true && !awaitingWake
        }
    }
    @objc private func switchComputer(_ sender: NSMenuItem) {
        guard !controllingPhone, !preview, !switching, !awaitingWake, let group = sender.representedObject as? String,
              let key = computers.keys.first(where: { (try? PairCode.group($0)) == group }) else { return }
        if key == code { retry(); return }
        guard !updateWorkInProgress else { alert(ui("Finish the current transfer or return control before switching devices.")); return }
        if access.isOpen { cancelDiscovery() }
        // A manual connection attempt gets time to authenticate.
        selectionGraceUntil = sessions[key]?.peerCount == 1 ? 0 : ProcessInfo.processInfo.systemUptime + 5
        selectComputer(key)
    }
    private func stopSessions() {
        recovery?.cancel(); recovery = nil
        let old = sessions; sessions.removeAll(); transport = nil
        for session in old.values { session.selected = false; session.stop() }
    }
    private var awaitingWake = false
    private var pairing: NearbyPairing?
    private var code = ""
    private var device = ""
    private var peers: [String] = []
    private var lastActivity = ui("Anything you copy after connecting is shared.")
    private var networkNote: String?
    private var enabled = true
    private let headlessDiagnostics: Bool = {
        #if NEARCLIP_DIAGNOSTICS
        return CommandLine.arguments.contains("--update-component-check") || CommandLine.arguments.contains("--update-check") || CommandLine.arguments.contains("--render-preview") || CommandLine.arguments.contains("--smoke-test") || CommandLine.arguments.contains("--lifecycle-smoke")
        #else
        return CommandLine.arguments.contains("--update-component-check") || CommandLine.arguments.contains("--update-check") || CommandLine.arguments.contains("--keychain-check")
        #endif
    }()
    private let preview: Bool = {
        #if NEARCLIP_DIAGNOSTICS
        return CommandLine.arguments.contains("--render-preview") || CommandLine.arguments.contains("--preview") || CommandLine.arguments.contains("--smoke-test") || CommandLine.arguments.contains("--lifecycle-smoke")
        #else
        return false
        #endif
    }()
    private let statusLabel = NSTextField(labelWithString: ui("Waiting for a Mac"))
    private let activityLabel = NSTextField(wrappingLabelWithString: ui("Anything you copy after connecting is shared."))
    private var candidates: [(device: String, name: String)] = []
    private var deviceList: NSStackView!
    private var discoveryView: NSView!
    private var trustedView: NSView!
    private var devicePanel: NSView!
    private var advancedView: NSView!
    private var advancedButton: NSButton!
    private var advanced = false
    private var bodyHeight: NSLayoutConstraint!
    private var bodyScroll: NSScrollView!
    private var bodyContent: NSStackView!
    private var preferencesWindow: PreferencesWindow!
    private let preferencesPermissions = NSTextField(wrappingLabelWithString: "")
    private var crashReminder: NSButton!
    private var crashReview: NSButton!
    private var crashMenu: NSMenuItem!
    private let crashStatus = NSTextField(wrappingLabelWithString: "")
    private static let crashCutoffKey = "checkCrashReportsSince"
    private var statusSummary: NSView!
    private let neighborScroll = NSScrollView()
    private let neighborStack = NSStackView()
    private var neighborSignature = [String]()
    private var layoutWindow: NSWindow!
    private var mouseDetails: NSView!
    private var mouseDetailsExpanded = false
    private var mouseDisclosure: NSButton!
    private var permissionLabel = NSTextField(wrappingLabelWithString: "")
    private var mouseSetupError: String?
    private let permissionLog = Logger(subsystem: "dev.nearclip.mac", category: "permissions")
    private var reportedPermissions = false
    private var permissions = MousePermissions(accessibility: false, posting: false, monitoring: false) {
        didSet {
            guard !preview, !reportedPermissions || permissions != oldValue else { return }
            reportedPermissions = true
            let p = permissions
            permissionLog.notice("input_permissions accessibility=\(p.accessibility, privacy: .public) posting=\(p.posting, privacy: .public) monitoring=\(p.monitoring, privacy: .public)")
        }
    }
    private var mainStack: NSStackView!
    private var peerLabel = NSTextField(labelWithString: "")
    private var peerDetail = NSTextField(wrappingLabelWithString: "")
    private let pairingHint = NSTextField(wrappingLabelWithString: "")
    private var inputShortcuts: NSTextField!
    private var inputGuidance: NSView!
    private var bindingButtons: [ShortcutAction: NSButton] = [:]
    private var restoreShortcutsButton: NSButton!
    private let languageHint = NSTextField(wrappingLabelWithString: ui("Reopen NearClip to use the new language."))
    private var statusIcon: NSImageView!
    private var sharingActions: NSView!
    private var sharingContent: NSView!
    private var access = PairingAccess(hasTrustedPeer: false)
    private var pairedName: String?
    private var pairedDevice: String?
    // Only a saved pairing or an authenticated connection supplies this identity.
    private var pairedInputDevice: String?
    private var offlineInputDevice: String? {
        guard enabled, access.hasTrustedPeer, featurePeer == nil, peers.isEmpty,
              !confirmingForget, pairing?.busy != true, let id = pairedInputDevice,
              id != device, UUID(uuidString: id) != nil else { return nil }
        return id
    }
    private var discoveryDeadline: Timer?
    private var invitationEnds: Date?
    private var verificationAlert: NSAlert?
    private let pairingLog = Logger(subsystem: "dev.nearclip.mac", category: "pairing")
    private var pairingFeedback: String?
    private var toggle: NSButton!
    private var menuStatus: NSMenuItem!
    private var menuToggle: NSMenuItem!
    private var menuPair: NSMenuItem!
    private var menuForget: NSMenuItem!
    private var menuFind: NSMenuItem?
    private var menuSendFile: NSMenuItem!
    private var menuRetryFiles: NSMenuItem!
    private var menuFileNotice: NSMenuItem!
    private var menuConnectionIssue: NSMenuItem!
    private var unsent: (peer: String, urls: [URL])?
    private func clearTransfers() {
        files.cancel(); unsent = nil
        menuRetryFiles?.isHidden = true; menuFileNotice?.isHidden = true
    }
    private func fileNotice(_ message: String?) {
        menuFileNotice?.title = message ?? ""
        menuFileNotice?.isHidden = message == nil
    }
    private var preferencesForget: NSButton!
    private var unpairedView: NSView!
    private var confirmingForget = false
    private var sendButton: NSButton!
    private var menuSend: NSMenuItem!
    private var pauseButton: NSButton!
    private var cancelButton: NSButton!
    private var addressButton: NSButton!
    private var copyAddressButton: NSButton!
    private var hasLocalAddress = false
    private var previewCloseBehavior: CloseBehavior = .keepRunning
    private var localAddress = NSTextField(wrappingLabelWithString: ui("Getting address…"))
    private var closePicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private var loginToggle: NSButton!
    private var relayToggle: NSButton!
    private var preventAppleRelay = true
    private var closingPrompt = false
    private var terminating = false
    #if NEARCLIP_DIAGNOSTICS
    private var smoke: BundledSmoke?
    #endif
    private var pendingRoute: DirectPeer?
    private lazy var cachedDeviceName: String = Host.current().localizedName ?? "Mac"
    private var deviceName: String { cachedDeviceName }
    private var cachedBonjourHostName: String?
    private var closeBehavior: CloseBehavior {
        get {
            if preview { return previewCloseBehavior }
            return (UserDefaults.standard.object(forKey: "closeBehavior") as? Int).flatMap(CloseBehavior.init(rawValue:)) ?? .keepRunning
        }
        set { if preview { previewCloseBehavior = newValue } else { UserDefaults.standard.set(newValue.rawValue, forKey: "closeBehavior") } }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        NSApp.setActivationPolicy(.accessory)
        #if NEARCLIP_DIAGNOSTICS
        if CommandLine.arguments.contains("--app-drop-smoke") || CommandLine.arguments.contains("--web-drop-smoke") || CommandLine.arguments.contains("--held-drop-smoke") { AppDropSmoke.start(); return }
        if let i = CommandLine.arguments.firstIndex(of: "--app-drop-test-window"),
           i + 1 < CommandLine.arguments.count, let id = UUID(uuidString: CommandLine.arguments[i + 1]) {
            AppDropSmoke.openTarget(id); return
        }
        if CommandLine.arguments.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        if CommandLine.arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        #endif
        if CommandLine.arguments.contains("--update-check") {
            updateChecker.check { result in
                switch result {
                case .success(let release):
                    print("PASS: public release check; latest=\(release?.tag_name ?? "none") upgrade=\(release?.version.map { AppVersion.current < $0 } ?? false)")
                    fflush(stdout); exit(0)
                case .failure:
                    print("FAIL: public release check unavailable."); fflush(stdout); exit(1)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--update-component-check") {
            do { _ = try UpdateInstaller.verifiedHelper(); print("PASS: update component signature and nested code verified."); fflush(stdout); exit(0) }
            catch { print("FAIL: update component rejected."); fflush(stdout); exit(1) }
        }
        if CommandLine.arguments.contains("--keychain-check") {
            let success = KeyStore.checkWithoutPrompt()
            print(success ? "PASS: pairing key is readable without a prompt." : "FAIL: pairing key requires authorization or helper verification failed.")
            fflush(stdout); exit(success ? 0 : 1)
        }
        if !preview, let bundleID = Foundation.Bundle.main.bundleIdentifier,
           let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            existing.activate(options: [.activateAllWindows]); NSApp.terminate(nil); return
        }
        do {
            if preview {
                code = "A1B2-C3D4-E5F6-7890-1234-5678-9ABC-DEF0"
                device = UUID().uuidString
            } else {
                let previousDefaults = UserDefaults(suiteName: "local.nearclip.app")
                let storedDevice = UserDefaults.standard.string(forKey: "deviceID") ?? previousDefaults?.string(forKey: "deviceID")
                device = storedDevice.flatMap(UUID.init(uuidString:))?.uuidString ?? UUID().uuidString
                UserDefaults.standard.set(device, forKey: "deviceID")
                enabled = UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true
                preventAppleRelay = UserDefaults.standard.object(forKey: "preventAppleRelay") as? Bool ?? true
                groupClipboard = UserDefaults.standard.bool(forKey: "groupClipboard")
                try loadProfiles()
                AppFileDrop.pruneExpiredDropCache()
                let clock = UInt64(UserDefaults.standard.string(forKey: "logicalClock") ?? "0") ?? 0
                sync = ClipboardSync(device: device, clock: min(clock, UInt64.max - 100_000), backgroundIO: true, persist: {
                    UserDefaults.standard.set(String($0), forKey: "logicalClock")
                })
                sync.enabled = enabled
                sync.onLocal = { [weak self] clip in self?.distribute(clip) }
                sync.onCommitted = { [weak self] clip in self?.distribute(clip) }
                sync.onActivity = { [weak self] text in self?.lastActivity = text; self?.refresh() }
            }
            sync?.preventAppleRelay = preventAppleRelay
            configureSharing(); makeMenu(); makeWindow(); applyPreviewState(); refresh()
            let lastIdleRestart = UserDefaults.standard.double(forKey: "idleUpdateRelaunchTime")
            let sinceRestart = Date().timeIntervalSince1970 - lastIdleRestart
            if !preview { UserDefaults.standard.removeObject(forKey: "idleUpdateRelaunchTime") }
            #if NEARCLIP_DIAGNOSTICS
            if preview && CommandLine.arguments.contains("--settings") {
                showSettings()
                if CommandLine.arguments.contains("--privacy") { preferencesWindow.select(.privacy) }
            } else if preview && !CommandLine.arguments.contains("--lifecycle-smoke") {
                showWindow()
            } else {
                presentAtLaunch(afterIdleUpdate: (0...120).contains(sinceRestart))
            }
            if preview {
                if CommandLine.arguments.contains("--lifecycle-smoke") {
                    DispatchQueue.main.async { self.lifecycleSmoke() }
                } else if CommandLine.arguments.contains("--smoke-test") {
                    smoke = BundledSmoke()
                    smoke?.run { success in
                        print(success ? "Bundled smoke test passed." : "Bundled smoke test failed.")
                        fflush(stdout); exit(success ? 0 : 1)
                    }
                } else if CommandLine.arguments.contains("--render-preview") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.renderPreview() }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 600) { NSApp.terminate(nil) }
                }
                return
            }
            #else
            presentAtLaunch(afterIdleUpdate: (0...120).contains(sinceRestart))
            #endif
            restartTransport(); startPairing(); sync.start(); files.startTimer(); dragImages.startTimer()
            phone.listenForSaved()
            #if NEARCLIP_DIAGNOSTICS
            if let index = CommandLine.arguments.firstIndex(of: "--pair-with"), CommandLine.arguments.count > index + 3,
               let port = UInt16(CommandLine.arguments[index + 2]) {
                if access.hasTrustedPeer { openDiscovery() }
                pairing?.connectDirect(host: CommandLine.arguments[index + 1], port: port, expected: CommandLine.arguments[index + 3])
            }
            #endif
            let center = NSWorkspace.shared.notificationCenter
            center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
            center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
            center.addObserver(self, selector: #selector(displaySlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
            center.addObserver(self, selector: #selector(displayWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
            center.addObserver(self, selector: #selector(sessionDeactivated), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(sessionActivated), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(accessibilityDisplayChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
            configureUpdates()
            if let since = UserDefaults.standard.object(forKey: Self.crashCutoffKey) as? Date {
                findCrash(after: since, manual: false)
            }
        } catch {
            alert(error.localizedDescription)
            NSApp.terminate(nil)
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        phone.suspend()
        idleInstallTimer?.invalidate(); idleInstaller.cancel(hostQuitting: true)
        progressDelay?.invalidate(); updateTimer?.invalidate(); updateChecker.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        heldDrop?.abort(); mouse?.stop(); dragImages.stop(); preparedDrop = nil; files.stop()
        discoveryDeadline?.invalidate(); sync?.stop(); stopSessions(); pairing?.stop()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        if CommandLine.arguments.contains("--lifecycle-smoke") { print("PASS: app termination callback completed"); fflush(stdout) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func makeMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.imagePosition = .imageOnly
        updateStatusBarIcon()
        let menu = NSMenu()
        menuStatus = NSMenuItem(title: ui("Waiting for a connection"), action: nil, keyEquivalent: ""); menu.addItem(menuStatus)
        menuStatus.isEnabled = false
        menuConnectionIssue = item("", #selector(showWindow), menu: menu)
        menuConnectionIssue.isHidden = true
        item(ui("Open NearClip…"), #selector(showWindow), menu: menu)
        menu.addItem(.separator())
        let devices = NSMenu(title: ui("Manage Devices"))
        devices.autoenablesItems = false
        let devicesItem = NSMenuItem(title: devices.title, action: nil, keyEquivalent: "")
        devicesItem.submenu = devices
        menu.addItem(devicesItem)
        devicesItem.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        computerMenu = NSMenuItem(title: ui("Switch Device"), action: nil, keyEquivalent: "")
        computerMenu.submenu = NSMenu(); computerMenu.submenu?.autoenablesItems = false
        menu.insertItem(computerMenu, at: menu.index(of: devicesItem))
        phoneShortcut.toggle = { [weak self] in
            guard let self, self.phone.connected else { return }
            if self.controllingPhone { self.phone.returnToMac() }
            else if !self.mouse.active && NSApp.modalWindow == nil { self.controlAndroid() }
        }
        phoneControlMenu = item(ui("Control Android"), #selector(controlAndroid), menu:menu)
        phoneControlMenu?.isHidden = true
        phoneItem = item(ui("Connect Android…"), #selector(connectPhone), menu: devices)
        phone.persistPairing = !preview
        phone.take = { [weak self] in
            guard let self, self.enabled, !self.mouse.active, self.pairing?.busy != true, self.verificationAlert == nil, !self.awaitingWake,
                  !self.updateWorkInProgress, !self.files.busy, !self.dragImages.busy else { return false }
            self.setPhoneControl(true); return true
        }
        phone.releaseInput = { [weak self] in self?.setPhoneControl(false) }
        phone.onFailure = { [weak self] in self?.alert(ui("Could not start Android pairing. Check your network and try again.")) }
        phone.onChange = { [weak self] in
            guard let self else { return }
            self.syncPhoneShortcut()
            self.phoneControlMenu?.isHidden = !self.phone.connected
            self.phoneControlRow?.isHidden = !self.phone.connected
            self.devicePanel?.isHidden = !self.access.hasTrustedPeer && !self.phone.connected
            self.unpairedAndroidButton?.isHidden = self.phone.connected
            self.updateStatusBarIcon()
            self.updateWindowSize()
            let action = self.phone.connected ? ui("Disconnect Android") : ui("Cancel Android pairing")
            self.phoneItem?.title = self.phone.running ? action : ui("Connect Android…")
            self.androidButton?.title = self.phone.running ? action : ui("Android QR Code")
            self.unpairedAndroidButton?.title = self.phone.running && !self.phone.connected ? action : ui("Connect Android")
            if let image = self.phone.inlineCode {
                if self.previousQRSharing == nil { self.previousQRSharing = self.window.sharingType }
                self.window.sharingType = .none
                self.androidCode.image = image
                self.androidRow.isHidden = false
                self.updateWindowSize()
                self.androidCode.scrollToVisible(self.androidCode.bounds)
            } else if let previous = self.previousQRSharing {
                self.androidCode.image = nil
                self.androidRow.isHidden = true
                self.window.sharingType = previous
                self.previousQRSharing = nil
                self.updateWindowSize()
            }
            self.updateSharingUI()
        }
        relayMenu = item("", #selector(toggleRelay(_:)), menu: devices)
        refreshRelay()
        menuPair = item(ui("Pair a Device…"), #selector(pairMac), menu: devices)
        menu.addItem(.separator())
        menuToggle = item(ui("Pause Sharing"), #selector(toggleSharing), menu: menu)
        menuSendFile = item(ui("Send File…"), #selector(sendFile), menu: devices)
        menuTransfer = item("", #selector(showWindow), menu: menu)
        menuTransfer?.isHidden = true
        menuRetryFiles = item(ui("Retry Unsent Items…"), #selector(retryFiles), menu: menu)
        menuRetryFiles.isHidden = true
        menuFileNotice = item("", #selector(showWindow), menu: menu)
        menuFileNotice.isHidden = true
        menuSend = item(ui("Send Current Clipboard"), #selector(sendNow), menu: devices)
        let input = NSMenu(title: ui("Mouse & Keyboard"))
        input.autoenablesItems = false
        let inputItem = NSMenuItem(title: input.title, action: nil, keyEquivalent: "")
        inputItem.submenu = input
        devices.addItem(inputItem)
        menuMouseToggle = item(ui("Share Mouse & Keyboard"), #selector(toggleMouseFromMenu), menu: input)
        menuScreenOrder = NSMenuItem(title: ui("Screen Layout · Waiting for a Mac"), action: nil, keyEquivalent: "")
        input.addItem(menuScreenOrder)
        menuSwapScreens = item(ui("Swap Left and Right Screens"), #selector(swapScreenOrder), menu: input)
        item(ui("Screen Layout…"), #selector(showSharing), menu: input)
        menuMouseStop = item(ui("Stop Input Sharing  %1$@", mouse.bindings.stop.label), #selector(stopInput), menu: input)
        menu.addItem(.separator())
        menuFind = item(ui("Find Mac Again"), #selector(retry), menu: devices)
        item(ui("Settings…"), #selector(showSettings), menu: menu, key: ",")
        crashMenu = item(ui("Review Crash Report…"), #selector(reviewCrash), menu: menu)
        crashMenu.isHidden = true
        updateMenus = [item(ui("Check for Updates…"), #selector(checkUpdates), menu: menu)]
        devices.addItem(.separator())
        menuForget = item(ui("Forget Selected Device…"), #selector(forgetPairing), menu: devices)
        menu.addItem(.separator())
        item(ui("Quit NearClip"), #selector(quit), menu: menu, key: "q")
        menu.autoenablesItems = false
        for entry in menu.items {
            let icon: String?
            switch entry.action {
            case #selector(showWindow): icon = "macwindow"
            case #selector(showSettings): icon = "gearshape"
            case #selector(toggleSharing): icon = "pause.circle"
            case #selector(checkUpdates): icon = "arrow.triangle.2.circlepath"
            default: icon = entry === computerMenu ? "arrow.left.arrow.right" : nil
            }
            if let icon { entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        }
        statusItem.menu = menu
        let main = NSMenu()
        let appMenu = NSMenu(); let appItem = NSMenuItem(); appItem.submenu = appMenu; main.addItem(appItem)
        item(ui("About NearClip"), #selector(about), menu: appMenu)
        appMenu.autoenablesItems = false
        updateMenus.append(item(ui("Check for Updates…"), #selector(checkUpdates), menu: appMenu))
        item(ui("Settings…"), #selector(showSettings), menu: appMenu, key: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: ui("Hide NearClip"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: ui("Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        item(ui("Quit NearClip"), #selector(quit), menu: appMenu, key: "q")
        let edit = NSMenu(title: ui("Edit")); let editItem = NSMenuItem(title: ui("Edit"), action: nil, keyEquivalent: ""); editItem.submenu = edit; main.addItem(editItem)
        edit.addItem(withTitle: ui("Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: ui("Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        for (title, action, key) in [(ui("Cut"), "cut:", "x"), (ui("Copy"), "copy:", "c"), (ui("Paste"), "paste:", "v"), (ui("Select All"), "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let win = NSMenu(title: ui("Window")); let winItem = NSMenuItem(title: ui("Window"), action: nil, keyEquivalent: ""); winItem.submenu = win; main.addItem(winItem)
        win.addItem(withTitle: ui("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        item(ui("Close Window"), #selector(closeWindow), menu: win, key: "w")
        NSApp.mainMenu = main
    }
    private func updateStatusBarIcon() {
        guard let button = statusItem?.button else { return }
        if enabled && controllingPhone && progressPercent == nil {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold, scale: .medium)
                .applying(.init(paletteColors: [.systemTeal]))
            let activeImage = (NSImage(systemSymbolName: "iphone.radiowaves.left.and.right", accessibilityDescription: "NearClip")
                ?? NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "NearClip"))?
                .withSymbolConfiguration(config)
            activeImage?.isTemplate = false
            idleIcon = activeImage
            button.image = activeImage
            button.appearsDisabled = false
            return
        }
        let symbolName: String
        let dimmed: Bool
        if !enabled {
            symbolName = "pause.circle"
            dimmed = true
        } else if phone.connected || (!peers.isEmpty && (mouse?.active == true || mouse?.enabled == true)) {
            symbolName = "cursorarrow.motionlines"
            dimmed = false
        } else if !peers.isEmpty {
            symbolName = "doc.on.clipboard.fill"
            dimmed = false
        } else {
            symbolName = "doc.on.clipboard"
            dimmed = true
        }
        let image = (NSImage(systemSymbolName: symbolName, accessibilityDescription: "NearClip")
            ?? NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "NearClip"))?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular, scale: .medium))
        image?.isTemplate = true
        idleIcon = image
        if progressPercent == nil {
            button.image = image
            button.appearsDisabled = dimmed
        } else {
            button.appearsDisabled = false
        }
    }
    @discardableResult private func item(_ title: String, _ action: Selector, menu: NSMenu, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; menu.addItem(item); return item
    }
    private func label(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight); field.textColor = color
        return field
    }
    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded; button.controlSize = .regular
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }
    private func column(_ views: [NSView], spacing: CGFloat = 12, flipped: Bool = false) -> NSStackView {
        let stack: NSStackView = flipped ? DeviceList(views: views) : NSStackView(views: views); stack.orientation = .vertical
        stack.alignment = .leading; stack.spacing = spacing
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }
    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .horizontal; stack.spacing = 10; stack.distribution = .fill
        return stack
    }
    private func panel(_ content: NSView) -> NSView {
        let box = NSBox(); box.boxType = .custom; box.cornerRadius = 12
        box.fillColor = .controlBackgroundColor; box.borderColor = .separatorColor; box.borderWidth = 0.5
        let body = NSView(); box.contentView = body
        content.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            content.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -14)
        ])
        return box
    }
    private var version: String { Foundation.Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
    private var buildNumber: String { Foundation.Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev" }
    private func symbol(_ name: String, size: CGFloat = 24) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        view.contentTintColor = .secondaryLabelColor
        view.widthAnchor.constraint(equalToConstant: size + 8).isActive = true
        view.heightAnchor.constraint(equalToConstant: size + 8).isActive = true
        return view
    }
    private func flexible(_ view: NSView) -> NSView {
        view.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    private func makeWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 500),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "NearClip"; window.isReleasedWhenClosed = false; window.isRestorable = false
        window.delegate = self; window.center()
        let root = WindowBackground(); window.contentView = root
        let settingsButton = button(ui("Settings"), action: #selector(showSettings))
        settingsButton.controlSize = .small
        settingsButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settingsButton.imagePosition = .imageOnly
        settingsButton.isBordered = false
        settingsButton.toolTip = ui("Settings")
        settingsButton.setAccessibilityLabel(ui("Settings"))
        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        activityLabel.font = .systemFont(ofSize: 11); activityLabel.textColor = .secondaryLabelColor
        activityLabel.maximumNumberOfLines = 2
        statusIcon = symbol("circle.dotted", size: 16)
        pauseButton = button(ui("Pause"), action: #selector(toggleSharing))
        pauseButton.controlSize = .small
        sendButton = button(ui("Send Now"), action: #selector(sendNow))
        sendButton.controlSize = .small
        sendButton.toolTip = ui("Send the text or image currently on the clipboard.")
        sharingActions = pauseButton
        connectionHint.font = .systemFont(ofSize: 11); connectionHint.textColor = .secondaryLabelColor
        connectionHint.maximumNumberOfLines = 3
        inlineNetworkSettings = button(ui("Network Settings"), action: #selector(networkSettings))
        inlineNetworkSettings.controlSize = .small
        inlineNetworkSettings.isHidden = true
        statusSummary = row([statusIcon, flexible(statusLabel), pauseButton])
        let heading = row([flexible(label(ui("Devices"), size: 21, weight: .bold)), settingsButton])
        heading.alignment = .centerY

        cancelButton = button(ui("Stop Searching"), action: #selector(cancelDiscovery))
        cancelButton.controlSize = .small
        let searchAgainButton = button(ui("Search Again"), action: #selector(searchAgain))
        searchAgainButton.controlSize = .small
        addressButton = button(ui("Connect by Address…"), action: #selector(connectAddress))
        addressButton.controlSize = .small
        localAddress.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        localAddress.isSelectable = true; _ = flexible(localAddress)
        copyAddressButton = button(ui("Copy Address"), action: #selector(copyAddress))
        copyAddressButton.controlSize = .small
        copyAddressButton.isEnabled = false; localAddress.setAccessibilityLabel(ui("Connection address for this Mac"))
        deviceList = DeviceList(); deviceList.orientation = .vertical; deviceList.alignment = .leading; deviceList.spacing = 0
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.documentView = deviceList
        scroll.wantsLayer = true; scroll.layer?.cornerRadius = 8
        scroll.layer?.borderWidth = 0.5; scroll.layer?.borderColor = NSColor.separatorColor.cgColor
        deviceList.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            deviceList.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            deviceList.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            deviceList.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 104)
        ])
        advancedButton = button(ui("Connection Help"), action: #selector(toggleAdvanced))
        advancedButton.controlSize = .small
        let permissionsButton = button(ui("Network Permissions"), action: #selector(networkSettings))
        permissionsButton.controlSize = .small
        advancedView = column([
            label(ui("Allow Local Network access on both Macs.\nCompare the codes even when connecting by address."), size: 11, color: .secondaryLabelColor),
            row([addressButton, permissionsButton, flexible(NSView())])
        ], spacing: 8)
        advancedView.isHidden = true
        pairingHint.font = .systemFont(ofSize: 11); pairingHint.textColor = .secondaryLabelColor
        androidButton = button(ui("Android QR Code"), action: #selector(connectPhone))
        androidButton.controlSize = .small
        androidButton.image = NSImage(systemSymbolName: "qrcode", accessibilityDescription: nil)
        androidButton.imagePosition = .imageLeading
        androidCode.imageScaling = .scaleProportionallyUpOrDown
        androidCode.setAccessibilityLabel(ui("Android QR Code"))
        androidCode.widthAnchor.constraint(equalToConstant: 156).isActive = true
        androidCode.heightAnchor.constraint(equalToConstant: 156).isActive = true
        let qrFrame = NSBox(); qrFrame.boxType = .custom; qrFrame.cornerRadius = 12
        qrFrame.fillColor = .white; qrFrame.borderColor = .separatorColor; qrFrame.borderWidth = 0.5
        qrFrame.contentView = androidCode
        let scanHint = NSTextField(wrappingLabelWithString: ui("Scan with NearClip on your phone. This code expires in two minutes."))
        scanHint.font = .systemFont(ofSize: 11); scanHint.textColor = .secondaryLabelColor
        scanHint.preferredMaxLayoutWidth = 220
        androidRow = row([qrFrame, flexible(scanHint)])
        androidRow.alignment = .centerY
        androidRow.isHidden = true
        let androidSectionHeader = row([
            symbol("smartphone", size: 16),
            flexible(label("Android", size: 13, weight: .semibold)),
            androidButton
        ])
        discoveryView = panel(column([
            row([flexible(label(ui("Nearby computers"), size: 13, weight: .semibold)), cancelButton, searchAgainButton]),
            scroll,
            row([localAddress, copyAddressButton]),
            pairingHint,
            row([advancedButton, flexible(NSView())]),
            advancedView,
            separator(),
            androidSectionHeader,
            androidRow
        ], spacing: 10))
        peerLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        peerLabel.lineBreakMode = .byTruncatingTail
        peerDetail.font = .systemFont(ofSize: 11); peerDetail.textColor = .secondaryLabelColor
        extraDevices.orientation = .vertical; extraDevices.alignment = .leading; extraDevices.isHidden = true
        addDeviceBtn = button(ui("Add Device…"), action: #selector(openDiscovery))
        addDeviceBtn.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addDeviceBtn.imagePosition = .imageLeading
        addDeviceBtn.toolTip = ui("Pair a Mac, Windows PC or Android phone")
        addDeviceBtn.controlSize = .regular
        heading.insertArrangedSubview(addDeviceBtn, at: 1)
        selectedIcon.contentTintColor = .controlAccentColor
        selectedIcon.imageScaling = .scaleProportionallyUpOrDown
        selectedIcon.heightAnchor.constraint(equalToConstant: 28).isActive = true
        selectedIcon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        trustedView = column([row([
            selectedIcon, flexible(column([peerLabel, peerDetail], spacing: 2)), mappingButton()
        ]), extraDevices], spacing: 14)
        extraDevices.spacing = 12
        unpairedAndroidButton = button(ui("Connect Android"), action: #selector(connectPhone))
        unpairedAndroidButton.controlSize = .small
        unpairedAndroidButton.image = NSImage(systemSymbolName: "qrcode", accessibilityDescription: nil)
        unpairedAndroidButton.imagePosition = .imageLeading
        unpairedView = row([button(ui("Pair a Device…"), action: #selector(pairMac)), unpairedAndroidButton, flexible(NSView())])
        arrangement.heightAnchor.constraint(equalToConstant: 164).isActive = true
        arrangement.onAlign = { [weak self] in self?.mouse.setVerticalOffset($0) }
        arrangement.onSelect = { [weak self] rect, slot in
            self?.mouse.selectDisplay(rect, slot: slot)
        }
        arrangement.onCommit = { [weak self] side in
            guard let self, self.featurePeer?.features.contains(SharingFeature.mouse) == true, !self.mouse.active else { return }
            self.mouse.setSide(side)
        }
        swapScreens = button(ui("Swap Screens"), action: #selector(swapScreenOrder))
        swapScreens.controlSize = .small
        swapScreens.setAccessibilityLabel(ui("Swap the two Macs in the screen layout"))
        arrangementHint.font = .systemFont(ofSize: 11); arrangementHint.textColor = .secondaryLabelColor
        arrangementHint.maximumNumberOfLines = 2
        mouseToggle = NSSwitch(); mouseToggle.target = self; mouseToggle.action = #selector(toggleMouse)
        mouseToggle.setAccessibilityLabel(ui("Share Mouse & Keyboard"))
        mouseToggle.setContentHuggingPriority(.required, for: .horizontal)
        inputTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        inputTitle.lineBreakMode = .byTruncatingTail
        inputStatusDot.wantsLayer = true
        inputStatusDot.layer?.cornerRadius = 4
        inputStatusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            inputStatusDot.widthAnchor.constraint(equalToConstant: 8),
            inputStatusDot.heightAnchor.constraint(equalToConstant: 8)
        ])
        inputStatusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        inputStatusLabel.textColor = .secondaryLabelColor
        inputStatusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        mouseHint.font = .systemFont(ofSize: 11); mouseHint.textColor = .secondaryLabelColor
        fileButton = button(ui("Send File…"), action: #selector(sendFile))
        fileButton.controlSize = .small
        fileCancel = button(ui("Cancel Transfer"), action: #selector(cancelFile)); fileCancel.isHidden = true
        revealButton = button(ui("Show in Finder"), action: #selector(revealFile)); revealButton.isHidden = true
        retryFile.isEditable = false; retryFile.backgroundColor = .clear
        retryFile.controlSize = .small; retryFile.delegate = self; retryFile.isHidden = true
        retryFile.setDraggingSourceOperationMask(.copy, forLocal: false)
        retryFile.target = self; retryFile.doubleAction = #selector(revealFile)
        retryFile.toolTip = ui("Drag this file into your app, or double-click to show it in Finder.")
        retryFile.setAccessibilityHelp(retryFile.toolTip)
        fileLabel.font = .systemFont(ofSize: 11); fileLabel.textColor = .secondaryLabelColor
        fileLabel.maximumNumberOfLines = 2
        fileProgress.isIndeterminate = false; fileProgress.minValue = 0; fileProgress.maxValue = 1
        fileProgress.style = .bar; fileProgress.isHidden = true
        mouseDisclosure = button(ui("Screen Layout…"), action: #selector(showSharing))
        mouseDisclosure.controlSize = .small
        mouseDisclosure.setAccessibilityLabel(ui("Screen Layout"))
        permissionLabel.font = .systemFont(ofSize: 11); permissionLabel.textColor = .secondaryLabelColor
        permissionLabel.maximumNumberOfLines = 3
        permissionActions = row([button(ui("Accessibility"), action: #selector(accessibilitySettings)), button(ui("Input Monitoring"), action: #selector(inputSettings)), button(ui("Check Again"), action: #selector(recheckPermissions)), flexible(NSView())])
        gestureHint.font = .systemFont(ofSize: 11); gestureHint.textColor = .secondaryLabelColor
        gestureHint.maximumNumberOfLines = 3
        layoutWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 280),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
        layoutWindow.isReleasedWhenClosed = false
        layoutWindow.title = ui("Screen Layout")
        layoutWindow.delegate = self
        let done = button(ui("Done"), action: #selector(toggleMouseDetails))
        done.keyEquivalent = "\r"
        let canvas = WindowBackground()
        layoutWindow.contentView = canvas
        neighborStack.orientation = .horizontal
        neighborStack.spacing = 6
        neighborScroll.drawsBackground = false
        neighborScroll.hasHorizontalScroller = true
        neighborScroll.autohidesScrollers = true
        neighborScroll.documentView = neighborStack
        neighborScroll.heightAnchor.constraint(equalToConstant: 62).isActive = true
        neighborScroll.isHidden = true
        mouseDetails = column([
            row([flexible(label(ui("Screen Layout"), size: 17, weight: .semibold)), swapScreens]),
            neighborScroll, arrangement, arrangementHint, gestureHint, permissionLabel, permissionActions,
            row([flexible(NSView()), done])
        ], spacing: 12)
        mouseDetails.translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(mouseDetails)
        NSLayoutConstraint.activate([
            mouseDetails.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 20),
            mouseDetails.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -20),
            mouseDetails.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 18)
        ])
        mouseDetails.isHidden = true
        peerVersionLabel.font = .systemFont(ofSize: 11); peerVersionLabel.textColor = .secondaryLabelColor
        peerVersionLabel.maximumNumberOfLines = 3
        healthLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        healthLabel.textColor = .secondaryLabelColor; healthLabel.maximumNumberOfLines = 5
        let clipboardRow = row([
            symbol("doc.on.clipboard", size: 20),
            flexible(column([label(ui("Clipboard"), size: 13, weight: .semibold), activityLabel], spacing: 5)), sendButton
        ])
        let inputStatusRow = row([inputStatusDot, inputStatusLabel, flexible(NSView())])
        inputStatusRow.alignment = .centerY
        inputStatusRow.spacing = 6
        inlinePermissionActions = row([button(ui("Accessibility"), action: #selector(accessibilitySettings)), button(ui("Input Monitoring"), action: #selector(inputSettings)), button(ui("Check Again"), action: #selector(recheckPermissions)), flexible(NSView())])
        inlinePermissionActions.isHidden = true
        inputShortcuts = label(ui("%1$@ return · %2$@ turn off sharing", mouse.bindings.bringBack.label, mouse.bindings.stop.label), size: 11, color: .secondaryLabelColor)
        let guidance = column([mouseHint, inputShortcuts], spacing: 4)
        let indent = NSView()
        indent.widthAnchor.constraint(equalToConstant: 28).isActive = true
        let guidanceRow = row([indent, flexible(guidance)])
        inputGuidance = guidanceRow
        let inputRow = column([
            row([symbol("keyboard", size: 20), flexible(column([inputTitle, inputStatusRow], spacing: 3)), mouseDisclosure, mouseToggle]),
            guidanceRow, inlinePermissionActions
        ], spacing: 8)
        fileActions = row([fileCancel, revealButton, flexible(NSView())]); fileActions.isHidden = true
        let fileRow = column([
            row([symbol("arrow.up.doc", size: 20), flexible(column([label(ui("Files"), size: 13, weight: .semibold), fileLabel, retryFile], spacing: 5)), fileButton]),
            fileProgress, fileActions
        ], spacing: 8)
        let sharing = panel(column([inputRow, separator(), clipboardRow, separator(), fileRow], spacing: 10))
        sharingContent = sharing
        closePicker.addItems(withTitles: [ui("Ask each time"), ui("Keep running in the menu bar"), ui("Quit NearClip on close")])
        closePicker.selectItem(at: closeBehavior.rawValue); closePicker.target = self; closePicker.action = #selector(changeCloseBehavior)
        closePicker.setAccessibilityLabel(ui("When the sharing window closes"))
        loginToggle = NSButton(checkboxWithTitle: ui("Start NearClip at login"), target: self, action: #selector(toggleLogin))
        loginToggle.state = !preview && SMAppService.mainApp.status == .enabled ? .on : .off
        relayToggle = NSButton(checkboxWithTitle: ui("Keep received clipboard items on this Mac"), target: self, action: #selector(toggleAppleRelay))
        relayToggle.state = preventAppleRelay ? .on : .off
        let all = NSButton(checkboxWithTitle: ui("Share the clipboard with all connected devices"), target: self, action: #selector(toggleGroup(_:)))
        all.state = groupClipboard ? .on : .off
        updateButton = button(ui("Check for Updates"), action: #selector(checkUpdates))
        autoUpdateToggle = NSButton(checkboxWithTitle: ui("Check for updates daily"), target: self, action: #selector(toggleAutomaticUpdates))
        autoUpdateToggle.state = (UserDefaults.standard.object(forKey: "automaticUpdateChecks") as? Bool ?? true) ? .on : .off
        idleInstallToggle = NSButton(checkboxWithTitle: ui("Install updates when idle"), target: self, action: #selector(toggleIdleInstall))
        idleInstallToggle.state = UserDefaults.standard.bool(forKey: "SUAutomaticallyUpdate") && autoUpdateToggle.state == .on ? .on : .off
        updateLabel.isHidden = true
        updateLabel.font = .systemFont(ofSize: 11); updateLabel.textColor = .secondaryLabelColor; updateLabel.maximumNumberOfLines = 3
        let language = NSPopUpButton()
        language.addItems(withTitles: ["English", "한국어"])
        language.selectItem(at: AppLanguage.current == "ko" ? 1 : 0)
        language.setAccessibilityLabel(ui("Language"))
        language.target = self
        language.action = #selector(changeLanguage(_:))
        languageHint.font = .systemFont(ofSize: 11)
        languageHint.textColor = .secondaryLabelColor
        languageHint.isHidden = true

        let general = column([
            label(ui("General"), size: 14, weight: .semibold),
            row([flexible(label(ui("Language"))), language]), languageHint,
            row([flexible(label(ui("When the sharing window closes"))), closePicker]),
            loginToggle
        ], spacing: 8)
        let updates = column([
            label(ui("Updates"), size: 14, weight: .semibold), autoUpdateToggle, idleInstallToggle,
            label(ui("NearClip waits for five idle minutes on each Mac and for file transfers to finish."), size: 11, color: .secondaryLabelColor),
            row([updateButton, button(ui("View Releases"), action: #selector(openReleases)), flexible(NSView())]), updateLabel
        ], spacing: 8)
        let clipboard = column([
            label(ui("Clipboard Privacy"), size: 14, weight: .semibold), all, relayToggle,
            label(ui("Stops Apple’s Universal Clipboard from sharing new items you receive through NearClip."), size: 11, color: .secondaryLabelColor),
            row([button(ui("Apple Clipboard Settings"), action: #selector(appleClipboardHelp)), flexible(NSView())])
        ], spacing: 8)
        preferencesForget = button(ui("Forget Selected Device…"), action: #selector(forgetPairing))
        let diagnostics = column([
            label(ui("Connection Diagnostics"), size: 14, weight: .semibold), peerVersionLabel, healthLabel,
            row([button(ui("Reconnect"), action: #selector(retry)), button(ui("Universal Control Guide"), action: #selector(universalControlHelp)), flexible(NSView())]),
            row([button(ui("Network Settings"), action: #selector(networkSettings)), button(ui("Keychain Help"), action: #selector(keychainHelp)), flexible(NSView())]),
            separator(), row([flexible(label(ui("Paired Mac"))), preferencesForget])
        ], spacing: 8)
        healthLabel.toolTip = ui("Round-trip time measures the input connection. NearClip keeps the last 60 samples in memory.")
        healthLabel.setAccessibilityHelp(healthLabel.toolTip)
        crashReminder = NSButton(checkboxWithTitle: ui("Show new crash reports in the menu bar"), target: self, action: #selector(toggleCrashReminder))
        crashReminder.state = !preview && UserDefaults.standard.object(forKey: Self.crashCutoffKey) is Date ? .on : .off
        crashReview = button(ui("Review Crash Report…"), action: #selector(reviewCrash))
        crashStatus.font = .systemFont(ofSize: 11)
        crashStatus.textColor = .secondaryLabelColor
        crashStatus.isHidden = true
        let reports = column([
            label(ui("Crash Reports"), size: 14, weight: .semibold), crashReminder,
            label(ui("Review the summary on this Mac before sharing it on GitHub."), size: 11, color: .secondaryLabelColor),
            row([crashReview, button(ui("Privacy Details…"), action: #selector(crashPrivacyDetails)), flexible(NSView())]), crashStatus
        ], spacing: 8)
        let permissionsPane = column([
            label(ui("Input Permissions"), size: 14, weight: .semibold), preferencesPermissions,
            row([button(ui("Accessibility"), action: #selector(accessibilitySettings)), button(ui("Input Monitoring"), action: #selector(inputSettings)), button(ui("Check Again"), action: #selector(recheckPermissions)), flexible(NSView())])
        ], spacing: 8)
        preferencesWindow = PreferencesWindow(pages: [
            (ui("General"), panel(column([general, separator(), updates]))),
            (ui("Shortcuts"), shortcutSettings()),
            (ui("Privacy"), panel(column([clipboard, separator(), reports]))),
            (ui("Connection"), panel(column([diagnostics, separator(), permissionsPane])))
        ])
        preferencesWindow.title += " · NearClip " + version + " (" + buildNumber + ")"
        preferencesWindow.delegate = self
        let storedSpeed = preview ? 1.0 : (UserDefaults.standard.object(forKey:"androidPointerSpeed") as? Double ?? 1.0)
        phone.speed = PhoneMovement.clamp(storedSpeed)
        let speed = NSSlider(value:phone.speed, minValue:0.25, maxValue:3, target:self, action:#selector(setPhoneSpeed(_:)))
        speed.isContinuous = true
        speed.setAccessibilityLabel(ui("Android pointer speed"))
        phoneSpeedValue.font = .monospacedDigitSystemFont(ofSize:12, weight:.regular)
        phoneSpeedValue.stringValue = String(format:"%.2f×",phone.speed)
        let phoneControlBtn = button(ui("Control Android"), action:#selector(controlAndroid))
        phoneControlBtn.controlSize = .small
        phoneControlBtn.bezelColor = .controlAccentColor
        let phoneDisconnectBtn = button(ui("Disconnect"), action:#selector(connectPhone))
        phoneDisconnectBtn.controlSize = .small
        phoneHint.font = .systemFont(ofSize: 11)
        phoneHint.textColor = .secondaryLabelColor
        phoneShortcutsSummary = label("", size: 11, color: .secondaryLabelColor)
        phoneShortcutsSummary.maximumNumberOfLines = 2
        syncPhoneShortcut()
        phoneOptionsButton = button(ui("Options ▸"), action: #selector(togglePhoneOptions(_:)))
        phoneOptionsButton.controlSize = .small
        phoneOptionsButton.setAccessibilityLabel(ui("Android controls and shortcuts"))
        phoneOptions = column([
            separator(),
            row([label(ui("Pointer speed"), size: 12, color: .secondaryLabelColor), flexible(speed), phoneSpeedValue]),
            phoneShortcutsSummary,
            row([flexible(NSView()), phoneDisconnectBtn])
        ], spacing: 8)
        phoneOptions.isHidden = true
        phoneControlRow = column([
            row([symbol("smartphone", size: 20), flexible(column([label("Android", size: 13, weight: .semibold), phoneHint], spacing: 3)),
                 phoneOptionsButton, phoneControlBtn]),
            phoneOptions
        ], spacing: 8)
        phoneControlRow.isHidden = true
        devicePanel = panel(column([trustedView, phoneControlRow], spacing: 14))
        bodyContent = column([column([devicePanel, discoveryView, unpairedView], spacing: 10), sharing], spacing: 12, flipped: true)
        bodyScroll = NSScrollView(); bodyScroll.drawsBackground = false
        bodyScroll.hasVerticalScroller = true; bodyScroll.autohidesScrollers = true
        bodyScroll.documentView = bodyContent
        bodyContent.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bodyContent.leadingAnchor.constraint(equalTo: bodyScroll.contentView.leadingAnchor),
            bodyContent.topAnchor.constraint(equalTo: bodyScroll.contentView.topAnchor),
            bodyContent.widthAnchor.constraint(equalTo: bodyScroll.contentView.widthAnchor)
        ])
        bodyHeight = bodyScroll.heightAnchor.constraint(equalToConstant: 260); bodyHeight.isActive = true
        let helpButton = button(ui("Help"), action: #selector(help)); helpButton.controlSize = .small

        let footer = row([flexible(statusSummary), helpButton])
        helpButton.title = ""
        helpButton.controlSize = .regular
        helpButton.bezelStyle = .helpButton
        helpButton.toolTip = ui("Help")
        helpButton.setAccessibilityLabel(ui("Help"))
        connectionNoticeRow = row([flexible(connectionHint), inlineNetworkSettings])
        connectionNoticeRow.alignment = .centerY
        let stack = column([heading, connectionNoticeRow, bodyScroll, footer], spacing: 14)
        mainStack = stack
        stack.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -16)
        ])
        rebuildDevices()
        root.layoutSubtreeIfNeeded()
    }
    private func shortcutSettings() -> NSView {
        restoreShortcutsButton = button(ui("Restore Defaults"), action: #selector(resetShortcuts))
        restoreShortcutsButton.controlSize = .small
        restoreShortcutsButton.setAccessibilityLabel(ui("Restore default shortcuts"))
        restoreShortcutsButton.isHidden = mouse.bindings == InputBindings() && phoneSwitchChord == Self.defaultPhoneSwitchChord
        let heading = row([flexible(label(ui("Keyboard Shortcuts"), size: 14, weight: .semibold)), restoreShortcutsButton])

        var rows: [NSView] = []
        var buttons: [NSButton] = []
        for action in ShortcutAction.allCases {
            let edit = button(mouse.bindings[action]?.label ?? ui("Off"), action: #selector(recordShortcut(_:)))
            edit.tag = action.rawValue
            edit.controlSize = .small
            edit.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            edit.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            buttons.append(edit)
            edit.setAccessibilityLabel(action.title)
            edit.setAccessibilityValue(mouse.bindings[action]?.spokenLabel ?? ui("Off"))
            edit.toolTip = ui("Click to change this shortcut.")
            bindingButtons[action] = edit
            if action == .bringBack { rows.append(separator()) }
            let line = row([flexible(label(action.title)), edit])
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
            rows.append(line)
        }
        let list = column(rows, spacing: 4)
        if let first = buttons.first {
            first.widthAnchor.constraint(greaterThanOrEqualToConstant: 78).isActive = true
            NSLayoutConstraint.activate(buttons.dropFirst().map { $0.widthAnchor.constraint(equalTo: first.widthAnchor) })
        }
        mappingPicker.target = self; mappingPicker.action = #selector(changeMapping)
        mappingPicker.controlSize = .small
        mappingLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        let mappingRow = row([flexible(mappingLabel), mappingPicker])
        phoneShortcutButton = button(phoneSwitchChord?.label ?? ui("Off"), action: #selector(recordPhoneShortcut(_:)))
        phoneShortcutButton.controlSize = .small
        phoneShortcutButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        phoneShortcutButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        phoneShortcutButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 78).isActive = true
        phoneShortcutButton.setAccessibilityLabel(ui("Switch to Android"))
        phoneShortcutButton.setAccessibilityValue(phoneSwitchChord?.spokenLabel ?? ui("Off"))
        phoneShortcutButton.toolTip = ui("Click to change this shortcut.")
        let androidSwitchRow = row([flexible(label(ui("Switch to Android"), size: 11)), phoneShortcutButton])
        androidSwitchRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        let androidPairs: [(String, String)] = [
            (ui("Nav & Clipboard"), "⌘1–4 · ⌘[ · ⌘A / ⌘C / ⌘X / ⌘V / ⌘Z"),
            (ui("Word & Line"), "⌥←→ / ⌥⌫ · ⌘←→ / ⌘⌫")
        ]
        let androidRows = androidPairs.map { title, keys in
            let k = label(keys, size: 11, color: .secondaryLabelColor)
            k.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            k.setContentHuggingPriority(.required, for: .horizontal)
            let line = row([flexible(label(title, size: 11)), k])
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
            return line
        }
        let androidTitle = label(ui("Android Shortcuts"), size: 12, weight: .semibold)
        let combinedCard = panel(column([mappingRow, separator(), androidTitle, androidSwitchRow] + androidRows, spacing: 5))
        return column([heading, panel(list), combinedCard], spacing: 8)
    }

    private func applyBindings(_ bindings: InputBindings) {
        mouse.bindings = bindings
        syncPhoneShortcut()
        if !preview, let data = try? JSONEncoder().encode(bindings) {
            UserDefaults.standard.set(data, forKey: InputBindings.preferenceKey)
        }
        for (action, button) in bindingButtons {
            button.title = bindings[action]?.label ?? ui("Off")
            button.setAccessibilityValue(bindings[action]?.spokenLabel ?? ui("Off"))
        }
        restoreShortcutsButton.isHidden = bindings == InputBindings() && phoneSwitchChord == Self.defaultPhoneSwitchChord
        refresh()
    }
    private func applyPhoneShortcut(_ chord: InputChord?) {
        phoneSwitchChord = chord
        if !preview, let data = try? JSONEncoder().encode(StoredPhoneShortcut(chord: chord)) {
            UserDefaults.standard.set(data, forKey: Self.phoneShortcutKey)
        }
        phoneShortcutButton?.title = chord?.label ?? ui("Off")
        phoneShortcutButton?.setAccessibilityValue(chord?.spokenLabel ?? ui("Off"))
        restoreShortcutsButton?.isHidden = mouse.bindings == InputBindings() && phoneSwitchChord == Self.defaultPhoneSwitchChord
        syncPhoneShortcut()
        refresh()
    }
    @objc private func resetShortcuts() {
        applyBindings(InputBindings())
        applyPhoneShortcut(Self.defaultPhoneSwitchChord)
    }

    @objc private func recordShortcut(_ sender: NSButton) {
        guard let action = ShortcutAction(rawValue: sender.tag) else { return }
        let dialog = NSAlert()
        dialog.messageText = action.title
        dialog.informativeText = ui("Press a key with Control, Option, or Command. Press Esc to cancel.")
        dialog.addButton(withTitle: ui("Cancel"))
        if action.optional { dialog.addButton(withTitle: ui("Turn off this shortcut")) }
        phoneShortcut.enable(false)
        mouse.suspend(.shortcutRecording)
        defer { mouse.resume(.shortcutRecording); syncPhoneShortcut() }
        var updated: InputBindings?
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, NSApp.modalWindow === dialog.window, event.window === dialog.window else { return event }
            guard !event.isARepeat else { return nil }
            let flags = event.modifierFlags
            let modifiers = flags.intersection([.control, .option, .shift, .command])
            // Let unmodified navigation/activation keys pass through so keyboard and VoiceOver
            // users can reach and activate "Turn off this shortcut" and "Cancel".
            if modifiers.isEmpty && [36, 48, 49, 76].contains(Int(event.keyCode)) {
                return event
            }
            if event.keyCode == 53 && modifiers.isEmpty {
                NSApp.stopModal(withCode: .cancel)
                return nil
            }
            guard let chord = InputChord.fromEvent(code: Int(event.keyCode), flags: UInt64(flags.rawValue)) else {
                let message = ui("Use a letter, number, arrow, or function key with Control, Option, or Command. Esc can also be combined with a modifier.")
                dialog.informativeText = message
                NSAccessibility.post(element: dialog.window, notification: .announcementRequested,
                                     userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
                return nil
            }
            guard let value = self.mouse.bindings.replacing(action, with: chord),
                  chord != self.phoneSwitchChord else {
                let message = ui("Another NearClip action uses this shortcut. Press a different combination.")
                dialog.informativeText = message
                NSAccessibility.post(element: dialog.window, notification: .announcementRequested,
                                     userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
                return nil
            }
            updated = value
            NSApp.stopModal(withCode: .OK)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        let response = dialog.runModal()
        if response == .alertSecondButtonReturn { updated = mouse.bindings.replacing(action, with: nil) }
        if let updated { applyBindings(updated) }
    }
    @objc private func recordPhoneShortcut(_ sender: NSButton) {
        let dialog = NSAlert()
        dialog.messageText = ui("Switch to Android")
        dialog.informativeText = ui("Press a key with Control, Option, or Command. Press Esc to cancel.")
        dialog.addButton(withTitle: ui("Cancel"))
        dialog.addButton(withTitle: ui("Turn off this shortcut"))
        phoneShortcut.enable(false)
        mouse.suspend(.shortcutRecording)
        defer { mouse.resume(.shortcutRecording); syncPhoneShortcut() }
        var picked: InputChord?
        var turnedOff = false
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, NSApp.modalWindow === dialog.window, event.window === dialog.window else { return event }
            guard !event.isARepeat else { return nil }
            let flags = event.modifierFlags
            let modifiers = flags.intersection([.control, .option, .shift, .command])
            if modifiers.isEmpty && [36, 48, 49, 76].contains(Int(event.keyCode)) {
                return event
            }
            if event.keyCode == 53 && modifiers.isEmpty {
                NSApp.stopModal(withCode: .cancel)
                return nil
            }
            guard let chord = InputChord.fromEvent(code: Int(event.keyCode), flags: UInt64(flags.rawValue)) else {
                let message = ui("Use a letter, number, arrow, or function key with Control, Option, or Command. Esc can also be combined with a modifier.")
                dialog.informativeText = message
                NSAccessibility.post(element: dialog.window, notification: .announcementRequested,
                                     userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
                return nil
            }
            if ShortcutAction.allCases.contains(where: { self.mouse.bindings[$0] == chord }) {
                let message = ui("Another NearClip action uses this shortcut. Press a different combination.")
                dialog.informativeText = message
                NSAccessibility.post(element: dialog.window, notification: .announcementRequested,
                                     userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
                return nil
            }
            picked = chord
            NSApp.stopModal(withCode: .OK)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        let response = dialog.runModal()
        if response == .alertSecondButtonReturn { turnedOff = true }
        if turnedOff { applyPhoneShortcut(nil) }
        else if let picked { applyPhoneShortcut(picked) }
    }
    @objc private func changeLanguage(_ sender: NSPopUpButton) {
        let language = sender.indexOfSelectedItem == 1 ? "ko" : "en"
        languageHint.isHidden = language == AppLanguage.current
        guard !preview else { return }
        UserDefaults.standard.set(language, forKey: AppLanguage.preferenceKey)
        UserDefaults.standard.set([language], forKey: "AppleLanguages")
    }

    private func separator() -> NSBox { let box = NSBox(); box.boxType = .separator; return box }
    private func inset(_ content: NSView) -> NSView {
        let view = NSView(); content.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 0),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: 0),
            content.topAnchor.constraint(equalTo: view.topAnchor, constant: 0),
            content.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -12)
        ])
        return view
    }
    private func applyPreviewState() {
        #if NEARCLIP_DIAGNOSTICS
        guard preview else { return }
        localAddress.stringValue = "my-mac.local:54321"
        if CommandLine.arguments.contains("--connected") || CommandLine.arguments.contains("--offline") {
            pairedName = "Studio MacBook Pro"; access = PairingAccess(hasTrustedPeer: true)
            pairedInputDevice = "B0000000-0000-0000-0000-000000000001"
        }
        if CommandLine.arguments.contains("--connected") { peers = ["Studio MacBook Pro"]; lastActivity = ui("Received text · 14:32:08") }
        if CommandLine.arguments.contains("--devices") {
            computers[code] = SavedComputer(name: "Studio MacBook Pro", device: UUID().uuidString, port: 0)
            let pc = "BBBB-BBBB-BBBB-BBBB-BBBB-BBBB-BBBB-BBBB"
            computers[pc] = SavedComputer(name: "Office PC", device: UUID().uuidString, port: 0)
            computers[pc]?.windows = true
            rebuildComputerMenu()
        }
        if CommandLine.arguments.contains("--nearby") {
            candidates = [("A1B20000-0000-0000-0000-000000000001", "Studio MacBook Pro"), ("C3D40000-0000-0000-0000-000000000002", "Design Mac mini")]
            rebuildDevices()
        }
        if CommandLine.arguments.contains("--advanced") { advanced = true }
        if CommandLine.arguments.contains("--invite") { access.open() }
        hasLocalAddress = true
        if CommandLine.arguments.contains("--paused") { enabled = false }
        if CommandLine.arguments.contains("--android-preview") {
            phoneControlRow.isHidden = false
            if CommandLine.arguments.contains("--phone-options") { togglePhoneOptions(phoneOptionsButton) }
        }
        if CommandLine.arguments.contains("--sharing") { mouseDetailsExpanded = true }
        if !peers.isEmpty {
            featurePeer = ConnectedPeer(device: "B0000000-0000-0000-0000-000000000001", name: peers[0], connection: UUID(), features: Set(SharingFeature.supported), appVersion: AppVersion.current)
            mouse.setPeer(featurePeer!.device, supportsKeyboard: true, supportsGestures: true)
            mouse.receive(MousePacket(kind: .availability, enabled: true, keyboardEnabled: true, switchAtPointer: true), from: featurePeer!.device)
        }
        if CommandLine.arguments.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        if CommandLine.arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        #endif
    }
    private static func localLANIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var best: (score: Int, address: String)?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ip = String(cString: buf)
            let octets = ip.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4, !(octets[0] == 169 && octets[1] == 254) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            let isRFC1918 = octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 192 && octets[1] == 168)
            let score = (isRFC1918 ? 0 : 10) + (name.hasPrefix("en") ? 0 : 5)
            if best == nil || score < best!.score { best = (score, ip) }
        }
        return best?.address
    }
    private func startPairing() {
        guard !preview else { return }
        let pairing = NearbyPairing(device: device, name: deviceName)
        pairing.onListening = { [weak self] port in
            self?.reservation = SyncPortReservation()
            self?.pairing?.syncPort = self?.reservation?.port
            let cachedHost = self?.cachedBonjourHostName
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let lan = AppDelegate.localLANIPv4Address()
                let bonjour = cachedHost ?? Host.current().name
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.access.isOpen, self.pairing?.listeningPort == port else { return }
                    if self.cachedBonjourHostName == nil, let bonjour { self.cachedBonjourHostName = bonjour }
                    if let lan {
                        self.localAddress.stringValue = "\(lan):\(port)"
                        self.localAddress.toolTip = bonjour.map { "\($0):\(port)" }
                    } else {
                        let fallback = bonjour ?? ui("This Mac’s IP address")
                        self.localAddress.stringValue = "\(fallback):\(port)"
                    }
                    self.hasLocalAddress = true; self.copyAddressButton?.isEnabled = true
                }
            }
        }
        pairing.onIdentity = { [weak self] id in self?.pendingDevice = id }
        pairing.onRoute = { [weak self] route in self?.pendingRoute = route }
        self.pairing = pairing
        pairing.onCandidates = { [weak self] candidates in
            guard let self else { return }
            self.candidates = candidates.map { ($0.device, $0.name) }
            if !candidates.isEmpty { self.networkNote = nil }
            self.rebuildDevices(); self.refresh()
        }
        pairing.onStatus = { [weak self] status in
            guard let self, self.verificationAlert == nil, self.peers.isEmpty else { return }
            self.networkNote = status; self.refresh()
        }
        pairing.onVerify = { [weak self] name, digits, reply in self?.verifyPairing(name: name, digits: digits, reply: reply) }
        pairing.onPaired = { [weak self] code, name in
            guard let self else { return }
            do {
                guard let id = self.pendingDevice else { throw CocoaError(.fileReadCorruptFile) }
                let previous = self.computers.filter { $0.value.device == id }.map(\.key)
                var next = self.computers.filter { $0.value.device != id }
                next[code] = SavedComputer(name: name, device: id, route: self.pendingRoute, port: self.reservation?.port ?? 0)
                if self.pairInput {
                    next[code]?.consent = try JSONEncoder().encode(InputConsent(peer: id, group: PairCode.group(code)))
                }
                if next.count > 1, self.mouse.side == .right {
                    next[code]?.layout = try JSONEncoder().encode(ScreenLayout(revision: 1, author: self.device, left: id, right: self.device))
                }
                try KeyStore.saveCodes(Array(next.keys))
                let obsolete = self.computers.isEmpty ? [self.code] : previous
                self.computers = next; self.storeProfile(code)
                for old in obsolete {
                    self.sessions.removeValue(forKey: old)?.stop(); self.storeProfile(old)
                }
                self.pendingRoute = nil; self.pendingDevice = nil
                self.completedPairing()
                // Stop accepting new requests without interrupting delivery of our confirmation.
                self.pairing?.endDiscovery()
                self.selectComputer(code)
                self.reservation = nil
                try self.startSession(code)
                self.refresh()
            } catch { self.alert(error.localizedDescription) }
        }
        pairing.onEnded = { [weak self] in
            guard let self else { return }
            if let sheet = self.verificationAlert { self.window.endSheet(sheet.window, returnCode: .abort) }
            if self.access.isOpen, let end = self.invitationEnds, end <= Date() {
                self.cancelDiscovery()
            }
            if !self.access.isOpen { self.pairing?.endDiscovery() }
            self.refresh()
        }
        if access.isOpen { pairing.start() }; refresh()
    }
    private func verifyPairing(name: String, digits: String, reply: @escaping (Bool) -> Void) {
        guard verificationAlert == nil, !files.busy, !dragImages.busy, mouse.draggedFileName == nil,
              receivePanel == nil, sendPanel == nil, window.attachedSheet == nil else {
            pairingLog.notice("pair_confirmation_deferred busy=true")
            pairingFeedback = ui("Finish the current transfer or dialog, then pair again.")
            reply(false)
            updateInvitationHint()
            return
        }
        pairingFeedback = nil
        pairingLog.notice("pair_confirmation_show active_input=\(self.mouse.active, privacy: .public)")
        // Return input locally before the approval sheet. Never let a remote click authorize a new device.
        mouse.suspend(.pairingConfirmation)
        if window.isMiniaturized { window.deminiaturize(nil) }
        showWindow()
        let dialog = NSAlert(); dialog.messageText = ui("Connect to %1$@?", "\(name)")
        dialog.informativeText = ui("Compare the six digits on both devices.\nConfirm on both to start sharing.")
        let number = NSTextField(labelWithString: String(digits.prefix(3)) + "  " + String(digits.suffix(3)))
        number.font = .monospacedDigitSystemFont(ofSize: 42, weight: .semibold)
        number.alignment = .center; number.frame = NSRect(x: 0, y: 0, width: 280, height: 65)
        let checkbox = NSButton(checkboxWithTitle: ui("Share Mouse & Keyboard"), target: nil, action: nil)
        checkbox.state = .on
        dialog.accessoryView = column([number, checkbox], spacing: 4)
        dialog.accessoryView?.frame.size = NSSize(width: 290, height: 94)
        dialog.addButton(withTitle: ui("Codes Match · Connect"))
        dialog.addButton(withTitle: ui("Cancel"))
        verificationAlert = dialog
        dialog.beginSheetModal(for: window) { [weak self] response in
            self?.verificationAlert = nil
            self?.mouse.resume(.pairingConfirmation)
            self?.pairingLog.notice("pair_confirmation_closed accepted=\(response == .alertFirstButtonReturn, privacy: .public)")
            self?.pairInput = checkbox.state == .on
            if response == .alertFirstButtonReturn {
                self?.networkNote = ui("Compare the code and confirm on the other device.")
            }
            reply(response == .alertFirstButtonReturn); self?.refresh()
        }
    }
    private func restartTransport() {
        guard !preview else { return }
        stopSessions(); peers = []; networkNote = nil; sync.connected = false
        updateFeaturePeer([])
        do {
            try startSession(code)
            for key in Array(computers.keys) where key != code { try startSession(key) }
            refresh()
        } catch { alert(error.localizedDescription) }
    }
    private func startSession(_ key: String) throws {
            let profile = computers[key]
            let transport = try LocalTransport(code: key, device: device, name: deviceName, port: profile?.port ?? 0)
            transport.expectedPeerDevice = profile?.device
            transport.selected = key == code
            transport.groupClipboard = groupClipboard
            transport.mayRestartLegacy = { [weak self] in self?.updateWorkInProgress == false }
            transport.onEntry = { [weak self] in self?.routeInput(key) }
            transport.onStandbyMouse = { [weak self, weak transport] packet in
                guard let self, let transport, self.sessions[key] === transport,
                      !transport.selected else { return }
                if packet.kind == .availability && packet.enabled == true { self.scheduleReplacement() }
                if packet.kind == .layout { self.refreshNeighbors() }
                guard self.mouse.relaying, self.relayPair?.target == key else { return }
                if packet.kind == .availability && (packet.enabled != true || packet.keyboardEnabled != true) {
                    self.mouse.endSession(reason: .disabled)
                } else { self.mouse.relayReply(packet) }
            }
            sessions[key] = transport
            if transport.selected { self.transport = transport }
            transport.onListening = { [weak self, weak transport] port in
                guard let self, let transport, self.sessions[key] === transport else { return }
                self.computers[key]?.port = port.rawValue; self.storeProfile(key)
            }
            if let peer = profile?.route {
                transport.setDirectPeer(peer)
                transport.onVerifiedRoute = { [weak self, weak transport] route in
                    guard let self, let transport, self.sessions[key] === transport, route.device == peer.device else { return }
                    self.computers[key]?.route = route; self.storeProfile(key)
                }
            }
            transport.clockProvider = { [weak self] in self?.sync.clock ?? 0 }
            transport.onClock = { [weak self] clock in self?.sync.observe(clock: clock) }
            transport.onPeers = { [weak self, weak transport] names in
                guard let self, let transport, self.sessions[key] === transport else { return }
                if let name = names.first, self.computers[key]?.name != name {
                    self.computers[key]?.name = name; self.storeProfile(key)
                }
                self.rebuildComputerMenu()
                if self.transport === transport { self.updateConnectedMacs(names) }
                else if self.groupClipboard { self.sync.connected = self.sessions.values.contains { $0.peerCount > 0 } }
                self.scheduleReplacement()
            }
            transport.onPeerDetails = { [weak self, weak transport] peers in
                guard let self, let transport, self.sessions[key] === transport else { return }
                if let peer = peers.first, peer.features.contains("windows-keys-v1"), self.computers[key]?.windows != true {
                    self.computers[key]?.windows = true; self.storeProfile(key); self.refreshMapping(); self.refreshRelay()
                }
                if self.mouse.relaying, self.relayPair?.target == key, peers.first?.inputReady != true {
                    self.mouse.endSession(reason: .connectionChanged)
                }
                if self.transport === transport { self.updateFeaturePeer(peers) }
                else if peers.first?.inputReady == true { self.standby(key) }
            }
            transport.onMetrics = { [weak self] peer, health in
                guard let self, self.featurePeer?.device == peer else { return }
                self.inputHealth = health; self.files.observeInput(health.rttMS); self.updateHealthUI()
            }
            transport.onInputBatch = { [weak self] active in self?.mouse.setInputBatch(active) }
            transport.onFeature = { [weak self] peer, packet in
                guard let self, peer == self.featurePeer?.device else { return }
                if let receipt = packet.dropReceipt {
                    if self.outgoingReceipts.finish(receipt.id) {
                        switch receipt.outcome {
                        case .appAccepted, .savedToFolder: self.fileNotice(nil)
                        case .appDeclined: self.fileNotice(ui("Drop declined. Drag again on the receiving Mac."))
                        case .noTarget: self.fileNotice(ui("No drop target. Try a Finder folder."))
                        case .transferFailed: self.fileNotice(ui("File transfer failed. Try again."))
                        case .unconfirmed: self.fileNotice(ui("Drop unconfirmed. Check the other Mac."))
                        }
                        self.dropLog.notice("peer_drop_result id=\(receipt.id.uuidString, privacy: .public) outcome=\(receipt.outcome.rawValue, privacy: .public)")
                    }
                    return
                }
                if let query = packet.idleUpdate { self.receiveIdleQuery(query, from: peer); return }
                if let image = packet.dragImage {
                    if image.kind == .offer && (!self.enabled || !self.mouse.isReceivingDrop(image.id) || self.mouse.draggedFileName != image.name || self.preparedDrop != nil) {
                        self.transport?.sendFeature(FeaturePacket(dragImage: FilePacket(kind: .cancel, id: image.id)), to: peer)
                    } else { self.dragImages.receive(image, from: peer) }
                }
                if let file = packet.file {
                    if self.enabled { self.files.receive(file, from: peer) }
                    else if file.kind == .offer { self.transport?.sendFeature(FeaturePacket(file: FilePacket(kind: .cancel, id: file.id)), to: peer) }
                }
                if var mouse = packet.mouse {
                    mouse.flags = ModifierMap.flags(mouse.flags, index: self.incomingMap)
                    self.mouse.receive(mouse, from: peer)
                }
                if let keyboard = packet.keyboard { self.mouse.receiveKeyboard(ModifierMap.apply(keyboard, index: self.incomingMap), from: peer) }
                if let gesture = packet.gesture { self.mouse.receiveGesture(gesture, from: peer) }
            }
            transport.onClip = { [weak self, weak transport] clip in
                guard let self, let transport, self.sessions[key] === transport, self.enabled, self.remember(clip.id) else { return }
                self.sync.receive(clip)
            }
            transport.onStatus = { [weak self, weak transport] note in
                guard let self, let transport, self.transport === transport, self.verificationAlert == nil, self.pairing?.busy != true else { return }
                self.networkNote = note; self.refresh()
            }
            transport.start()
    }
    private func presentAtLaunch(afterIdleUpdate: Bool) {
        if access.needsInitialSetup && !afterIdleUpdate {
            showWindow()
        }
    }

    private func completedPairing() {
        access.didPair()
        discoveryDeadline?.invalidate()
    }

    private func updateConnectedMacs(_ names: [String]) {
        peers = names
        if !names.isEmpty {
            selectionGraceUntil = 0
            recovery?.cancel(); recovery = nil
            if let group = try? PairCode.group(code), recentGroups.first != group {
                recentGroups.removeAll { $0 == group }
                recentGroups.insert(group, at: 0)
                recentGroups = Array(recentGroups.prefix(64))
            }
        }
        sync?.connected = !names.isEmpty || (groupClipboard && sessions.values.contains { $0.peerCount > 0 })
        if let name = names.first {
            networkNote = nil
            pairedName = name

            access.didAuthenticate()
            if !access.isOpen { pairing?.endDiscovery() }

        }
        refresh()
    }

    private func refresh() {
        guard !terminating else { return }
        let busy = pairing?.busy ?? false
        cancelButton?.isHidden = !busy; addressButton?.isEnabled = !busy
        pauseButton?.title = enabled ? ui("Pause") : ui("Resume")
        sendButton?.isEnabled = enabled && !peers.isEmpty
        menuSend?.isEnabled = enabled && !peers.isEmpty
        let text: String
        if busy { text = ui("Compare the codes") }
        else if !enabled { text = ui("Sharing paused") }
        else if !peers.isEmpty { text = ui("Connected") }
        else if access.hasTrustedPeer { text = ui("Waiting for your Mac") }
        else { text = access.isOpen ? ui("Connect a nearby Mac") : ui("No paired Mac") }
        statusLabel.stringValue = text
        statusLabel.textColor = .labelColor
        statusIcon?.image = NSImage(systemSymbolName: busy ? "number.circle" : (!enabled ? "pause.circle" : (peers.isEmpty ? "circle.dotted" : "checkmark.circle.fill")), accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
        statusIcon?.contentTintColor = !peers.isEmpty && enabled ? .controlAccentColor : .secondaryLabelColor
        if !enabled { activityLabel.stringValue = ui("Sharing is paused. After you resume, copy something new to share it.") }
        else if busy { activityLabel.stringValue = ui("Confirm the connection to start sharing.") }
        else if !peers.isEmpty { activityLabel.stringValue = lastActivity }
        else { activityLabel.stringValue = ui("Text and images sync after you connect.") }
        connectionHint.isHidden = (!peers.isEmpty && !busy) || (!access.isOpen && !access.hasTrustedPeer)
        connectionNoticeRow?.isHidden = connectionHint.isHidden
        connectionHint.stringValue = networkNote ?? (busy ? ui("Compare the six digits on both Macs.") : ui("Open NearClip on the other Mac and join the same network."))
        inlineNetworkSettings?.isHidden = connectionHint.isHidden || networkNote != NetworkNotice.localNetworkDenied.message
        sharingActions?.isHidden = !access.hasTrustedPeer && peers.isEmpty
        sharingContent?.isHidden = (!access.hasTrustedPeer && peers.isEmpty)
        updateInvitationHint()
        if !access.isOpen && phone.inline { phone.stop() }
        discoveryView?.isHidden = !access.isOpen
        trustedView?.isHidden = !access.hasTrustedPeer
        devicePanel?.isHidden = !access.hasTrustedPeer && phoneControlRow?.isHidden != false
        addDeviceBtn?.isHidden = access.isOpen || !access.hasTrustedPeer
        unpairedView?.isHidden = access.isOpen || access.hasTrustedPeer
        advancedView?.isHidden = !advanced
        advancedButton?.title = advanced ? ui("Hide Connection Help ▴") : ui("Connection Help ▾")
        cancelButton?.isHidden = access.needsInitialSetup && !busy
        cancelButton?.title = busy ? ui("Cancel Connection") : ui("Stop Searching")
        copyAddressButton?.isEnabled = hasLocalAddress && access.isOpen
        peerLabel.stringValue = peers.first ?? pairedName ?? ui("Saved Mac")
        peerDetail.isHidden = false
        peerDetail.stringValue = peers.isEmpty ? ui("Waiting to reconnect") : ui("Selected")
        menuFind?.isHidden = !peers.isEmpty || !access.hasTrustedPeer
        for view in deviceList?.arrangedSubviews ?? [] {
            (view as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton }.forEach { $0.isEnabled = !busy }
        }
        updateSharingUI()
        updateStatusBarIcon()
        updateWindowSize()
        let menuText: String
        if busy { menuText = text }
        else if let peer = peers.first { menuText = ui(enabled ? "Connected · %1$@" : "Paused · %1$@", peer) }
        else if access.hasTrustedPeer { menuText = ui("Offline · %1$@", pairedName ?? ui("Saved Mac")) }
        else { menuText = ui("No paired Mac") }
        menuStatus?.title = menuText
        menuConnectionIssue?.title = networkNote ?? ""
        menuConnectionIssue?.isHidden = !peers.isEmpty || !access.hasTrustedPeer || networkNote == nil
        menuPair?.title = access.hasTrustedPeer ? ui("Add Device…") : ui("Pair a Device…")
        rebuildComputerMenu()
        menuForget?.isHidden = !access.hasTrustedPeer
        menuForget?.isEnabled = access.hasTrustedPeer && !busy && !confirmingForget
        preferencesForget?.isEnabled = menuForget?.isEnabled ?? false
        menuToggle?.image = NSImage(systemSymbolName: enabled ? "pause.circle" : "play.circle", accessibilityDescription: nil)
        menuToggle?.title = enabled ? ui("Pause Sharing") : ui("Resume Sharing")
        toggle?.state = enabled ? .on : .off
        statusItem?.button?.toolTip = "NearClip · " + (transferTooltip ?? menuText)
        statusItem?.button?.setAccessibilityLabel("NearClip · " + (transferTooltip ?? menuText))
    }
    @objc private func showWindow() {
        if headlessDiagnostics {
            NSApp.setActivationPolicy(.accessory)
            window?.setFrameOrigin(NSPoint(x: -10000, y: -10000)); window?.orderFront(nil)
            updateWindowSize(force: true)
        } else {
            NSApp.setActivationPolicy(.regular); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            updateWindowSize(force: true)
        }
    }
    private func rebuildDevices() {
        guard let deviceList else { return }
        for view in deviceList.arrangedSubviews { deviceList.removeArrangedSubview(view); view.removeFromSuperview() }
        if candidates.isEmpty {
            let empty = column([
                label(ui("Open NearClip on the other computer"), size: 13, weight: .medium),
                label(ui("Windows: Open NearClip and select this Mac. If it’s missing, enter the address below on the PC.\nMac: Choose Add Device on the other Mac."), size: 11, color: .secondaryLabelColor)
            ], spacing: 6)
            deviceList.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: deviceList.widthAnchor).isActive = true
        }
        for candidate in candidates {
            let name = label(candidate.name, size: 13, weight: .medium)
            name.maximumNumberOfLines = 1; name.lineBreakMode = .byTruncatingTail
            let pc = pairing?.isPC(candidate.device) == true
            let identity = label(pc ? ui("Windows · Select this Mac on the PC") : "Mac · " + candidate.device.prefix(4), size: 11, color: .secondaryLabelColor)
            identity.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            if pc {
                let item = row([symbol("desktopcomputer", size: 22), flexible(column([name, identity], spacing: 3))])
                item.heightAnchor.constraint(equalToConstant: 54).isActive = true
                deviceList.addArrangedSubview(item); item.widthAnchor.constraint(equalTo: deviceList.widthAnchor).isActive = true
                continue
            }
            let connect = button(ui("Connect"), action: #selector(connectNearby(_:)))
            connect.identifier = NSUserInterfaceItemIdentifier(candidate.device)
            connect.setAccessibilityLabel(ui("Connect to %1$@", candidate.name))
            let item = row([symbol("laptopcomputer", size: 22), flexible(column([name, identity], spacing: 3)), connect])
            item.heightAnchor.constraint(equalToConstant: 54).isActive = true
            deviceList.addArrangedSubview(item); item.widthAnchor.constraint(equalTo: deviceList.widthAnchor).isActive = true
        }
    }
    private func updateWindowSize(force: Bool = false) {
        guard let bodyContent, let window, force || window.isVisible else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        let naturalHeight = ceil(bodyContent.fittingSize.height)
        let fixedHeight = mainStack.fittingSize.height - bodyHeight.constant + 34
        let available = min(820, (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 850)
        bodyHeight.constant = min(naturalHeight, max(180, available - fixedHeight - 42))
        window.contentView?.layoutSubtreeIfNeeded()
        let contentHeight = ceil(mainStack.fittingSize.height + 34)
        if abs((window.contentView?.bounds.height ?? 0) - contentHeight) > 1 {
            var frame = window.frame
            let newHeight = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 480, height: contentHeight)).height
            frame.origin.y += frame.height - newHeight; frame.size.height = newHeight
            if !headlessDiagnostics, let screen = window.screen ?? NSScreen.main { frame.origin.y = max(screen.visibleFrame.minY, min(frame.origin.y, screen.visibleFrame.maxY - newHeight)) }
            let shouldAnimate = window.isVisible && !headlessDiagnostics && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            window.setFrame(frame, display: true, animate: shouldAnimate)
        }
    }
    @objc private func toggleAdvanced() { advanced.toggle(); refresh() }
    @objc private func pairMac() {
        showWindow()
        if !access.isOpen { openDiscovery() }
    }
    @objc private func openDiscovery() {
        access.open(); advanced = false; networkNote = nil; hasLocalAddress = false
        pendingDevice = nil; pendingRoute = nil
        localAddress.stringValue = ui("Getting address…")
        renewInvitation()
        if !preview { pairing?.start() }
        refresh()
    }
    private func updateInvitationHint() {
        if let pairingFeedback { pairingHint.stringValue = pairingFeedback; return }
        if let end = invitationEnds, access.isOpen {
            let seconds = max(0, Int(ceil(end.timeIntervalSinceNow)))
            pairingHint.stringValue = ui("%1$@ left · Confirm only if the six digits match.", String(format: "%d:%02d", seconds / 60, seconds % 60))
        } else {
            pairingHint.stringValue = ui("Confirm only if the six digits match on both devices.")
        }
    }
    private func renewInvitation() {
        pairingFeedback = nil
        discoveryDeadline?.invalidate()
        invitationEnds = access.needsInitialSetup ? nil : Date().addingTimeInterval(120)
        pairing?.invitationDeadline = invitationEnds
        guard invitationEnds != nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, self.access.isOpen, let end = self.invitationEnds else { timer.invalidate(); return }
            if Date() >= end {
                // The listener rejects new arrivals. An active comparison has its own 120-second timeout.
                if self.pairing?.busy == true {
                    timer.invalidate()
                    self.pairingHint.stringValue = ui("Finish comparing the codes on both devices.")
                } else { self.cancelDiscovery() }
            } else { self.updateInvitationHint() }
        }
        discoveryDeadline = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    @objc private func searchAgain() {
        guard access.isOpen, pairing?.busy != true else { return }
        renewInvitation()
        pairing?.start()
        pairing?.refreshDiscovery()
        updateInvitationHint()
    }
    @objc private func cancelDiscovery() {
        if phone.inline { phone.stop() }
        // A first-time user can cancel a handshake and keep discovering.
        if access.needsInitialSetup { pairing?.cancel(); pendingRoute = nil; refresh(); return }
        access.close(); discoveryDeadline?.invalidate(); pairing?.stop(); reservation = nil
        pendingRoute = nil; networkNote = nil; hasLocalAddress = false; refresh()
    }
    @objc private func connectNearby(_ sender: NSButton) {
        guard !preview, access.isOpen, let selected = sender.identifier?.rawValue else { return }
        pendingRoute = nil; pairing?.connect(device: selected); refresh()
    }
    @objc private func connectAddress() {
        guard !preview, access.isOpen, pairing?.busy == false else { return }
        let dialog = NSAlert(); dialog.messageText = ui("Connect by Address")
        dialog.informativeText = ui("Enter the other Mac’s hostname or IP address and port.\nExample: my-mac.local:54321")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        field.placeholderString = ui("host:port"); dialog.accessoryView = field
        dialog.addButton(withTitle: ui("Request Connection")); dialog.addButton(withTitle: ui("Cancel"))
        dialog.layout()
        dialog.window.initialFirstResponder = field
        dialog.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                let address = try ConnectionAddress(field.stringValue)
                self.pendingRoute = nil
                self.pairing?.connectDirect(host: address.host, port: address.port); self.refresh()
            } catch { self.alert(error.localizedDescription) }
        }
    }
    @objc private func newCode() {
        do {
            let incoming = try PairCode.create()
            if !preview {
                let forgotten = code
                let remaining = computers.keys.filter { $0 != forgotten }
                try KeyStore.saveCodes(remaining.isEmpty ? [incoming] : remaining)
                computers.removeValue(forKey: forgotten); storeProfile(forgotten)
                sessions.removeValue(forKey: forgotten)?.stop()
                if let next = remaining.sorted().first {
                    cancelDiscovery(); selectComputer(next)
                    if enabled { toggleSharing() }; return
                }
                UserDefaults.standard.removeObject(forKey: "selectedGroup")
                UserDefaults.standard.set(true, forKey: "previouslyPaired")
                UserDefaults.standard.removeObject(forKey: "directPeer")
                UserDefaults.standard.removeObject(forKey: "pairedMacName")
                UserDefaults.standard.removeObject(forKey: "pairedMacDeviceID")
                AppFileDrop.clearAllDropCache()
            }
            clearTransfers(); mouse.stop(); code = incoming; pendingRoute = nil; pairedName = nil; pairedDevice = nil; pairedInputDevice = nil
            access = PairingAccess(hasTrustedPeer: false, previouslyPaired: true)
            discoveryDeadline?.invalidate()
            pairing?.stop(); pairing?.invitationDeadline = nil
            sync?.resetSession(); peers = []
            lastActivity = ui("Pairing removed.")
            restartTransport(); refresh()
        } catch { alert(error.localizedDescription) }
    }
    @objc private func sendNow() {
        guard !preview else { return }
        guard enabled, sync.connected else { lastActivity = ui("Resume sharing and connect a Mac first."); refresh(); return }
        sync.poll(force: true)
    }
    @objc private func toggleSharing() {
        enabled.toggle();
        sync?.enabled = enabled
        if !enabled {
            phone.stop()
            for session in sessions.values { session.cancelClipboard() }
            switching = true; mouse?.stop(); switching = false
            discardPreparedDrop()
            dragImages.cancel()
            appDrop = nil; approvedDropDirectory = nil; fileDestination = nil
            clearTransfers()
        }
        if enabled, hasConsent(code) {
            if featurePeer?.inputReady != true { restoreInputChoice() }
            else if !mouse.enabled { try? mouse.setEnabled(true) }
        }
        for key in sessions.keys { standby(key) }
        if !preview { UserDefaults.standard.set(enabled, forKey: "enabled") }
        refresh()
    }
    @objc private func retry() {
        if resumeAfterSleepIfNeeded() { refresh(); return }
        phone.resumeSaved()
        if sessions.isEmpty { restartTransport() } else { for session in sessions.values { session.reconnectNow(refreshDiscovery: true) } }
        if access.isOpen { searchAgain() }
        refresh()
    }
    @objc private func willSleep() { phone.pauseForSleep();
        awaitingWake = true
        mouse?.suspend(.sleep); files.disconnected(); sync?.stop(); stopSessions(); pairing?.stop(); sync?.connected = false
    }
    // A stopped transport ignores reconnectNow(). Whichever wake signal comes
    // first restarts it once, without clearing screen-lock or session guards.
    @discardableResult private func resumeAfterSleepIfNeeded() -> Bool {
        guard awaitingWake, !terminating else { return false }
        awaitingWake = false
        sync?.baseline(); sync?.start(); restartTransport(); mouse?.reconcileSuspensions(); mouse?.resume(.sleep)
        phone.resumeSaved()
        if access.isOpen { pairing?.start() }
        return true
    }
    @objc private func didWake() { resumeAfterSleepIfNeeded(); phone.resumeSaved() }
    @objc private func displaySlept() { phone.pauseForSleep(); mouse?.suspend(.displaySleep) }
    @objc private func displayWoke() { resumeAfterSleepIfNeeded(); phone.resumeSaved(); mouse?.reconcileSuspensions(); mouse?.resume(.displaySleep) }
    @objc private func sessionDeactivated() { phone.pauseForSleep(); mouse?.suspend(.inactiveSession) }
    @objc private func sessionActivated() { resumeAfterSleepIfNeeded(); phone.resumeSaved(); mouse?.reconcileSuspensions(); mouse?.resume(.inactiveSession) }
    @objc private func screenLocked() { phone.pauseForSleep(); mouse?.suspend(.screenLock) }
    @objc private func screenUnlocked() { resumeAfterSleepIfNeeded(); phone.resumeSaved(); mouse?.reconcileSuspensions(); mouse?.resume(.screenLock) }
    @objc private func accessibilityDisplayChanged() {
        updateSharingUI()
        arrangement.needsDisplay = true
    }
    @objc private func copyAddress() {
        guard !preview, hasLocalAddress else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(localAddress.stringValue, forType: .string)
    }
    #if NEARCLIP_DIAGNOSTICS
    private func lifecycleSmoke() {
        func require(_ value: Bool, _ text: String) {
            guard value else { print("FAIL: " + text); fflush(stdout); exit(1) }
            print("PASS: " + text)
        }
        require(computerMenu.menu === statusItem.menu, "device switching is one menu away")
        require(menuPair.menu !== statusItem.menu && menuForget.menu === menuPair.menu && relayMenu?.menu === menuPair.menu, "pairing, relay and removal stay in Devices")
        require(statusItem.menu?.items.contains(where: { $0.action == #selector(quit) }) == true, "menu bar exposes quit")
        let original = code
        let pcCode = "BBBB-BBBB-BBBB-BBBB-BBBB-BBBB-BBBB-BBBB"
        let board = NSPasteboard.withUniqueName()
        sync = ClipboardSync(board: board, device: device)
        computers[original] = SavedComputer(name: "Desk Mac", device: UUID().uuidString, port: 0)
        computers[pcCode] = SavedComputer(name: "Windows PC", device: UUID().uuidString, port: 0)
        computers[pcCode]?.windows = true
        selectComputer(pcCode)
        require(incomingMap == 1 && extraDevices.arrangedSubviews.count == 1, "Windows mapping is automatic and the second device is visible")
        require(!extraDevices.isHidden, "offline computers stay visible")
        mouseDetailsExpanded = true
        refreshNeighbors()
        require(!neighborScroll.isHidden && neighborStack.arrangedSubviews.count == 3, "layout includes both saved peers and this Mac")
        require(neighborStack.arrangedSubviews.compactMap { $0 as? NeighborButton }.allSatisfy { !$0.isEnabled }, "offline layout targets cannot take control")
        mouseDetailsExpanded = false
        let choice = NSMenuItem()
        choice.representedObject = try? PairCode.group(original)
        choice.tag = 3
        setMapping(choice)
        require(code == pcCode && computers[original]?.mapping == 2 && incomingMap == 1, "editing another computer leaves the current connection intact")
        choice.tag = 0
        setMapping(choice)
        require(computers[original]?.mapping == nil, "automatic mapping can be restored per device")
        mappingPicker.selectItem(at: 4); changeMapping()
        require(incomingMap == 3, "the mapping picker updates the active peer")
        require(computerMenu.submenu?.items.count == 2 && computerMenu.submenu?.items.first(where: { $0.state == .on })?.title.hasPrefix("Windows PC") == true, "only the selected Windows PC has a checkmark")
        selectComputer(original)
        require(incomingMap == 0 && computers[pcCode]?.mapping == 3, "custom mapping stays with its computer")
        require(pairedName == "Desk Mac" && computers.count == 2 && computerMenu.submenu?.items.first(where: { $0.state == .on })?.title.hasPrefix("Desk Mac") == true, "switching back preserves both devices")
        computers = [:]; pairedName = nil; pairedDevice = nil; pairedInputDevice = nil; sync = nil
        board.releaseGlobally(); refresh()
        require(edgeIndicator.isNonInteractive, "edge indicator cannot take keyboard focus or intercept clicks")
        if let screen = NSScreen.screens.first, let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            let bounds = CGDisplayBounds(display)
            for side in [ScreenSide.left, .right] {
                fileEdge.present(at: CGPoint(x: bounds.midX, y: bounds.midY), side: side)
                require(fileEdge.frame.minY == screen.frame.minY && fileEdge.frame.maxY == screen.frame.maxY &&
                        (side == .left ? fileEdge.frame.minX == screen.frame.minX : fileEdge.frame.maxX == screen.frame.maxX),
                        "a diagonal file drag can reach the full shared edge")
                fileEdge.orderOut(nil)
            }
        }
        require(NSApp.mainMenu?.items.first?.submenu?.items.contains(where: { $0.keyEquivalent == "q" }) == true, "Command-Q is installed in app menu")
        toggleSharing(); require(!enabled && statusLabel.stringValue == ui("Sharing paused"), "pause updates visible state")
        toggleSharing(); require(enabled, "resume updates sharing state")
        require(mouseDetails.isHidden, "mouse details start collapsed on the main screen")
        showSharing(); require(mouseDetails.window === layoutWindow && layoutWindow.isVisible && !mouseDetails.isHidden && fileButton.superview != nil, "file and mouse controls are reachable without tabs")
        toggleMouseDetails(); require(mouseDetails.isHidden, "mouse arrangement can collapse independently")
        toggleMouseDetails()
        directDrop = true
        fileStatus("Sending test image", progress: 0.5, busy: true)
        require(fileProgress.isHidden && fileActions.isHidden, "short drop stays quiet")
        fileStatus("Sent", progress: 1, busy: false)
        require(progressDelay == nil && fileProgress.isHidden && fileLabel.stringValue == Self.fileHint, "completed drop never flashes a progress bar")
        let offer = FilePacket(kind: .offer, id: UUID(), name: "preview.png", size: 1)
        do {
            let image = try PreparedDragFile(offer: offer)
            try Data([0]).write(to: image.transferURL)
            defer { try? FileManager.default.removeItem(at: image.url.deletingLastPathComponent()) }
            preparedDrop = image
            let outside = CGPoint(x: -100000, y: -100000)
            require(releaseFileDrop(id: offer.id, name: "preview.png", at: outside),
                    "an unresolved image drop keeps its pending transfer")
            dragImages.onComplete?(image.transferURL)
            require(receivedFile == image.url && !retryFile.isHidden && receivePanel == nil && !files.busy,
                    "an unresolved image can be retried locally without opening a save sheet")
        } catch { require(false, "prepare synthetic drop") }
        let testURL = URL(fileURLWithPath: "/synthetic/drop.png")
        files.onComplete?(testURL)
        require(receivedFile == nil && revealButton.isHidden, "direct folder drops finish quietly")
        files.onComplete?(testURL)
        require(receivedFile == testURL && !revealButton.isHidden, "manual saves keep Show in Finder")
        fileStatus("Receiving", progress: 0.25, busy: true); progressDelay?.fire()
        require(!fileProgress.isHidden && !fileCancel.isHidden && fileProgress.doubleValue == 0.25, "long transfer exposes progress and cancellation")
        require(progressPercent == 25 && menuTransfer?.title.hasSuffix("25%") == true && statusItem.button?.image?.isTemplate == true, "menu ring and text show confirmed progress")
        fileStatus("Cancelled", progress: nil, busy: false)
        require(progressPercent == nil && menuTransfer?.isHidden == true && menuFileNotice?.title == "Cancelled", "failure restores idle icon and retains a menu explanation")
        require(fileProgress.isHidden && fileActions.isHidden && fileLabel.stringValue == "Cancelled", "failed transfer clears progress and keeps its explanation")
        finishAppDrop(accepted: false, url: testURL)
        require(receivedFile == testURL && !retryFile.isHidden && fileActions.isHidden && retryFile.pathItems.count == 1, "retry shows only the draggable filename in the Files card")
        if let leaf = retryFile.pathItems.last {
            require(leaf.url == testURL && pathControl(retryFile, shouldDrag: leaf, with: .init(name: .drag)), "retry drag offers the received URL")
        }
        finishAppDrop(accepted: true, url: testURL)
        require(receivedFile == nil && retryFile.isHidden && fileProgress.isHidden && fileActions.isHidden && fileLabel.stringValue == Self.fileHint, "accepted app drop leaves the file card idle")
        if let staged = PreparedDragFile(fileNamed: "reconnected.zip", id: UUID()) {
            defer { try? FileManager.default.removeItem(at: staged.url.deletingLastPathComponent()) }
            staged.releaseForTransfer()
            let file = FilePacket(kind: .offer, id: staged.id, name: "reconnected.zip", size: 3, bulk: true, resumable: true)
            require(staged.consumeTransferOffer(file), "a released archive accepts a resumable offer")
            releasedStage = staged
            preparedDrop = staged
            discardPreparedDrop()
            let payload = Data([1, 2, 3])
            try? payload.write(to: staged.transferURL)
            files.onComplete?(staged.transferURL)
            require(releasedStage == nil && receivedFile == staged.url && !retryFile.isHidden &&
                    (try? Data(contentsOf: staged.url)) == payload, "reconnected archive is available for retry without replaying a drop")
            finishAppDrop(accepted: true, url: staged.url)
        } else { require(false, "prepare archive for a reconnected app drop") }
        require(!mouse.enabled, "mouse capture starts disabled")
        try? mouse.setEnabled(true)
        toggleMouseDetails(); require(mouse.enabled && mouseDetails.isHidden, "collapsing setup does not revoke enabled mouse sharing")
        toggleMouseDetails(); toggleSharing()
        require(!mouse.enabled && !enabled, "global pause revokes mouse capture")
        toggleSharing()
        // Exercise arrangement gestures through AppKit events without posting
        // system input. A synthetic peer verifies the actual layout callbacks.
        let other = MouseSharing(local: "arrangement-peer", native: false)
        other.setPeer(device)
        let originalSend = mouse.send
        mouse.send = { [weak other] _, packet, reply in other?.receive(packet, from: self.device); reply(true) }
        updateFeaturePeer([ConnectedPeer(device: "arrangement-peer", name: "Test Mac", connection: UUID(), features: Set(SharingFeature.supported))])
        try? mouse.setEnabled(true)
        var recoveryPeer = featurePeer!
        recoveryPeer.appVersion = AppVersion.current; recoveryPeer.inputReady = false
        updateFeaturePeer([recoveryPeer])
        require(!mouse.enabled && mouse.sharingRequested && mouseToggle.state == .on && mouseToggle.isEnabled,
                "input outage retains consent and allows explicit stop while clipboard peer remains")
        require(menuMouseToggle.isEnabled && menuMouseToggle.state == .on, "menu bar can revoke input consent during channel recovery")
        require(inputStatusLabel.stringValue == ui("Reconnecting"), "main window identifies input recovery separately from clipboard connectivity")
        require(fileButton.isEnabled && peerVersionLabel.stringValue.contains(ui("Builds match")), "input outage preserves file controls and reports matched versions")
        setMouseSharing(false)
        require(inputStatusLabel.stringValue == ui("Off"), "main window shows the explicit off choice during a transport outage")
        require(!mouse.sharingRequested && mouseToggle.state == .off && mouseToggle.isEnabled && menuMouseToggle.isEnabled,
                "turning sharing off during recovery keeps both enable controls available")
        toggleMouseFromMenu()
        require(mouse.sharingRequested && !mouse.enabled && mouse.peer == nil && mouseToggle.state == .on,
                "menu enable during recovery records consent without capturing input")
        require(mouseHint.stringValue.contains(ui("when input reconnects")), "pending input choice is distinguished from active sharing")
        setMouseSharing(false)
        recoveryPeer.inputReady = true; recoveryPeer.inputSession = UUID()
        updateFeaturePeer([recoveryPeer])
        require(!mouse.enabled && !mouse.sharingRequested, "revoked pending choice stays off when input reconnects")
        recoveryPeer.inputReady = false
        updateFeaturePeer([recoveryPeer])
        mouseToggle.state = .on; toggleMouse()
        require(mouse.sharingRequested && !mouse.enabled, "main switch also accepts enable during recovery")
        recoveryPeer.inputReady = true; recoveryPeer.inputSession = UUID()
        updateFeaturePeer([recoveryPeer])
        require(mouse.enabled && !mouse.remoteEnabled && mouse.mode == .local, "input reconnect restores local readiness with fresh remote consent")
        require(inputStatusLabel.stringValue == ui("Waiting for peer"), "connected input is not presented as usable before remote consent")
        let updateRow = updateButton.superview as? NSStackView
        let buttons = updateRow?.arrangedSubviews.compactMap { $0 as? NSButton } ?? []
        require(buttons.count == 2 && buttons.first === updateButton && buttons.last?.action == #selector(openReleases),
                "settings has one update action and a separate release notes link")
        require(updateButton.isEnabled && updateButton.title == ui("Check for Updates"), "settings starts with a manual update check")
        updateAvailable = true; refreshUpdateAction()
        require(updateButton.title == ui("Update…") && updateMenus.allSatisfy { $0.title == updateButton.title && $0.action == updateButton.action },
                "the same button and both menus offer the available update")
        updateAvailable = false; refreshUpdateAction()
        require(updateButton.title == ui("Check for Updates"), "the update button returns to check when no new release is available")
        displaySlept(); screenLocked(); sessionDeactivated(); willSleep()
        require(!mouse.enabled && mouseToggle.state == .on, "sleep stops capture while the sharing checkbox retains the choice")
        didWake(); displayWoke(); sessionActivated()
        require(!mouse.enabled, "wake callbacks cannot resume before screen unlock")
        screenUnlocked()
        require(mouse.enabled, "unlock callback restores input readiness for the same peer")
        screenLocked(); willSleep(); displayWoke()
        require(!awaitingWake && !mouse.enabled, "display wake repairs missed system wake but respects the screen lock")
        screenUnlocked()
        require(mouse.enabled && !resumeAfterSleepIfNeeded(), "a late wake does not replace the recovered session")
        willSleep(); sessionActivated()
        require(!awaitingWake && mouse.enabled, "session activation recovers a stopped transport after sleep")
        willSleep(); retry()
        require(!awaitingWake && mouse.enabled, "Find Mac Again recovers even if the wake notification was missed")
        displaySlept(); stopInput(); displayWoke()
        require(!mouse.enabled && mouseToggle.state == .off, "explicit stop while suspended stays off after wake")
        require(menuMouseToggle.isEnabled && menuMouseToggle.state == .off, "menu bar offers input sharing for an eligible connected peer")
        window.orderOut(nil)
        NSApp.sendAction(menuMouseToggle.action!, to: menuMouseToggle.target, from: menuMouseToggle)
        require(mouse.enabled && menuMouseToggle.state == .on && !window.isVisible, "menu bar enables sharing without opening the main window")
        let previousSide = mouse.side
        NSApp.sendAction(menuSwapScreens.action!, to: menuSwapScreens.target, from: menuSwapScreens)
        require(mouse.side == previousSide.opposite && mouse.layout == other.layout && !window.isVisible,
                "menu bar swaps and synchronizes screen order without opening the window")
        NSApp.sendAction(menuMouseToggle.action!, to: menuMouseToggle.target, from: menuMouseToggle)
        require(!mouse.enabled && menuMouseToggle.state == .off, "menu bar toggle stops input capture")
        showWindow()
        mouse.setSide(.right)
        let left = CGPoint(x: arrangement.bounds.midX - 110, y: 60)
        let right = CGPoint(x: arrangement.bounds.midX + 110, y: 60)
        func gesture(_ type: NSEvent.EventType, _ point: CGPoint) {
            let location = arrangement.convert(point, to: nil)
            let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
            switch type {
            case .leftMouseDown: arrangement.mouseDown(with: event)
            case .leftMouseDragged: arrangement.mouseDragged(with: event)
            default: arrangement.mouseUp(with: event)
            }
        }
        let beforeDrag = mouse.layout
        gesture(.leftMouseDown, right); gesture(.leftMouseDragged, left)
        require(mouse.layout == beforeDrag && other.layout == beforeDrag, "drag preview does not publish a layout")
        gesture(.leftMouseUp, left)
        require(mouse.side == .left && other.side == .right && mouse.layout == other.layout, "dropping peer card updates both Mac layouts")
        let afterDrop = mouse.layout
        gesture(.leftMouseDown, right); gesture(.leftMouseUp, right)
        require(mouse.layout == afterDrop, "clicking a monitor does not rearrange it")
        gesture(.leftMouseDown, right); gesture(.leftMouseDragged, left)
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        arrangement.keyDown(with: escape); gesture(.leftMouseUp, left)
        require(mouse.layout == afterDrop, "Escape cancels a pending arrangement")
        gesture(.leftMouseDown, right); gesture(.leftMouseDragged, left); gesture(.leftMouseUp, CGPoint(x: -20, y: 60))
        require(mouse.layout == afterDrop, "dropping outside the canvas keeps the layout")
        gesture(.leftMouseDown, right); gesture(.leftMouseDragged, left); gesture(.leftMouseUp, left)
        require(mouse.side == .right && mouse.layout == other.layout, "dragging this Mac also updates both layouts")
        swapScreens.performClick(nil)
        require(mouse.side == .left && mouse.layout == other.layout, "accessible swap button updates both Mac layouts")
        gesture(.leftMouseDown, right); gesture(.leftMouseDragged, left)
        updateFeaturePeer([])
        gesture(.leftMouseUp, left)
        require(mouse.layout == nil && !swapScreens.isEnabled, "disconnect cancels arrangement editing")
        require(!menuSwapScreens.isEnabled && !menuMouseToggle.isEnabled && menuScreenOrder.title == ui("Screen Layout · Waiting for a Mac"),
                "disconnected menu disables new sharing and layout changes")
        mouse.send = originalSend
        require(gestureHint.stringValue.contains(ui("After connecting")), "disconnected gesture guidance explains capability check")
        let fixturePeer = ConnectedPeer(device: "gesture-peer", name: "Gesture fixture", connection: UUID(), features: [SharingFeature.mouse, SharingFeature.keyboard])
        updateFeaturePeer([fixturePeer])
        require(gestureHint.stringValue.contains(ui("check features")), "legacy peer explains why gestures stay local")
        let capablePeer = ConnectedPeer(device: "gesture-peer", name: "Gesture fixture", connection: UUID(), features: Set(SharingFeature.supported))
        updateFeaturePeer([capablePeer])
        require(gestureHint.stringValue.contains(ui("controlling Mac")), "gesture guidance identifies which Mac supplies finger-count settings")
        try? mouse.setEnabled(true)
        mouse.secureInputEnabled = { true }; mouse.tick(); updateSharingUI()
        require(mouse.inputPauseMessage == nil && mouseToggle.state == .on,
                "idle browser-capable sharing does not report a keyboard session as paused")
        mouse.secureInputEnabled = { false }; mouse.tick(); updateSharingUI()
        mouse.receive(MousePacket(kind: .availability, enabled: true, secureInputActive: true), from: "gesture-peer")
        updateSharingUI()
        require(mouse.inputPauseMessage == nil && inputStatusLabel.stringValue == ui("Ready"), "idle handoff stays ready when the other Mac opens a password field")
        mouse.receive(MousePacket(kind: .availability, enabled: true, secureInputActive: false), from: "gesture-peer")
        updateSharingUI()
        require(!mouseHint.stringValue.contains(ui("Secure Input")), "cleared secure input restores normal sharing guidance")
        mouse.setSide(.left); updateSharingUI()
        require(mouseHint.stringValue == ui("Move the pointer through the left edge to the other Mac."), "ready hint shows the left edge from the screen layout")
        mouse.setSide(.right); updateSharingUI()
        require(mouseHint.stringValue == ui("Move the pointer through the right edge to the other Mac."), "ready hint follows a layout change to the right")
        if mouseDetailsExpanded { toggleMouseDetails() }
        require(!inputShortcuts.isHidden, "input shortcuts are visible while sharing is on")
        mouse.receive(MousePacket(kind: .availability, enabled: true, keyboardEnabled: true, switchAtPointer: true), from: "gesture-peer")
        updateSharingUI()
        require(inputShortcuts.stringValue.contains("⌃⌥1") && inputShortcuts.stringValue.contains("⌃⌥2"),
                "main window shows both numbered shortcuts for a compatible pair")
        let previousPairingSend = mouse.send
        mouse.send = { _, _, reply in reply(true) }
        mouse.receive(MousePacket(kind: .enter, token: UUID(), side: .right, fraction: 0.5), from: "gesture-peer", now: Date().addingTimeInterval(2))
        require(mouse.active, "remote pointer is active before the new device requests pairing")
        var decision: Bool?
        verifyPairing(name: "Fixture PC", digits: "123456") { decision = $0 }
        require(verificationAlert != nil && window.attachedSheet != nil && !mouse.active && decision == nil, "pairing shows a local code sheet while another device controls the pointer")
        if let sheet = verificationAlert { window.endSheet(sheet.window, returnCode: .alertSecondButtonReturn) }
        let sheetLimit = Date().addingTimeInterval(2)
        while decision == nil && Date() < sheetLimit { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        require(decision == false && verificationAlert == nil && mouse.enabled && !mouse.active, "cancelling restores input readiness without granting a pairing")
        mouse.send = previousPairingSend
        let editor = PhoneEditor(frame:NSRect(x:0,y:0,width:220,height:30))
        var committed: [String] = []
        editor.emit = { committed.append($0) }
        let current = NSRange(location:NSNotFound,length:0)
        for jamo in ["ㅎ","하","한"] {
            editor.setMarkedText(jamo, selectedRange:NSRange(location:1,length:0), replacementRange:current)
        }
        require(committed.isEmpty, "Korean composition stays local until committed")
        editor.insertText("한", replacementRange:current)
        editor.setMarkedText("글", selectedRange:NSRange(location:1,length:0), replacementRange:current)
        editor.finish()
        editor.finish()
        require(committed == ["text 7ZWc","text 6riA"], "Korean commits are normalized and the final syllable flushes once")
        editor.setMarkedText("ㅎ", selectedRange:NSRange(location:1,length:0), replacementRange:current)
        editor.finish(discard:true)
        require(committed.count == 2, "disconnect discards partial composition")
        let selectedBeforePhone = code
        setPhoneControl(true)
        require(controllingPhone && !mouse.enabled && !mouse.active, "Android takes exclusive pointer control")
        routeInput(pcCode)
        require(code == selectedBeforePhone, "standby computer cannot take over Android input")
        setPhoneControl(false)
        require(!controllingPhone && mouse.enabled && code == selectedBeforePhone, "return from phone restores the selected computer")
        var sample = InputBindings()
        sample.right = InputChord(code: 19, flags: 0x140000)
        applyBindings(sample)
        require(!restoreShortcutsButton.isHidden && inputShortcuts.stringValue.contains("⌃⌘2"), "a custom shortcut appears in guidance and can be restored")
        sample.left = nil; sample.right = nil
        applyBindings(sample)
        require(!inputShortcuts.stringValue.contains("⌃⌘2"), "disabled numbered shortcuts disappear from guidance")
        resetShortcuts()
        let timeout = Timer(fire: Date().addingTimeInterval(2), interval: 0, repeats: false) { _ in NSApp.abortModal() }
        let sendRecordingKey = Timer(fire: Date().addingTimeInterval(0.1), interval: 0, repeats: false) { _ in
            guard let dialog = NSApp.modalWindow,
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .command],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: dialog.windowNumber,
                    context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40) else { return }
            NSApp.postEvent(event, atStart: true)
        }
        RunLoop.main.add(timeout, forMode: .modalPanel)
        RunLoop.main.add(sendRecordingKey, forMode: .modalPanel)
        recordShortcut(bindingButtons[.bringBack]!)
        timeout.invalidate()
        sendRecordingKey.invalidate()
        require(mouse.bindings.bringBack == InputChord(code: 40, flags: 0x140000) &&
                inputShortcuts.stringValue.contains(mouse.bindings.bringBack.label), "recording an AppKit key updates return control and its displayed shortcut")
        resetShortcuts()
        require(restoreShortcutsButton.isHidden && mouse.bindings == InputBindings(), "restoring defaults removes the redundant reset action")
        applyPhoneShortcut(InputChord(code: 21, flags: 0xC0000))
        require(phoneShortcutButton.title == "⌃⌥4" && !restoreShortcutsButton.isHidden && phone.switchChord?.label == "⌃⌥4",
                "custom Android switch shortcut updates button, hint, and reset visibility")
        resetShortcuts()
        require(phoneSwitchChord == Self.defaultPhoneSwitchChord && phoneShortcutButton.title == "⌃⌥3" && restoreShortcutsButton.isHidden,
                "restoring defaults resets the Android switch shortcut")
        updateFeaturePeer([])
        showSettings()
        require(preferencesWindow.isVisible && preferencesWindow !== window && !statusSummary.isHidden, "preferences opens independently of sharing")
        require(preferencesWindow.pane == .general && updateLabel.isHidden && crashReminder.state == .off, "four preferences panes with optional crash reporting off by default")
        preferencesWindow.select(.shortcuts)
        preferencesWindow.contentView?.layoutSubtreeIfNeeded()
        let keyRects = ShortcutAction.allCases.compactMap { action in
            bindingButtons[action].map { $0.convert($0.bounds, to: preferencesWindow.contentView) }
        }
        require(keyRects.count == 4 && keyRects.allSatisfy { abs($0.minX - keyRects[0].minX) < 1 && abs($0.width - keyRects[0].width) < 1 && $0.width >= 78 },
                "all four shortcut buttons share a usable, aligned column")
        let languageTest = NSPopUpButton()
        languageTest.addItems(withTitles: ["English", "한국어"])
        let activeIndex = AppLanguage.current == "ko" ? 1 : 0
        languageTest.selectItem(at: 1 - activeIndex); changeLanguage(languageTest)
        require(!languageHint.isHidden, "a pending language change explains when it takes effect")
        languageTest.selectItem(at: activeIndex); changeLanguage(languageTest)
        require(languageHint.isHidden, "the current language needs no restart hint")
        setUpdateMessage(ui("Checking releases…"))
        require(!updateLabel.isHidden && !updateLabel.stringValue.isEmpty, "update progress is visible in settings")
        setUpdateMessage("")
        require(updateLabel.isHidden, "empty update status takes no space")
        require(preferencesWindow.frame.height < 500, "preferences fit in a compact window")
        closeBehavior = .quit
        preferencesWindow.performClose(nil)
        require(!preferencesWindow.isVisible && window.isVisible, "closing preferences keeps the sharing window open even with quit-on-close")
        showSettings()
        require(preferencesWindow.isVisible && preferencesWindow.pane == .shortcuts, "reopening preferences preserves the selected pane")
        let preferencesItem = NSApp.mainMenu?.items.first?.submenu?.items.first { $0.action == #selector(showSettings) }
        require(preferencesItem?.keyEquivalent == "," && preferencesItem?.keyEquivalentModifierMask == .command, "Command-comma opens preferences")
        require(crashMenu.isHidden, "crash reminder stays hidden by default")
        reviewCrash()
        let deadline = Date().addingTimeInterval(5)
        Task { @MainActor in
            while !crashReview.isEnabled && Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            require(!crashStatus.isHidden && crashStatus.stringValue == ui("No readable NearClip crash report found on this Mac."), "manual review without reports shows a local empty state")
            presentCrashSummary(CrashReport(summary: "NearClip test fixture"))
            require(preferencesWindow.attachedSheet != nil && window.attachedSheet == nil, "crash preview belongs to preferences")
            if let sheet = preferencesWindow.attachedSheet { preferencesWindow.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            preferencesWindow.close()
            access = PairingAccess(hasTrustedPeer: true); refresh()
            require(!access.isOpen && discoveryView.isHidden, "trusted peer hides new pairing controls")
            openDiscovery(); require(access.isOpen && !discoveryView.isHidden, "explicit action opens new pairing")
            showWindow()
            require(phoneOptions.isHidden, "Android options start collapsed")
            togglePhoneOptions(phoneOptionsButton)
            require(!phoneOptions.isHidden && phoneOptionsButton.title == ui("Options ▾"), "Android options reveal speed and shortcuts")
            togglePhoneOptions(phoneOptionsButton)
            require(phoneOptions.isHidden && phoneOptionsButton.title == ui("Options ▸"), "Android options collapse without disconnecting")
            require(!androidButton.isHiddenOrHasHiddenAncestor, "Add Device offers an Android QR code during computer discovery")
            androidButton.performClick(nil)
            let qrDeadline = Date().addingTimeInterval(4)
            while androidCode.image == nil && Date() < qrDeadline { try? await Task.sleep(nanoseconds: 30_000_000) }
            require(access.isOpen && androidCode.image != nil && !androidRow.isHidden, "Android QR renders inline while computer search stays open")
            androidButton.performClick(nil)
            require(!phone.running && androidCode.image == nil && access.isOpen, "cancel clears QR and keeps computer search")
            let previousEnd = invitationEnds
            let previousAddress = localAddress.stringValue
            searchAgain()
            require(previousEnd != nil && (invitationEnds ?? .distantPast) >= previousEnd! && localAddress.stringValue == previousAddress, "search again renews the invitation without changing its address")
            require(!localAddress.isHiddenOrHasHiddenAncestor && !pairingHint.stringValue.isEmpty, "address and countdown visible without opening help")
            cancelDiscovery(); require(!access.isOpen && discoveryView.isHidden, "cancel closes new pairing")
            window.orderOut(nil)
            presentAtLaunch(afterIdleUpdate: false)
            require(!window.isVisible, "saved pairing launches without a sharing window")
            updateConnectedMacs(["Desk Mac"])
            require(!window.isVisible && menuStatus.title == ui("Connected · %1$@", "Desk Mac"), "background reconnect names the live peer without opening a window")
            updateConnectedMacs([])
            require(!window.isVisible && menuStatus.title == ui("Offline · %1$@", "Desk Mac") && menuForget.isEnabled, "offline peer can be identified and forgotten from the menu")
            mouse.stop()
            updateFeaturePeer([])
            let savedID = UUID().uuidString
            pairedInputDevice = savedID
            refresh()
            require(mouseToggle.isEnabled && menuMouseToggle.isEnabled && !mouse.sharingRequested, "offline paired Mac can opt in again after an explicit stop")
            mouseToggle.state = .on; toggleMouse()
            require(mouse.sharingRequested && !mouse.enabled && mouse.peer == nil && inputStatusLabel.stringValue == ui("Waiting for connection"), "offline switch saves a choice without capturing local input")
            toggleMouseFromMenu()
            require(!mouse.sharingRequested && mouseToggle.isEnabled, "menu can revoke and re-enable the offline choice")
            toggleMouseFromMenu()
            updateFeaturePeer([ConnectedPeer(device: savedID, name: "Desk Mac", connection: UUID(), features: Set(SharingFeature.supported))])
            require(mouse.enabled && !mouse.remoteEnabled && mouse.mode == .local, "same paired Mac reconnects without restoring remote control")
            updateFeaturePeer([])
            mouse.stop()
            toggleSharing()
            require(!mouseToggle.isEnabled && !menuMouseToggle.isEnabled, "global pause prevents offline opt-in")
            toggleSharing()
            NSApp.sendAction(menuPair.action!, to: menuPair.target, from: menuPair)
            require(window.isVisible && access.isOpen && access.hasTrustedPeer, "menu pairing opens setup and retains the existing pairing")
            cancelDiscovery()
            require(!access.isOpen && pairedName == "Desk Mac", "cancelled replacement keeps the saved Mac")
            forgetPairing()
            require(confirmingForget && window.attachedSheet != nil, "unpairing requests confirmation on the visible window")
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
            let cancelDeadline = Date().addingTimeInterval(2)
            while confirmingForget && Date() < cancelDeadline { try? await Task.sleep(nanoseconds: 10_000_000) }
            require(!confirmingForget && access.hasTrustedPeer && pairedName == "Desk Mac", "cancelling unpair keeps the stored connection")
            NSApp.sendAction(menuForget.action!, to: menuForget.target, from: menuForget)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            let forgetDeadline = Date().addingTimeInterval(2)
            while confirmingForget && Date() < forgetDeadline { try? await Task.sleep(nanoseconds: 10_000_000) }
            require(!access.hasTrustedPeer && !access.isOpen && menuForget.isHidden && !unpairedView.isHidden, "forgetting clears the peer without accepting new invitations")
            require(offlineInputDevice == nil && !mouseToggle.isEnabled && !menuMouseToggle.isEnabled, "forgetting removes the offline input target")
            window.orderOut(nil)
            presentAtLaunch(afterIdleUpdate: false)
            require(!window.isVisible && menuStatus.title == ui("No paired Mac"), "a deliberately unpaired Mac stays in the menu bar")
            pairMac()
            require(window.isVisible && access.isOpen, "menu pairing reopens discovery after forgetting")
            cancelDiscovery()
            require(!access.isOpen, "an invitation after unpairing can be cancelled")
            access = PairingAccess(hasTrustedPeer: false)
            window.orderOut(nil)
            presentAtLaunch(afterIdleUpdate: false)
            require(window.isVisible && access.needsInitialSetup, "first use opens pairing")
            completedPairing()
            updateConnectedMacs([])
            require(window.isVisible, "setup remains visible during authentication")
            updateConnectedMacs(["Desk Mac"])
            require(window.isVisible, "successful pairing keeps the device list visible")
            access.open()
            completedPairing()
            updateConnectedMacs(["Second PC"])
            require(window.isVisible && pairedName == "Second PC", "adding a PC keeps the same window open")
            showWindow()
            updateConnectedMacs([]); updateConnectedMacs(["Desk Mac"])
            require(window.isVisible, "ordinary reconnection preserves a manually opened window")
            let stableFrame = window.frame
            for _ in 0..<10 { refresh() }
            require(window.frame == stableFrame, "repeated status updates keep window position and size stable")
            closeBehavior = .keepRunning
            require(windowShouldClose(window), "close can keep menu bar running")
            window.orderOut(nil)
            require(NSApp.activationPolicy() == .accessory, "hidden window becomes menu-bar-only app")
            showWindow(); require(window.isVisible && NSApp.activationPolicy() == (headlessDiagnostics ? .accessory : .regular), "menu-bar app can reopen its window")
            closeBehavior = .quit
            print("PASS: closing with quit preference requests app termination"); fflush(stdout)
            _ = windowShouldClose(window)
        }
    }
    #endif
    @objc private func closeWindow() { NSApp.keyWindow?.performClose(nil) }
    @objc private func showSettings() {
        guard let preferencesWindow else { return }
        updateHealthUI(force: true)
        if headlessDiagnostics {
            preferencesWindow.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            preferencesWindow.orderFront(nil)
        } else {
            NSApp.setActivationPolicy(.regular)
            preferencesWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
    private func refreshNeighbors() {
        guard mouseDetailsExpanded else { return }
        let map = topology
        let left = map.ordered(.left), right = map.ordered(.right)
        neighborScroll.isHidden = left.count + right.count < 2
        guard !neighborScroll.isHidden else { neighborSignature = []; return }
        let selected = (try? PairCode.group(code)) ?? ""
        let signature = [selected, String(left.count), String(mouse.active || controllingPhone)] +
            (left + right).map { $0.id + $0.name + String($0.connected) }
        guard signature != neighborSignature else { return }
        neighborSignature = signature
        for view in neighborStack.arrangedSubviews { view.removeFromSuperview() }
        let anchor = label(ui("this Mac"), size: 12, weight: .semibold)
        anchor.alignment = .center
        anchor.widthAnchor.constraint(equalToConstant: 88).isActive = true
        func add(_ node: DeviceTopology.Node) {
            let tile = NeighborButton()
            tile.wantsLayer = true
            tile.anchor = anchor
            tile.target = tile
            tile.action = #selector(NeighborButton.selectPeer)
            tile.title = node.name
            tile.image = NSImage(systemSymbolName: node.platform == .windows ? "desktopcomputer" : "laptopcomputer", accessibilityDescription: nil)
            tile.imagePosition = .imageAbove
            tile.bezelStyle = .regularSquare
            tile.imageScaling = .scaleProportionallyDown
            tile.image = tile.image?.withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            tile.font = .systemFont(ofSize: 11)
            tile.lineBreakMode = .byTruncatingTail
            tile.isEnabled = node.connected && !mouse.active && !controllingPhone
            tile.contentTintColor = node.id == selected ? .controlAccentColor : .secondaryLabelColor
            tile.setAccessibilityLabel(node.name + " · " + (node.connected ? ui("Connected") : ui("Offline")))
            tile.widthAnchor.constraint(equalToConstant: 115).isActive = true
            tile.heightAnchor.constraint(equalToConstant: 44).isActive = true
            tile.choose = { [weak self, id = node.id] side in
                guard let self, !self.preview, !self.updateWorkInProgress, !self.awaitingWake,
                      !self.access.isOpen, !self.controllingPhone, !self.switching,
                      let key = self.sessions.keys.first(where: { (try? PairCode.group($0)) == id }),
                      self.sessions[key]?.currentPeers.first?.inputReady == true else { return }
                if self.code != key { self.selectComputer(key) }
                if let side, self.mouse.side != side { self.mouse.setSide(side) }
            }
            neighborStack.addArrangedSubview(tile)
        }
        left.forEach(add)
        neighborStack.addArrangedSubview(anchor)
        right.forEach(add)
        neighborStack.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
        neighborStack.setFrameSize(neighborStack.fittingSize)
        neighborStack.layoutSubtreeIfNeeded()
        anchor.scrollToVisible(anchor.bounds)
    }
    private func sizeLayoutWindow() {
        guard mouseDetailsExpanded, let canvas = layoutWindow?.contentView else { return }
        canvas.layoutSubtreeIfNeeded()
        let height = ceil(mouseDetails.fittingSize.height) + 36
        if abs(canvas.bounds.height - height) > 1 {
            layoutWindow.setContentSize(NSSize(width: 520, height: height))
        }
    }
    @objc private func showSharing() {
        showWindow()
        mouseDetailsExpanded = true
        recheckPermissions()
        sizeLayoutWindow()
        if !layoutWindow.isVisible { layoutWindow.center() }
        layoutWindow.makeKeyAndOrderFront(nil)
    }
    @objc private func toggleMouseDetails() {
        if !mouseDetailsExpanded { showSharing(); return }
        mouseDetailsExpanded = false
        layoutWindow.orderOut(nil)
        updateSharingUI()
    }
    @objc private func recheckPermissions() {
        permissions = preview ? MousePermissions(accessibility: true, posting: true, monitoring: true) : MouseSharing.permissions
        mouse.reconcileSuspensions()
        if permissions.granted { mouseSetupError = nil; mouse.retryRequestedSharing() }
        refresh()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        guard window != nil else { return }
        resumeAfterSleepIfNeeded()
        recheckPermissions()
    }
    @objc private func changeCloseBehavior() { closeBehavior = CloseBehavior(rawValue: closePicker.indexOfSelectedItem) ?? .ask; refresh() }
    @objc private func networkSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
    }
    @objc private func toggleLogin() {
        guard !preview else { loginToggle.state = .off; return }
        do {
            if loginToggle.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { alert(ui("Couldn’t change the login setting. Move NearClip to Applications and try again.\n") + error.localizedDescription) }
        loginToggle.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
    @objc private func forgetPairing() {
        guard access.hasTrustedPeer, !confirmingForget, pairing?.busy != true,
              verificationAlert == nil, NSApp.modalWindow == nil else { return }
        let originalCode = code
        let dialog = NSAlert()
        dialog.alertStyle = .warning
        dialog.messageText = ui("Forget %1$@?", peers.first ?? pairedName ?? ui("Saved Mac"))
        dialog.informativeText = ui("Sharing will stop. To reconnect, compare the codes on both Macs again.")
        dialog.addButton(withTitle: ui("Cancel"))
        let forgetButton = dialog.addButton(withTitle: ui("Forget Mac"))
        forgetButton.hasDestructiveAction = true
        forgetButton.keyEquivalent = ""
        confirmingForget = true
        refresh()
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] result in
            guard let self else { return }
            self.confirmingForget = false
            if result == .alertSecondButtonReturn && self.access.hasTrustedPeer && self.code == originalCode { self.newCode() }
            self.refresh()
        }
        if let parent = [NSApp.keyWindow, preferencesWindow, window].compactMap({ $0 }).first(where: { $0.isVisible && ($0 === window || $0 === preferencesWindow) }) {
            if parent.attachedSheet == nil { dialog.beginSheetModal(for: parent, completionHandler: finish) }
            else { finish(.cancel) }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            finish(dialog.runModal())
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === layoutWindow {
            mouseDetailsExpanded = false
            updateSharingUI()
            return true
        }
        if sender === preferencesWindow {
            if !window.isVisible && !layoutWindow.isVisible { NSApp.setActivationPolicy(.accessory) }
            return true
        }
        if layoutWindow.isVisible { toggleMouseDetails() }
        if phone.inline { phone.stop() }
        if closeBehavior == .quit { quit(); return false }
        if closeBehavior == .keepRunning {
            if !preferencesWindow.isVisible { NSApp.setActivationPolicy(.accessory) }
            return true
        }
        guard !closingPrompt else { return false }; closingPrompt = true
        let dialog = NSAlert(); dialog.alertStyle = .warning; dialog.messageText = ui("Quit NearClip?")
        dialog.informativeText = ui("Quitting stops sharing. Keep NearClip in the menu bar to continue.")
        dialog.addButton(withTitle: ui("Keep in Menu Bar"))
        let quitBtn = dialog.addButton(withTitle: ui("Quit"))
        quitBtn.hasDestructiveAction = true
        quitBtn.keyEquivalent = ""
        dialog.addButton(withTitle: ui("Cancel"))
        dialog.showsSuppressionButton = true; dialog.suppressionButton?.title = ui("Remember my choice")
        dialog.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }; self.closingPrompt = false
            if response == .alertThirdButtonReturn { return }
            let choice: CloseBehavior = response == .alertSecondButtonReturn ? .quit : .keepRunning
            if dialog.suppressionButton?.state == .on { self.closeBehavior = choice; self.closePicker.selectItem(at: choice.rawValue) }
            if choice == .quit { self.quit() }
            else { self.window.orderOut(nil); if !self.preferencesWindow.isVisible { NSApp.setActivationPolicy(.accessory) } }
        }
        return false
    }
    @objc private func about() {
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "NearClip", .applicationVersion: version, .credits: NSAttributedString(string: ui("Open source under the MIT License."))])
    }
    @objc private func quit() { automaticRestartRequested = false; NSApp.terminate(nil) }
    @objc private func help() {
        let dialog = NSAlert(); dialog.messageText = ui("Connect two Macs")
        dialog.informativeText = ui("Open NearClip on both Macs and join the same network. Choose Connect and compare the six digits. If they match, confirm on both Macs. Copy text or an image, then paste it on the other Mac.\n\nAllow Local Network and paste access when prompted. You can change permissions in System Settings. Guest networks may block connections between devices.\n\nNearClip automatically shares up to 20 MiB. Choose Send Now for larger items up to 128 MiB or for items copied while paused or offline. Images can contain up to 40 million pixels. Items marked private by password managers are skipped.")
        dialog.informativeText += ui("\n\nOpen Screen Layout to arrange the Macs. Enable mouse and keyboard sharing on both, then push the pointer against the shared edge. Press %1$@ to return the pointer or %2$@ to turn off input sharing. To send a file, choose Send File. The recipient chooses where to save it.", mouse.bindings.bringBack.label, mouse.bindings.stop.label)
        dialog.addButton(withTitle: ui("OK")); dialog.runModal()
    }
    private func alert(_ message: String) {
        let dialog = NSAlert(); dialog.alertStyle = .warning; dialog.messageText = "NearClip"; dialog.informativeText = message
        dialog.addButton(withTitle: ui("OK")); NSApp.activate(ignoringOtherApps: true); dialog.runModal()
    }
    private func configureSharing() {
        permissions = preview ? MousePermissions(accessibility: true, posting: true, monitoring: true) : MouseSharing.permissions
        mouse = MouseSharing(local: device, native: !preview)
        if !preview {
            mouse.bindings = InputBindings.load(from: .standard)
            if let data = UserDefaults.standard.data(forKey: Self.phoneShortcutKey),
               let stored = try? JSONDecoder().decode(StoredPhoneShortcut.self, from: data) {
                phoneSwitchChord = stored.chord.flatMap { $0.valid ? $0 : nil }
            }
        }
        phone.switchChord = phoneSwitchChord.map { PhoneHotkey(code: $0.code, flags: $0.flags, label: $0.label) }
        mouse.onConsentChange = { [weak self] peer in
            guard let self, !self.preview, !self.terminating, !self.switching else { return }
            let consent = peer.flatMap { peer in (try? PairCode.group(self.code)).map { InputConsent(peer: peer, group: $0) } }
            self.computers[self.code]?.consent = consent.flatMap { try? JSONEncoder().encode($0) }
            self.storeProfile(self.code)
        }
        if !preview {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            if session?[kCGSessionOnConsoleKey] as? Bool != true || session?[kCGSessionLoginDoneKey] as? Bool != true {
                mouse.suspend(.inactiveSession)
            }
            if session?["CGSSessionScreenIsLocked"] as? Bool == true { mouse.suspend(.screenLock) }
            restoreInputChoice()
        }
        mouse.relayDestination = { [weak self] side in self?.relaySender(side) }
        mouse.onOtherEdge = { [weak self] side, point, dx, dy in
            guard let self, self.sessions.count > 1, !self.routingEdge else { return }
            guard let node = self.topology.destination(on: side == .left ? .left : .right),
                  let target = self.sessions.keys.first(where: { (try? PairCode.group($0)) == node.id }), target != self.code else { return }
            self.routingEdge = true
            DispatchQueue.main.async { [weak self, source = self.code] in
                guard let self else { return }
                defer { self.routingEdge = false }
                guard source == self.code, self.sideFor(target) == side,
                      !CGEventSource.buttonState(.combinedSessionState, button: .left),
                      let current = CGEvent(source: nil)?.location, abs(current.x - point.x) < 3 else { return }
                self.routeInput(target)
                if self.code == target && self.mouse.side == side {
                    _ = self.mouse.localMove(point: current, dx: dx, dy: dy)
                }
            }
        }
        mouse.send = { [weak self] peer, packet, reply in
            guard let self, let transport = self.transport else { reply(false); return }
            transport.sendFeature(FeaturePacket(mouse: packet), to: peer, completion: reply)
        }
        mouse.sendGesture = { [weak self] peer, packet, reply in
            guard let transport = self?.transport else { reply(false); return }
            transport.sendFeature(FeaturePacket(gesture: packet), to: peer, completion: reply)
        }
        mouse.sendKeyboard = { [weak self] peer, packet, reply in
            guard let transport = self?.transport else { reply(false); return }
            transport.sendFeature(FeaturePacket(keyboard: packet), to: peer, completion: reply)
        }
        fileEdge.target.enter = { [weak self] source, point in
            let url = source.url
            guard let self, let peer = self.featurePeer, self.enabled, !self.files.busy,
                  self.draggingFile == nil,
                  let size = source.sizeCheck.value else { return false }
            guard size <= FilePacket.sizeLimit(bulk: peer.features.contains(SharingFeature.bulk)) else {
                self.fileLabel.stringValue = ui("Update NearClip on both Macs to send files over 2 GiB.")
                return false
            }
            self.draggingFile = (source, peer.connection)
            if self.mouse.startFileDrag(named: url.lastPathComponent, at: point) { return true }
            self.draggingFile = nil
            return false
        }
        mouse.finishLocalPickup = { [weak self] id in
            guard let self, let drag = self.draggingFile, drag.connection == self.featurePeer?.connection else { return false }
            return self.fileEdge.target.finishPickup(id: id, url: drag.source.url)
        }
        mouse.presentingAppDrag = { [weak self] id in
            guard let self else { return false }
            return self.heldDrop?.id == id || self.appDrop?.id == id
        }
        fileEdge.target.drop = { [weak self] url in
            guard let self, let drag = self.draggingFile, drag.source.url == url,
                  drag.connection == self.featurePeer?.connection else { return false }
            return self.mouse.finishedLocalPickup || (self.mouse.returningFile && self.mouse.mode == .receiving) || self.mouse.fileDropReleased || self.mouse.releaseFileDrag()
        }
        fileEdge.target.exit = { [weak self] ended in
            guard let self, !self.mouse.fileDropReleased else { return }
            if self.draggingFile != nil {
                if self.mouse.finishedLocalPickup { self.fileEdge.orderOut(nil); return }
                if self.mouse.returningFile && self.mouse.mode == .receiving { return }
                if !ended && self.mouse.mode == .controlling { return }
                self.mouse.endSession(reason: .handoffCancelled)
            }
            self.fileEdge.orderOut(nil)
        }
        mouse.onFileEdge = { [weak self] point, side in
            guard let self, !self.headlessDiagnostics, !self.showingFileEdge, !self.fileEdge.isVisible else { return }
            self.showingFileEdge = true
            let present = { [weak self] in
                guard let self else { return }
                defer { self.showingFileEdge = false }
                guard self.enabled, !self.files.busy, self.mouse.enabled, self.mouse.remoteEnabled,
                      self.mouse.side == side, self.mouse.canPickUpRemoteDrag || (self.mouse.mode == .local && NSEvent.pressedMouseButtons & 1 == 1),
                      (self.mouse.canPickUpRemoteDrag || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" || FinderFileDrop.fileURL(from: NSPasteboard(name: .drag)) != nil || DragSourceFile.hasImage(on: NSPasteboard(name: .drag))) else { return }
                self.fileEdge.present(at: point, side: side)
                self.fileEdge.dismissWhenDragEnds { [weak self] in self?.mouse.canPickUpRemoteDrag == true }
            }
            // Network input is already on the main queue. Install the destination before posting
            // the dragged event, including when a single large movement reaches the edge.
            if self.mouse.canPickUpRemoteDrag { present() }
            else { DispatchQueue.main.async(execute: present) }
        }
        mouse.onFileDragAccepted = { [weak self] id in
            guard let self, let peer = self.featurePeer, peer.features.contains(SharingFeature.dragImage),
                  let drag = self.draggingFile, drag.connection == peer.connection,
                  let size = drag.source.sizeCheck.value,
                  FilePacket.canPrepareImage(name: drag.source.url.lastPathComponent, size: Int64(size)) else { return }
            do {
                try self.dragImages.offer(url: drag.source.url, to: peer.device, id: id, keeping: drag.source, preparePreview: true, bulk: peer.features.contains(SharingFeature.bulk))
                self.preparingImageID = id
            } catch { /* The release can still use the regular file transfer. */ }
        }
        mouse.onFileDropPosition = { [weak self] id, point in
            guard let self, let name = self.mouse.draggedFileName else { return false }
            return self.releaseFileDrop(id: id, name: name, at: point)
        }
        mouse.onFileDropReady = { [weak self] id, prepared in
            guard let self, self.mouse.fileDropReleased, let drag = self.draggingFile, self.enabled,
                  let peer = self.featurePeer, peer.connection == drag.connection else { return }
            let expectsReceipt = peer.features.contains(SharingFeature.dropReceipt)
            if expectsReceipt { self.outgoingReceipts.begin(id) }
            self.dropLog.notice("file_drop_committed id=\(id.uuidString, privacy: .public) expects_receipt=\(expectsReceipt, privacy: .public)")
            if self.preparingImageID == id {
                self.preparingImageID = nil
                if prepared { self.dragImages.releaseImage(id: id); return }
                self.dragImages.decline(id: id)
            }
            self.directDrop = true
            do { try self.files.offer(url: drag.source.url, to: peer.device, id: id, keeping: drag.source, bulk: peer.features.contains(SharingFeature.bulk), resumable: peer.features.contains(SharingFeature.resume)) }
            catch {
                self.directDrop = false
                _ = self.outgoingReceipts.finish(id)
                self.dropLog.notice("file_drop_offer_failed id=\(id.uuidString, privacy: .public)")
                self.alert(error.localizedDescription)
            }
        }
        mouse.onFileDragMove = { [weak self] point in
            guard let self, let name = self.mouse.draggedFileName else { return false }
            self.startHeldDropIfReady()
            if let held = self.heldDrop {
                held.moveHeld(to: point)
                return !self.mouse.returningFile || held.isDragging
            }
            self.fileBadge.show(name, at: point)
            return false
        }
        mouse.onEdgeProgress = { [weak self] point, side, progress in
            guard let self, !self.headlessDiagnostics else { return }
            if let point { self.edgeIndicator.show(at: point, side: side, progress: progress, connected: false) }
            else { self.edgeIndicator.hide() }
        }
        mouse.onChange = { [weak self] in
            guard let self else { return }
            if self.mouse.mode == .local {
                if self.preparedDrop?.released != true { self.discardPreparedDrop() }
                if let id = self.preparingImageID { self.dragImages.decline(id: id); self.preparingImageID = nil }
            }
            if !self.headlessDiagnostics {
                if self.mouse.mode == .local || (self.draggingFile != nil && self.mouse.draggedFileName == nil) {
                    self.draggingFile = nil
                    self.fileEdge.orderOut(nil); self.fileBadge.dismiss()
                }
                if (self.mouse.returningFile ? self.mouse.mode == .controlling : self.mouse.mode == .receiving), self.heldDrop?.isDragging != true, let name = self.mouse.draggedFileName {
                    if self.preparedDrop == nil, !self.files.busy, let id = self.mouse.incomingFileDragID,
                       let type = PreparedDragFile.stagedFileType(name), let staged = PreparedDragFile(fileNamed: name, id: id) {
                        self.preparedDrop = staged
                        self.fileBadge.setThumbnail(NSWorkspace.shared.icon(for: type))
                    }
                    self.fileBadge.show(name, at: self.mouse.indicatorPoint)
                }
                if self.mouse.active && self.mouse.draggedFileName == nil {
                    self.edgeIndicator.show(at: self.mouse.indicatorPoint, side: self.mouse.side, progress: 1,
                                            connected: self.mouse.mode != .requesting)
                } else { self.edgeIndicator.hide() }
            }
            if self.window != nil { self.refresh() }
        }
        mouse.onLayout = { [weak self] layout in
            guard let self, !self.preview else { return }
            self.computers[self.code]?.layout = try? JSONEncoder().encode(layout); self.storeProfile(self.code)
        }
        dragImages.send = { [weak self] peer, packet, reply in
            guard let transport = self?.transport else { reply(false); return }
            transport.sendFeature(FeaturePacket(dragImage: packet), to: peer, completion: reply)
        }
        dragImages.onOffer = { [weak self] _, offer in
            guard let self else { return }
            guard self.enabled, self.mouse.isReceivingDrop(offer.id), self.mouse.draggedFileName == offer.name,
                  self.preparedDrop == nil, let image = try? PreparedDragFile(offer: offer) else {
                self.dragImages.decline(id: offer.id); return
            }
            self.preparedDrop = image
            if let data = offer.previewPNG, let thumbnail = PreparedDragFile.thumbnail(data, isPreview: true) {
                self.fileBadge.setThumbnail(NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height)))
                self.startHeldDropIfReady()
            }
        }
        dragImages.onReceiveFinished = { [weak self] id, success in
            guard let self, !success, let image = self.preparedDrop, image.id == id, image.released else { return }
            self.reportDrop(id, .transferFailed)
        }
        dragImages.onStatus = { [weak self] text, progress, busy in
            guard let self, !busy, progress == nil, let image = self.preparedDrop, !image.usesFileTransfer else { return }
            if image.released {
                self.fileLabel.stringValue = text
                if self.appDrop?.id == image.id { self.appDrop = nil }
            }
            self.heldDrop?.abort(); self.heldDrop = nil
            self.preparedDrop = nil
            self.fileBadge.setThumbnail(nil)
        }
        dragImages.onComplete = { [weak self] url in
            guard let self, let image = self.preparedDrop, !image.usesFileTransfer, let url, image.transferURL == url else { return }
            self.completePreparedDrop(image, received: url)
        }
        files.onFailedItems = { [weak self] peer, urls in
            guard let self, self.enabled, self.pairedInputDevice == peer || self.featurePeer?.device == peer else { return }
            self.unsent = urls.isEmpty ? nil : (peer, urls)
            self.menuRetryFiles?.isHidden = urls.isEmpty
        }
        files.send = { [weak self] peer, packet, reply in
            guard let transport = self?.transport else { reply(false); return }
            transport.sendFeature(FeaturePacket(file: packet), to: peer, completion: reply)
        }
        files.onStatus = { [weak self] text, progress, busy in
            if !busy { self?.pendingFolderAccess = nil }
            if !busy, progress == nil, self?.preparedDrop?.usesFileTransfer == true { self?.discardPreparedDrop() }
            self?.fileStatus(text, progress: progress, busy: busy)
        }
        files.onOffer = { [weak self] _, offer in self?.receiveFile(offer) }
        files.onReceiveFinished = { [weak self] id, success in
            guard let self else { return }
            if self.folderDropID == id {
                self.folderDropID = nil
                self.reportDrop(id, success ? .savedToFolder : .transferFailed)
            } else if !success { self.reportDrop(id, .transferFailed) }
        }
        files.onComplete = { [weak self] url in
            guard let self else { return }
            let direct = self.directDrop; self.directDrop = false
            defer { self.releasedStage = nil; self.retryDestination = nil }
            if let staged = self.releasedStage, let url, staged.transferURL == url, self.preparedDrop !== staged {
                // Never replay an app drop across a session boundary.
                do {
                    try staged.commitReceivedFile(url)
                    if let file = staged.take() {
                        self.reportDrop(staged.id, .unconfirmed)
                        self.finishAppDrop(accepted: false, url: file)
                    }
                } catch { self.fileNotice(error.localizedDescription) }
                return
            }
            if let url, self.retryDestination == url, self.appDrop?.destination != url {
                self.finishAppDrop(accepted: false, url: url)
                return
            }
            if let staged = self.preparedDrop, let url, staged.transferURL == url, staged.released {
                self.completePreparedDrop(staged, received: url)
                return
            }
            if let drop = self.appDrop, let url, drop.destination == url {
                self.deliverAppDrop(drop, url: url)
                return
            }
            self.showReceivedFile(direct ? nil : url)
        }
    }
    private func releaseFileDrop(id: UUID, name: String, at point: CGPoint) -> Bool {
        incomingReceipts.begin(id)
        lastFileDropID = id
        if let pending = heldDrop, !pending.isDragging { pending.abort() }
        fileBadge.dismiss()
        appDrop = nil
        fileDestination = nil
        let image = preparedDrop
        let matchesImage = image?.id == id && image?.url.lastPathComponent == name
        if matchesImage, let image, let held = heldDrop, held.id == id, held.pinRelease(at: point) {
            appDrop = held.pinnedTarget
            if image.usesFileTransfer { awaitFileOffer(image); return false }
            image.released = true
            dragImages.accept(id: id, destination: image.transferURL)
            return true
        }
        heldDrop?.abort()
        appDrop = AppFileDrop(id: id, name: name, point: point)
        if appDrop == nil {
            var isFinder = false
            let folder = finderFolder(at: point, isFinder: &isFinder)
            if isFinder {
                let directory = folder.map { url in
                    DropAccess<ReceiveDirectory> { [remembered = approvedDropDirectory] in
                        let pinned = ReceiveDirectory.finderDrop(at: url, named: name) ?? remembered
                        guard let pinned, pinned.matches(url) else { return nil }
                        return pinned
                    }
                }
                fileDestination = (id, name, folder, directory, Date())
                discardPreparedDrop()
                return false
            }
        }
        guard matchesImage, let image else { discardPreparedDrop(); return false }
        if image.usesFileTransfer {
            guard appDrop != nil else { discardPreparedDrop(); return false }
            awaitFileOffer(image)
            return false // The existing file channel streams the original after mouse-up.
        }
        // An unresolved app drop keeps the verified file available for a local retry.
        image.released = true
        dragImages.accept(id: id, destination: image.transferURL)
        if mouse.returningFile {
            // AppKit can start the local drop once the physical mouse-up has cleared the event tap.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.preparedDrop === image else { return }
                self.deliverPreparedDrop()
            }
        } else { deliverPreparedDrop() }
        return true
    }
    private func awaitFileOffer(_ staged: PreparedDragFile) {
        staged.releaseForTransfer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak staged] in
            guard let self, let staged, self.preparedDrop === staged, staged.releasedAt != nil else { return }
            self.reportDrop(staged.id, .transferFailed)
            self.discardPreparedDrop()
            if self.appDrop?.id == staged.id { self.appDrop = nil }
        }
    }
    private func startHeldDropIfReady(recheck: Bool = false) {
        guard heldDrop?.isDragging != true, let image = preparedDrop, !image.released,
              let preview = fileBadge.preview, enabled, mouse.draggedFileName == image.url.lastPathComponent else { return }
        if !recheck {
            let now = ProcessInfo.processInfo.systemUptime
            guard now >= image.nextHoverCheck else { return }
            let next = now + 0.2
            image.nextHoverCheck = next
            if mouse.returningFile {
                // The pointer can stop over the chat while a moving source panel is rejected.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self, weak image] in
                    guard let self, let image, self.preparedDrop === image, image.nextHoverCheck == next else { return }
                    self.startHeldDropIfReady(recheck: true)
                }
            }
        }
        guard heldDrop == nil, mouse.isReceivingDrop(image.id), let point = CGEvent(source: nil)?.location,
              let drop = AppFileDrop(id: image.id, name: image.url.lastPathComponent, point: point) else { return }
        heldDrop = drop
        drop.didBegin = { [weak self] in self?.fileBadge.hide() }
        drop.deliver(file: image.url, preview: preview, returningDrag: mouse.returningFile, authorized: { [weak self, weak drop] in
            guard let self, let drop else { return false }
            return self.heldDrop === drop && self.enabled && self.mouse.isReceivingDrop(drop.id)
        }) { [weak self, weak drop] accepted in
            guard let self, let drop, self.heldDrop === drop else { return }
            self.heldDrop = nil
            if image.released && image.verified {
                self.preparedDrop = nil
                if !accepted, !drop.isDragging, let target = self.appDrop, target.id == image.id {
                    // Recheck the pinned window and pointer before offering the verified URL once.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.appDrop === target else { return }
                        self.deliverAppDrop(target, url: image.url)
                    }
                } else {
                    self.appDrop = nil
                    let outcome = drop.outcome(accepted: accepted, verifiedFile: drop.releasedVerifiedFile)
                    self.reportDrop(image.id, outcome)
                    self.finishAppDrop(accepted: outcome == .appAccepted, url: image.url)
                }
            }
        }
    }
    private func discardPreparedDrop() {
        let oldHover = heldDrop
        heldDrop = nil
        oldHover?.abort()
        guard let image = preparedDrop else { return }
        preparedDrop = nil
        if !image.usesFileTransfer { dragImages.decline(id: image.id) }
        fileBadge.setThumbnail(nil)
    }
    private func completePreparedDrop(_ image: PreparedDragFile, received: URL) {
        do { try image.commitReceivedFile(received) }
        catch {
            reportDrop(image.id, .transferFailed)
            discardPreparedDrop()
            if appDrop?.id == image.id { appDrop = nil }
            fileLabel.stringValue = error.localizedDescription
            return
        }
        deliverPreparedDrop()
    }
    private func deliverPreparedDrop() {
        guard let image = preparedDrop, let url = image.take() else { return }
        if let heldDrop, heldDrop.id == image.id {
            if heldDrop.releaseWhenVerified() { return }
            heldDrop.abort()
            return
        }
        preparedDrop = nil
        if let drop = appDrop, drop.id == image.id { deliverAppDrop(drop, url: url) }
        else { reportDrop(image.id, .noTarget); finishAppDrop(accepted: false, url: url) }
    }
    private func deliverAppDrop(_ drop: AppFileDrop, url: URL) {
        drop.deliver(file: url, authorized: { [weak self, weak drop] in
            guard let self, let drop else { return false }
            return self.enabled && self.appDrop === drop && self.mouse.isReceivingDrop(drop.id)
        }) { [weak self, weak drop] accepted in
            guard let self, let drop, self.appDrop === drop else { return }
            self.appDrop = nil
            self.reportDrop(drop.id, drop.outcome(accepted: accepted, verifiedFile: true))
            self.finishAppDrop(accepted: accepted, url: url)
        }
    }
    private func fileStatus(_ text: String, progress: Double?, busy: Bool) {
        if busy {
            if fileCancel.isHidden {
                fileNotice(nil)
                pendingProgress = (text, progress)
                if progressDelay == nil {
                    fileButton.isEnabled = false; menuSendFile?.isEnabled = false
                    showReceivedFile(nil)
                    fileLabel.stringValue = Self.fileHint
                    let delay = Timer(timeInterval: 0.55, repeats: false) { [weak self] _ in
                        guard let self, let pending = self.pendingProgress else { return }
                        self.progressDelay = nil; self.pendingProgress = nil
                        self.showFileProgress(pending.text, value: pending.value)
                    }
                    progressDelay = delay; RunLoop.main.add(delay, forMode: .common)
                }
            } else { showFileProgress(text, value: progress) }
            return
        }
        progressDelay?.invalidate(); progressDelay = nil; pendingProgress = nil
        menuProgress(nil, status: nil)
        announcedTransfer = nil
        transferHint?.orderOut(nil); transferHint = nil
        if progress == nil {
            releasedStage = nil; retryDestination = nil
            if text != ui("File transfer cancelled.") {
                fileNotice(text)
                showTransferHint(ui("File transfer failed. Try again."))
            }
        }
        fileProgress.isHidden = true; fileCancel.isHidden = true
        let quietSuccess = progress != nil && (directDrop || appDrop?.destination != nil)
        fileLabel.stringValue = quietSuccess ? Self.fileHint : text
        if progress == nil { directDrop = false; appDrop = nil }
        if let panel = receivePanel { receivePanel = nil; panel.cancel(nil); mouse.setFileApprovalPending(false) }
        refresh()
    }
    private func showFileProgress(_ text: String, value: Double?) {
        menuProgress(value, status: value == nil ? text : nil)
        let layoutChanged = fileCancel.isHidden || fileProgress.isHidden != (value == nil)
        fileLabel.stringValue = text
        fileLabel.isHidden = false
        fileProgress.doubleValue = value ?? 0; fileProgress.isHidden = value == nil
        fileCancel.isHidden = false; fileActions.isHidden = false
        if layoutChanged { updateWindowSize() }
    }
    private func showReceivedFile(_ url: URL?, forRetry: Bool = false) {
        receivedFile = url
        retryFile.url = forRetry ? url : nil
        if let leaf = retryFile.pathItems.last { retryFile.pathItems = [leaf] }
        retryFile.isHidden = !forRetry
        revealButton.isHidden = url == nil || forRetry
        let hidden = fileCancel.isHidden && revealButton.isHidden
        if fileActions.isHidden != hidden { fileActions.isHidden = hidden; updateWindowSize() }
    }
    func pathControl(_ pathControl: NSPathControl, shouldDrag pathItem: NSPathControlItem, with pasteboard: NSPasteboard) -> Bool {
        pathControl === retryFile && !retryFile.isHidden && receivedFile != nil && pathItem.url == receivedFile
    }
    private func reportDrop(_ id: UUID, _ outcome: DropReceipt.Outcome) {
        guard incomingReceipts.finish(id) else { return }
        dropLog.notice("local_drop_result id=\(id.uuidString, privacy: .public) outcome=\(outcome.rawValue, privacy: .public)")
        guard let peer = featurePeer, peer.features.contains(SharingFeature.dropReceipt) else { return }
        transport?.sendFeature(FeaturePacket(dropReceipt: DropReceipt(id: id, outcome: outcome)), to: peer.device) { [weak self] sent in
            if !sent { self?.dropLog.notice("drop_receipt_not_sent id=\(id.uuidString, privacy: .public)") }
        }
    }
    private func finishAppDrop(accepted: Bool, url: URL) {
        fileLabel.stringValue = accepted ? Self.fileHint : ui("Drag the file below into your app.")
        fileLabel.isHidden = accepted
        showReceivedFile(accepted ? nil : url, forRetry: !accepted)
        fileNotice(accepted ? nil : ui("Drag the received file again…"))
        if !accepted { showTransferHint(ui("Drag the received file again…")) }
    }
    private func updateFeaturePeer(_ peers: [ConnectedPeer]) {
        let next = peers.count == 1 ? peers.first : nil
        let previous = featurePeer
        let parentChanged = previous?.connection != next?.connection
        let inputChanged = parentChanged || previous?.inputReady != next?.inputReady || previous?.inputSession != next?.inputSession
        featurePeer = next
        if let next { pairedInputDevice = next.features.contains(SharingFeature.mouse) ? next.device : nil }
        sync?.peerLimit = peers.allSatisfy { $0.features.contains(SharingFeature.bulk) } ? ClipPayload.maxBytes : ClipPayload.legacyMaxBytes
        if parentChanged || idlePeerCount != peers.count {
            idleGate = IdleUpdateGate(now: ProcessInfo.processInfo.systemUptime)
            idlePeerCount = peers.count
        }
        if inputChanged {
            if pendingFolderAccess != nil, let id = files.activeID { files.decline(id: id) }
            pendingFolderAccess = nil
            lastFileDropID = nil; discardPreparedDrop(); preparingImageID = nil
            dragImages.disconnected(); appDrop = nil; fileDestination = nil; approvedDropDirectory = nil
        }
        if parentChanged {
            let current = files.activeID
            let keepOutgoing = current.flatMap { outgoingReceipts.ids.contains($0) ? $0 : nil }
            let keepIncoming = current.flatMap { incomingReceipts.ids.contains($0) ? $0 : nil }
            let lost = outgoingReceipts.ids.filter { $0 != keepOutgoing }
            if !lost.isEmpty { fileNotice(ui("Drop unconfirmed. Check the other Mac.")) }
            for id in lost { dropLog.notice("peer_drop_unconfirmed id=\(id.uuidString, privacy: .public)") }
            outgoingReceipts = PendingDropReceipts(); incomingReceipts = PendingDropReceipts()
            if let keepOutgoing { outgoingReceipts.begin(keepOutgoing) }
            if let keepIncoming { incomingReceipts.begin(keepIncoming) }
            if folderDropID != keepIncoming { folderDropID = nil }
            files.disconnected()
            if let next, enabled { files.reconnected(next) }
        }
        if inputChanged {
            inputHealth = nil
            if let next, pairedDevice == nil, !preview {
                pairedDevice = next.device
                computers[code]?.device = next.device; storeProfile(code)
                transport?.expectedPeerDevice = next.device
            }
            // Clear remote consent and held input before an independent socket
            // reconnects. Keep the same-peer local opt-in, never the old token.
            mouse.setPeer(nil)
            let saved = computers[code]?.layout.flatMap { try? JSONDecoder().decode(ScreenLayout.self, from: $0) }
            mouse.windowsPeer = next?.features.contains("windows-keys-v1") == true
            if next?.inputReady == true {
                mouse.setPeer(next?.features.contains(SharingFeature.mouse) == true ? next?.device : nil, savedLayout: saved,
                              supportsKeyboard: next?.features.contains(SharingFeature.keyboard) == true,
                              supportsGestures: next?.features.contains(SharingFeature.gestures) == true,
                              supportsFileDrag: next?.features.isSuperset(of: [SharingFeature.files, SharingFeature.fileDrag]) == true,
                              supportsReturnFile: next?.features.contains(SharingFeature.returnFileDrag) == true,
                              supportsKeyboardResume: next?.features.contains(SharingFeature.keyboardResume) == true,
                              supportsSecurePointerEntry: next?.features.contains(SharingFeature.securePointerEntry) == true,
                              supportsSecureDockSwipe: next?.features.contains(SharingFeature.secureDockSwipe) == true,
                              supportsBrowserKeyboard: next?.features.contains(SharingFeature.browserKeyboard) == true,
                              supportsRemoteSecureKeyboard: next?.features.contains(SharingFeature.remoteSecureKeyboard) == true)
            }
        }
        updateSharingUI()
    }
    private func updateHealthUI(force: Bool = false) {
        guard force || preferencesWindow?.isVisible == true else { return }
        guard let peer = featurePeer else { healthLabel.stringValue = ui("Connect to the other Mac to measure input latency."); return }
        if !peer.inputReady {
            healthLabel.stringValue = ui("Reconnecting input. Clipboard and file sharing are still connected.")
            if let failure = peer.inputFailure { healthLabel.stringValue += "\n" + failure }
        }
        else if let inputHealth { healthLabel.stringValue = ui("Input connection · ") + inputHealth.label }
        else if peer.features.contains(SharingFeature.inputMetrics) { healthLabel.stringValue = ui("Input connection · Measuring latency…") }
        else { healthLabel.stringValue = ui("Update the other Mac to see input latency.") }
        if let timing = mouse.motionTimingLabel { healthLabel.stringValue += "\n" + timing }
        if !mouse.active, let message = mouse.lastEndMessage { healthLabel.stringValue += "\n" + message }
        if mouse.active { healthLabel.stringValue += ui("\nCurrent control: NearClip · ") + (mouse.mode == .receiving ? ui("The other Mac controls this Mac") : ui("This Mac controls the other Mac")) }
    }
    private func setUpdateMessage(_ message: String) {
        updateLabel.stringValue = message
        updateLabel.isHidden = message.isEmpty
    }
    private func configureUpdates() {
        guard !preview else { return }
        idleInstaller.onReady = { [weak self] in
            guard let self else { return }
            self.refreshUpdateAction()
            self.setUpdateMessage(ui("Update ready. Waiting for idle time."))
            self.idleInstallTimer?.invalidate()
            let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.checkIdleForUpdate() }
            self.idleInstallTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            self.checkIdleForUpdate()
        }
        idleInstaller.onFinish = { [weak self] success in
            guard let self else { return }
            self.idleInstallTimer?.invalidate(); self.idleInstallTimer = nil
            self.automaticRestartRequested = false
            self.refreshUpdateAction()
            if !success { self.setUpdateMessage(ui("Automatic update paused. You can try again manually.")) }
        }
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.automaticUpdateCheck() }
        updateTimer = timer; RunLoop.main.add(timer, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.automaticUpdateCheck() }
    }
    private func automaticUpdateCheck() {
        guard !preview, !terminating, UserDefaults.standard.object(forKey: "automaticUpdateChecks") as? Bool ?? true,
              Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: "lastUpdateAttempt") >= 86400 else { return }
        performUpdateCheck()
    }
    @objc private func toggleAutomaticUpdates() {
        guard !preview else { return }
        UserDefaults.standard.set(autoUpdateToggle.state == .on, forKey: "automaticUpdateChecks")
        if autoUpdateToggle.state == .on { automaticUpdateCheck() }
        else { idleInstallToggle.state = .off; toggleIdleInstall() }
    }
    private var idleInstallEnabled: Bool {
        UserDefaults.standard.bool(forKey: "SUAutomaticallyUpdate") &&
        (UserDefaults.standard.object(forKey: "automaticUpdateChecks") as? Bool ?? true)
    }
    @objc private func toggleIdleInstall() {
        guard !preview else { return }
        let enabled = idleInstallToggle.state == .on
        UserDefaults.standard.set(enabled, forKey: "SUAutomaticallyUpdate")
        if enabled {
            autoUpdateToggle.state = .on
            UserDefaults.standard.set(true, forKey: "automaticUpdateChecks")
            performUpdateCheck()
        } else {
            idleInstallTimer?.invalidate(); idleInstallTimer = nil
            let wasStaged = idleInstaller.ready
            idleInstaller.cancel()
            refreshUpdateAction()
            if quitQuery != nil { finishQuitCheck(false) }
            setUpdateMessage(wasStaged ? ui("Automatic restarts are off. The prepared update may install when you quit.") : "")
        }
    }
    private var updateWorkInProgress: Bool {
        mouse?.active == true || files.busy || dragImages.busy || draggingFile != nil ||
        heldDrop != nil || preparedDrop != nil || preparingImageID != nil || receivePanel != nil ||
        sendPanel != nil || confirmingForget || verificationAlert != nil || pairing?.busy == true || NSApp.modalWindow != nil ||
        window?.attachedSheet != nil || preferencesWindow?.attachedSheet != nil ||
        sync?.isIdle == false || sessions.values.contains { $0.transferringClipboard }
    }
    private func locallyIdle(at now: TimeInterval) -> Bool {
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)
        return idleGate.locallyReady(now: now, idleSeconds: seconds, busy: updateWorkInProgress)
    }
    private func checkIdleForUpdate() {
        guard idleInstaller.ready, idleInstallEnabled, !terminating else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if quitQuery != nil || automaticRestartRequested { return }
        guard locallyIdle(at: now) else { return }
        if idlePeerCount == 0 { beginIdleRestart(); return }
        guard let peer = featurePeer, peer.inputReady, peer.features.contains(SharingFeature.idleUpdate) else { return }
        let request = idleGate.request(peer: peer.connection, now: now)
        transport?.sendFeature(FeaturePacket(idleUpdate: request), to: peer.device)
    }
    private func receiveIdleQuery(_ query: IdleUpdateQuery, from sender: String) {
        guard let peer = featurePeer, sender == peer.device, peer.features.contains(SharingFeature.idleUpdate) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if query.idle == nil {
            let idle = !terminating && peer.inputReady && locallyIdle(at: now)
            transport?.sendFeature(FeaturePacket(idleUpdate: IdleUpdateQuery(id: query.id, idle: idle)), to: sender)
        } else {
            let granted = idleGate.receive(query, peer: peer.connection, now: now)
            if quitQuery == query.id { finishQuitCheck(granted && canRestartForUpdate(at: now)) }
            else if granted && quitQuery == nil { beginIdleRestart() }
        }
    }
    private func canRestartForUpdate(at now: TimeInterval) -> Bool {
        idleInstallEnabled && !terminating && locallyIdle(at: now) && featurePeer?.inputReady != false &&
        idleGate.peerAllowsRestart(featurePeer?.connection, count: idlePeerCount, now: now)
    }
    private func beginIdleRestart() {
        let now = ProcessInfo.processInfo.systemUptime
        guard canRestartForUpdate(at: now), idleInstaller.install() else { return }
        automaticRestartRequested = true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard automaticRestartRequested else { return .terminateNow }
        let now = ProcessInfo.processInfo.systemUptime
        guard idleInstallEnabled, locallyIdle(at: now) else {
            automaticRestartRequested = false
            return .terminateCancel
        }
        if idlePeerCount == 0 {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "idleUpdateRelaunchTime")
            return .terminateNow
        }
        guard let peer = featurePeer, peer.inputReady, peer.features.contains(SharingFeature.idleUpdate) else {
            automaticRestartRequested = false
            return .terminateCancel
        }
        // Input may resume while Sparkle is preparing the quit event.
        let query = idleGate.request(peer: peer.connection, now: now)
        quitQuery = query.id
        transport?.sendFeature(FeaturePacket(idleUpdate: query), to: peer.device)
        DispatchQueue.main.asyncAfter(deadline: .now() + IdleUpdateGate.replyLifetime) { [weak self] in
            if self?.quitQuery == query.id { self?.finishQuitCheck(false) }
        }
        return .terminateLater
    }
    private func finishQuitCheck(_ approved: Bool) {
        quitQuery = nil
        if approved { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "idleUpdateRelaunchTime") }
        else { automaticRestartRequested = false }
        NSApp.reply(toApplicationShouldTerminate: approved)
    }

    private func refreshUpdateAction() {
        let title: String
        if idleInstaller.ready { title = ui("Restart to Update") }
        else if idleInstaller.running { title = ui("Preparing Update…") }
        else { title = updateAvailable ? ui("Update…") : ui("Check for Updates") }

        updateButton.title = title
        updateButton.isEnabled = !openingUpdater && !updateChecker.checking && (!idleInstaller.running || idleInstaller.ready)
        for item in updateMenus {
            item.title = !idleInstaller.running && !updateAvailable ? ui("Check for Updates…") : title
            item.isEnabled = updateButton.isEnabled
        }
    }

    @objc private func checkUpdates() {
        guard !preview, !terminating, updateButton.isEnabled else { return }
        guard !files.busy else { alert(ui("Finish or cancel the file transfer before updating.")); return }
        if idleInstaller.ready {
            automaticRestartRequested = false
            _ = idleInstaller.install()
            return
        }
        openingUpdater = true
        refreshUpdateAction()
        setUpdateMessage(ui("Opening the update window…"))
        UpdateInstaller.open { [weak self] error in
            guard let self else { return }
            self.openingUpdater = false
            self.refreshUpdateAction()
            self.setUpdateMessage(error?.localizedDescription ?? "")
            if let error { self.alert(error.localizedDescription) }
        }
    }
    private func performUpdateCheck() {
        guard !preview, !updateChecker.checking else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastUpdateAttempt")
        setUpdateMessage(ui("Checking releases…"))
        updateChecker.check { [weak self] result in
            guard let self, !self.terminating else { return }
            switch result {
            case .success(let release):
                self.updateAvailable = false
                if let release, let latest = release.version {
                    if AppVersion.current < latest {
                        self.updateAvailable = true
                        if self.idleInstallEnabled { self.idleInstaller.start() }
                        self.setUpdateMessage(ui("%1$@ is available. Update both Macs.", "\(latest.label)"))
                    } else if latest < AppVersion.current { self.setUpdateMessage(ui("This build is newer than the public release.")) }
                    else { self.setUpdateMessage(ui("You have the latest public release.")) }
                } else { self.setUpdateMessage(ui("No public release is available yet.")) }
            case .failure:
                self.setUpdateMessage(ui("Couldn’t check for updates. Check your connection and try again."))
            }
            self.refreshUpdateAction()
            self.updateWindowSize()
        }
        refreshUpdateAction()
    }
    @objc private func openReleases() { NSWorkspace.shared.open(UpdateChecker.releasesURL) }
    private func updateSharingUI() {
        guard mouseToggle != nil else { return }
        if !preview && (mouse.offReason == .permissions || (!mouse.enabled && mouse.sharingRequested)) {
            permissions = MouseSharing.permissions
        }
        defer { refreshNeighbors(); sizeLayoutWindow() }
        mouseDetails?.isHidden = !mouseDetailsExpanded

        permissionLabel.stringValue = permissions.granted ? ui("✓ Accessibility and Input Monitoring allowed") : permissions.statusText
        permissionLabel.isHidden = permissions.granted
        preferencesPermissions.stringValue = permissionLabel.stringValue
        for row in [permissionActions, inlinePermissionActions].compactMap({ $0 as? NSStackView }) {
            for button in row.arrangedSubviews.compactMap({ $0 as? NSButton }) {
                if button.action == #selector(accessibilitySettings) { button.isHidden = permissions.accessibility && permissions.posting }
                if button.action == #selector(inputSettings) { button.isHidden = permissions.monitoring }
            }
        }
        permissionActions?.isHidden = permissions.granted
        inlinePermissionActions?.isHidden = permissions.granted || !mouse.sharingRequested || mouseDetailsExpanded
        peerVersionLabel.isHidden = featurePeer == nil
        peerVersionLabel.stringValue = AppVersion.current.peerNotice(featurePeer?.appVersion)
        peerVersionLabel.textColor = featurePeer?.appVersion == AppVersion.current ? .secondaryLabelColor : .labelColor
        updateHealthUI()
        let supportsFiles = featurePeer?.features.contains(SharingFeature.files) == true
        let supportsMouse = featurePeer?.features.contains(SharingFeature.mouse) == true
        if !DockSwipeAdapter.available { gestureHint.stringValue = ui("Gestures require a supported macOS version. Mouse and keyboard sharing are available.") }
        else if !supportsMouse { gestureHint.stringValue = ui("After connecting, NearClip checks whether the other Mac supports gestures.") }
        else if !mouse.gesturesSupported {
            let platform = featurePeer?.osMajor.map { ui("Other Mac: macOS %1$@ · ", "\($0)") } ?? ""
            gestureHint.stringValue = ui("Gestures unavailable · ") + platform + ui("Update the other Mac to check features and macOS compatibility.")
        }
        else { gestureHint.stringValue = ui("For Spaces and Mission Control, swipe with the finger count set on the controlling Mac. Gestures are in beta.") }
        gestureHint.isHidden = true
        fileButton.isEnabled = enabled && supportsFiles && !files.busy && sendPanel == nil
        menuSendFile?.isEnabled = fileButton.isEnabled
        menuRetryFiles?.isEnabled = fileButton.isEnabled && unsent?.peer == featurePeer?.device
        fileActions?.isHidden = fileCancel.isHidden && revealButton.isHidden
        swapScreens.isHidden = !mouseDetailsExpanded || !supportsMouse || mouse.active
        swapScreens.isEnabled = supportsMouse && !mouse.active
        mouseToggle.isEnabled = mouse.sharingRequested || (enabled && supportsMouse) || offlineInputDevice != nil
        inputTitle.stringValue = featurePeer?.features.contains(SharingFeature.keyboard) == true || !supportsMouse ? ui("Mouse & Keyboard") : ui("Mouse")
        mouseToggle.state = mouse.sharingRequested ? .on : .off
        inputShortcuts.isHidden = !mouse.sharingRequested || mouseDetailsExpanded || !permissions.granted
        let bindings = mouse.bindings
        let switchHint = mouse.peerSupportsNumberedSwitch && mouse.enabled && mouse.remoteEnabled ? bindings.switchHint : ""
        let returnHint = ui("%1$@ return · %2$@ turn off sharing", bindings.bringBack.label, bindings.stop.label)
        inputShortcuts.stringValue = [switchHint, returnHint].filter { !$0.isEmpty }.joined(separator: " · ")
        let inputStatus = InputSharingStatus.resolve(requested: mouse.sharingRequested, connected: supportsMouse,
            inputReady: featurePeer?.inputReady == true, permissions: permissions.granted,
            captureEnabled: mouse.enabled, peerEnabled: mouse.remoteEnabled, paused: mouse.inputPauseMessage != nil)
        inputStatusLabel.stringValue = (mouse.keyboardPausedForSecureInput || (mouse.protectedPointerAvailable && mouse.enabled && mouse.remoteEnabled && mouse.inputPauseMessage != nil)) ? mouse.protectedInputLabel : ui(inputStatus.rawValue)
        let dotColor: NSColor = inputStatus == .ready ? .systemGreen : inputStatus == .off ? .tertiaryLabelColor : .systemOrange
        inputStatusDot.layer?.backgroundColor = dotColor.cgColor
        inputStatusLabel.textColor = inputStatus == .ready ? .labelColor : .secondaryLabelColor
        if controllingPhone {
            inputStatusLabel.stringValue = "Android"
            inputStatusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        }
        arrangement.update(peerID: supportsMouse ? featurePeer?.connection.uuidString : nil,
                           localName: preview ? "My MacBook" : deviceName,
                           peerName: featurePeer?.name ?? ui("other Mac"), side: mouse.side,
                           editable: supportsMouse && !mouse.active,
                           localFrames: mouse.hasDisplayMap ? mouse.displays() : [],
                           peerFrames: mouse.hasDisplayMap ? mouse.peerDisplays : [], layout: mouse.layout, alignedEdges: mouse.alignedEdges,
                           switchHint: mouse.peerSupportsNumberedSwitch ? bindings.switchHint : "")
        arrangementHint.stringValue = mouse.active ? ui("Press %1$@ on the controlling Mac to return the pointer before arranging screens.", bindings.bringBack.label) : ui("Drag the screens to match your desk. Both Macs use this layout.")
        if !mouse.active && mouse.alignedEdges && mouse.hasDisplayMap {
            arrangementHint.stringValue = ui("Drag up or down to align the teal edges. Drag sideways to swap Macs. Click a display to use its edge.")
        } else if !mouse.active && mouse.hasDisplayMap && (mouse.displays().count > 1 || mouse.peerDisplays.count > 1) {
            arrangementHint.stringValue = ui("Click a display with a free edge to switch there. Drag to swap Macs.")
        }
        arrangementHint.isHidden = !supportsMouse
        arrangement.setAccessibilityHelp(arrangementHint.stringValue)
        if featurePeer != nil && featurePeer?.inputReady == false {
            mouseHint.stringValue = mouse.sharingRequested
                ? ui("Input sharing starts when input reconnects. Clipboard and files are still available.")
                : ui("Turn on input sharing now to start when the input connection is ready.")
        }
        else if mouse.sharingRequested && !mouse.enabled {
            if mouse.offReason == .tapTimeout {
                mouseHint.stringValue = ui("Restoring input on this Mac…")
            } else {
                mouseHint.stringValue = ui("Preference saved. Sharing resumes when this Mac reconnects.")
            }
        }
        else if offlineInputDevice != nil { mouseHint.stringValue = ui("Turn on sharing now to start when your paired Mac reconnects.") }
        else if !supportsMouse { mouseHint.stringValue = ui("Connect to share your pointer and keyboard.") }
        else if !mouse.enabled { mouseHint.stringValue = mouseSetupError ?? (mouse.keyboardSupported ? ui("Turn on sharing on both Macs.") : ui("Update the other Mac to share the keyboard.")) }
        else if let pause = mouse.inputPauseMessage { mouseHint.stringValue = pause }
        else if !mouse.remoteEnabled {
            switch mouse.remoteOffReason {
            case .tapTimeout, .suspended, .connectionChanged: mouseHint.stringValue = ui("Waiting for input to resume on the other Mac.")
            case .permissions: mouseHint.stringValue = ui("Check input permissions on the other Mac.")
            default: mouseHint.stringValue = ui("Turn on mouse sharing on the other Mac.")
            }
        }
        else {
            mouseHint.stringValue = mouse.side == .left ? ui("Move the pointer through the left edge to the other Mac.") : ui("Move the pointer through the right edge to the other Mac.")
        }
        if inputStatus == .permission { mouseHint.stringValue = ui("Allow %1$@ in System Settings.", permissions.missing.joined(separator: " · ")) }
        mouseHint.isHidden = (mouseDetailsExpanded && inputStatus == .permission) || (inputStatus == .ready && mouse.inputPauseMessage == nil && !controllingPhone)
        inputGuidance.isHidden = mouseHint.isHidden && inputShortcuts.isHidden
        fileLabel.isHidden = (fileLabel.stringValue == Self.fileHint && fileProgress.isHidden && fileActions.isHidden)
        menuMouseToggle?.state = mouse.sharingRequested ? .on : .off
        menuMouseToggle?.isEnabled = mouse.sharingRequested || mouseToggle.isEnabled
        menuMouseToggle?.title = (featurePeer?.features.contains(SharingFeature.keyboard) == true || !supportsMouse) ? ui("Share Mouse & Keyboard") : ui("Share Mouse")
        menuSwapScreens?.isEnabled = swapScreens.isEnabled
        menuScreenOrder?.title = supportsMouse ? (mouse.side == .left ? ui("Other Mac ← This Mac") : ui("This Mac → Other Mac")) : ui("Screen Layout · Waiting for a Mac")
        menuScreenOrder?.isEnabled = false
        menuMouseStop?.title = ui("Stop Input Sharing  %1$@", bindings.stop.label)
        menuMouseStop?.isEnabled = mouse.sharingRequested
    }
    @objc private func swapScreenOrder() {
        guard featurePeer?.features.contains(SharingFeature.mouse) == true, !mouse.active else { return }
        mouse.setSide(mouse.side.opposite)
    }
    @objc private func toggleMouseFromMenu() {
        guard mouse.sharingRequested || mouseToggle.isEnabled else { return }
        setMouseSharing(!mouse.sharingRequested)
        if mouseSetupError != nil { showWindow() }
    }
    @objc private func toggleMouse() { setMouseSharing(mouseToggle.state == .on) }
    private func setMouseSharing(_ requested: Bool) {
        mouseSetupError = nil
        if requested {
            guard enabled else { refresh(); return }
            if let device = offlineInputDevice {
                mouse.requestSharingWhenConnected(to: device)
                if !resumeAfterSleepIfNeeded() { transport?.reconnectNow(refreshDiscovery: true) }
                refresh()
                return
            }
            guard let peer = featurePeer, peer.features.contains(SharingFeature.mouse) else { refresh(); return }
            if !peer.inputReady {
                mouse.requestSharingWhenConnected(to: peer.device)
                refresh()
                return
            }
        }
        do { try mouse.setEnabled(requested) }
        catch {
            mouseToggle.state = .off; mouseSetupError = error.localizedDescription
            if !preview { MouseSharing.requestPermissions() }
        }
        permissions = preview ? MousePermissions(accessibility: true, posting: true, monitoring: true) : MouseSharing.permissions
        refresh()
    }
    @objc private func universalControlHelp() {
        let dialog = NSAlert(); dialog.messageText = ui("Using Apple Universal Control?")
        dialog.informativeText = ui("Universal Control links nearby Macs and iPads on the same Apple Account. To test NearClip on its own, open System Settings → Displays → Advanced and turn off pointer and keyboard sharing temporarily.\n\nFor permission errors, check Accessibility and Input Monitoring first.")
        dialog.addButton(withTitle: ui("Open Displays Settings")); dialog.addButton(withTitle: ui("Close"))
        dialog.beginSheetModal(for: NSApp.keyWindow ?? preferencesWindow) { result in
            if result == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.displays")!) }
        }
    }
    @objc private func toggleAppleRelay() {
        preventAppleRelay = relayToggle.state == .on
        sync?.preventAppleRelay = preventAppleRelay
        if !preview { UserDefaults.standard.set(preventAppleRelay, forKey: "preventAppleRelay") }
    }
    @objc private func appleClipboardHelp() {
        let dialog = NSAlert(); dialog.messageText = ui("Apple Universal Clipboard")
        dialog.informativeText = ui("Turn on clipboard protection to keep new items received through NearClip on this Mac. Other apps and items you copy again can still use Universal Clipboard.\n\nTo turn off Universal Clipboard system-wide, open System Settings → General → AirDrop & Handoff and turn off Handoff. This also affects other Continuity features.")
        dialog.addButton(withTitle: ui("Open General Settings")); dialog.addButton(withTitle: ui("Close"))
        dialog.beginSheetModal(for: NSApp.keyWindow ?? preferencesWindow) { result in
            if result == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.General-Settings.extension")!) }
        }
    }
    @objc private func keychainHelp() {
        alert(ui("NearClip stores its pairing key in your login keychain. Choose Always Allow to let the signed NearClipKeyStore helper read the key across updates. Allow grants access once.\n\nmacOS may ask again if the helper or its signature changes, or if the keychain is locked. Enter your password only in the macOS prompt."))
    }
    @objc private func stopInput() { mouse?.stop(); if window != nil { refresh() } }
    @objc private func accessibilitySettings() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }
    @objc private func inputSettings() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!) }
    @objc private func retryFiles() {
        guard let unsent, let peer = featurePeer, enabled, peer.device == unsent.peer, !files.busy else { return }
        let panel = NSAlert()
        panel.messageText = ui("Retry unsent items?")
        panel.informativeText = unsent.urls.prefix(6).map { $0.lastPathComponent }.joined(separator: "\n") +
            (unsent.urls.count > 6 ? "\n…" : "")
        panel.addButton(withTitle: ui("Retry")); panel.addButton(withTitle: ui("Cancel"))
        guard panel.runModal() == .alertFirstButtonReturn, enabled, featurePeer?.connection == peer.connection,
              !files.busy, self.unsent?.urls == unsent.urls else { return }
        self.unsent = nil; menuRetryFiles.isHidden = true
        files.sendSelection(unsent.urls, to: peer)
    }
    @objc private func sendFile() {
        guard !preview, enabled, let peer = featurePeer, peer.features.contains(SharingFeature.files), !files.busy, sendPanel == nil else { return }
        let panel = NSOpenPanel(); panel.title = ui("Send Files"); panel.canChooseDirectories = true; panel.allowsMultipleSelection = true; panel.resolvesAliases = false
        panel.message = ui("Choose up to 256 items. Folders are sent as ZIP files. Approve each item on the other Mac.")
        sendPanel = panel
        updateSharingUI()
        presentFilePanel(panel) { [weak self] response in
            guard let self else { return }
            self.sendPanel = nil
            defer { self.updateSharingUI() }
            guard response == .OK, !panel.urls.isEmpty, self.enabled, !self.files.busy, self.featurePeer?.connection == peer.connection else { return }
            self.unsent = nil; self.menuRetryFiles.isHidden = true; self.fileNotice(nil)
            self.files.sendSelection(panel.urls, to: peer)
        }
    }
    private func presentFilePanel(_ panel: NSSavePanel, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        // A visible window can be behind another app or on another Space.
        // Only attach to a window the user is already interacting with.
        if window.isKeyWindow && window.isOnActiveSpace && window.attachedSheet == nil {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.collectionBehavior.insert(.moveToActiveSpace)
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: completion)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    private func receiveFile(_ offer: FilePacket) {
        guard !preview, enabled, window.attachedSheet == nil else { files.decline(id: offer.id); return }
        let canResume = featurePeer?.features.isSuperset(of: [SharingFeature.bulk, SharingFeature.resume]) == true
        if let staged = preparedDrop, staged.usesFileTransfer, mouse.isReceivingDrop(offer.id),
           staged.consumeTransferOffer(offer) {
            directDrop = true
            releasedStage = staged
            files.accept(id: offer.id, destination: staged.transferURL, allowResume: canResume)
            return
        }
        let target = fileDestination
        fileDestination = nil
        if let drop = appDrop, mouse.isReceivingDrop(offer.id),
           drop.id == offer.id, drop.name == offer.name, Date().timeIntervalSince(drop.date) < 5 {
            do {
                let destination = try drop.stage()
                retryDestination = destination
                files.accept(id: offer.id, destination: destination, allowResume: canResume)
            }
            catch { files.decline(id: offer.id); fileLabel.stringValue = error.localizedDescription }
            return
        }
        appDrop = nil
        let finder = target.flatMap { mouse.isReceivingDrop(offer.id) && $0.id == offer.id && $0.name == offer.name && Date().timeIntervalSince($0.date) < 5 ? $0 : nil }
        if lastFileDropID == offer.id, finder == nil {
            reportDrop(offer.id, .noTarget)
            files.decline(id: offer.id)
            fileLabel.stringValue = ui("Drop over a file attachment field or a Finder folder.")
            return
        }
        if let folder = finder?.folder, let name = offer.name, !name.hasPrefix("."), let check = finder?.directory,
           let connection = featurePeer?.connection {
            // Retain the access check until it completes. Never look up the
            // window under the pointer again after the button was released.
            pendingFolderAccess = check
            check.whenReady { [weak self, weak check] approved in
                guard let self, let check, self.pendingFolderAccess === check else { return }
                self.pendingFolderAccess = nil
                guard self.files.activeID == offer.id else { return }
                guard self.enabled, self.featurePeer?.connection == connection,
                      self.lastFileDropID == offer.id, self.window.attachedSheet == nil else {
                    self.files.decline(id: offer.id)
                    return
                }
                guard let approved else {
                    self.dropLog.notice("file_drop_needs_folder_choice")
                    self.chooseFileDestination(offer, folder: folder, canResume: canResume)
                    return
                }
                self.directDrop = true
                self.folderDropID = offer.id
                self.files.accept(id: offer.id, destination: folder.appendingPathComponent(name, isDirectory: false),
                                  directory: approved, keepBoth: true, allowResume: canResume)
            }
            return
        }
        chooseFileDestination(offer, folder: nil, canResume: canResume)
    }

    private func chooseFileDestination(_ offer: FilePacket, folder: URL?, canResume: Bool) {
        let connection = featurePeer?.connection
        mouse.setFileApprovalPending(true)
        let panel = NSSavePanel(); panel.title = ui("Receive File"); panel.nameFieldStringValue = offer.name ?? ui("File")
        let remember = NSButton(checkboxWithTitle: ui("Allow drops into this folder until disconnect"), target: nil, action: nil)
        if let folder { panel.directoryURL = folder; panel.accessoryView = remember }
        panel.message = ui("From %1$@ · ", "\(featurePeer?.name ?? ui("other Mac"))") + ByteCountFormatter.string(fromByteCount: offer.size ?? 0, countStyle: .file) + ui("\nChoose a folder and click Receive.")
        panel.prompt = ui("Receive"); panel.canCreateDirectories = true; receivePanel = panel
        presentFilePanel(panel) { [weak self] response in
            guard let self, self.receivePanel === panel else { return }; self.receivePanel = nil
            defer { self.mouse.setFileApprovalPending(false) }
            if response == .OK, let url = panel.url, self.enabled, self.featurePeer?.connection == connection, self.files.activeID == offer.id {
                if folder != nil, remember.state == .on { self.approvedDropDirectory = try? ReceiveDirectory(url.deletingLastPathComponent()) }
                if self.incomingReceipts.ids.contains(offer.id) { self.folderDropID = offer.id }
                self.files.accept(id: offer.id, destination: url, allowResume: canResume)
            }
            else { self.files.decline(id: offer.id) }
        }
    }
    @objc private func cancelFile() { files.cancel() }
    @objc private func revealFile() { if let receivedFile { NSWorkspace.shared.activateFileViewerSelecting([receivedFile]) } }
    #if NEARCLIP_DIAGNOSTICS
    private func renderPreview() {
        if CommandLine.arguments.contains("--edge") {
            let edgePreview = ControlEdgeIndicator.previewView()
            let size = edgePreview.frame.size
            window.contentView = edgePreview; window.setContentSize(size)
        }
        sizeLayoutWindow()
        if CommandLine.arguments.contains("--devices") {
            for entry in statusItem.menu?.items ?? [] where !entry.isHidden && !entry.isSeparatorItem {
                print("Menu · " + entry.title)
            }
        }
        let previewWindow: NSWindow = CommandLine.arguments.contains("--settings") ? preferencesWindow : (mouseDetailsExpanded ? layoutWindow : window)
        previewWindow.contentView?.layoutSubtreeIfNeeded()
        guard let index = CommandLine.arguments.firstIndex(of: "--render-preview"), CommandLine.arguments.count > index + 1,
              let view = previewWindow.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { NSApp.terminate(nil); return }
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])) }
        NSApp.terminate(nil)
    }
    #endif
}

private extension AppDelegate {
    @objc func toggleCrashReminder() {
        crashMenu.isHidden = true
        guard !preview else { return }
        if crashReminder.state == .on {
            UserDefaults.standard.set(Date(), forKey: Self.crashCutoffKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.crashCutoffKey)
        }
    }

    @objc func reviewCrash() {
        showSettings()
        preferencesWindow.select(.privacy)
        guard crashReview.isEnabled, preferencesWindow.attachedSheet == nil else { return }
        crashReview.isEnabled = false
        crashStatus.isHidden = true
        findCrash(after: .distantPast, manual: true)
    }

    func findCrash(after cutoff: Date, manual: Bool) {
        let previewOnly = preview
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
            let result = Result { previewOnly ? nil : try CrashReport.latest(in: folder, after: cutoff) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !manual {
                    guard UserDefaults.standard.object(forKey: Self.crashCutoffKey) as? Date == cutoff else { return }
                    if case .success(.some) = result { self.crashMenu.isHidden = false }
                    return
                }
                self.crashReview.isEnabled = true
                switch result {
                case .failure:
                    self.crashStatus.stringValue = ui("Couldn’t read crash reports on this Mac.")
                case .success(nil):
                    self.crashStatus.stringValue = ui("No readable NearClip crash report found on this Mac.")
                case .success(let entry?):
                    guard self.preferencesWindow.isVisible, self.preferencesWindow.attachedSheet == nil else { return }
                    self.presentCrashSummary(entry.report)
                    if let previous = UserDefaults.standard.object(forKey: Self.crashCutoffKey) as? Date {
                        UserDefaults.standard.set(max(previous, entry.date), forKey: Self.crashCutoffKey)
                    }
                    self.crashMenu.isHidden = true
                    return
                }
                self.crashStatus.isHidden = false
            }
        }
    }

    @objc func crashPrivacyDetails() {
        let dialog = NSAlert()
        dialog.messageText = ui("Crash report privacy")
        dialog.informativeText = ui("The summary includes app and macOS versions, the crash type, and locations in the NearClip executable. Clipboard contents, keystrokes, file paths, and device identifiers are excluded. Only opening a GitHub draft sends the summary. Posting the issue makes it public.")
        dialog.addButton(withTitle: ui("Close"))
        dialog.beginSheetModal(for: preferencesWindow)
    }

    func presentCrashSummary(_ report: CrashReport) {
        let dialog = NSAlert()
        dialog.messageText = ui("Crash report preview")
        dialog.informativeText = ui("Opening a draft sends the summary below to GitHub. You choose whether to publish the issue.")
        let summary = NSTextField(wrappingLabelWithString: report.summary)
        summary.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        summary.isSelectable = true
        summary.preferredMaxLayoutWidth = 380
        summary.frame.size = NSSize(width: 380, height: ceil(summary.fittingSize.height))
        dialog.accessoryView = summary
        dialog.addButton(withTitle: ui("Open GitHub Draft…"))
        dialog.addButton(withTitle: ui("Close"))
        dialog.beginSheetModal(for: preferencesWindow) { [weak self] response in
            guard response == .alertFirstButtonReturn, self?.preview == false else { return }
            if !NSWorkspace.shared.open(report.issueDraft) {
                self?.crashStatus.stringValue = ui("Couldn’t open GitHub in your browser.")
                self?.crashStatus.isHidden = false
            }
        }
    }
}

@main
struct NearClipMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate(); app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
