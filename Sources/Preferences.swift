import Foundation
import Carbon

struct DirectPeer: Codable, Equatable {
    let host: String
    let port: UInt16
    let device: String
}

struct ConnectionAddress: Equatable {
    let host: String
    let port: UInt16
    init(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let split = value.lastIndex(of: ":"), let port = UInt16(value[value.index(after: split)...]), port > 0 else {
            throw ClipError.invalid(ui("Enter a hostname and port, such as my-mac.local:54321."))
        }
        var host = String(value[..<split])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty, host.utf8.count <= 253,
              !host.contains(where: { $0.isWhitespace }),
              !host.contains("/"), !host.contains("@"), !host.contains("[") , !host.contains("]") else {
            throw ClipError.invalid(ui("Enter an IP address or a .local hostname."))
        }
        self.host = host; self.port = port
    }
}

enum CloseBehavior: Int {
    case ask = 0, keepRunning = 1, quit = 2
}

// A remembered choice is bound to the authenticated device AND pairing key.
// A new pairing must never inherit an old input-sharing choice.
struct InputConsent: Codable, Equatable {
    let peer: String
    let group: String
    func peer(for pairingCode: String) -> String? {
        guard UUID(uuidString: peer) != nil, (try? PairCode.group(pairingCode)) == group else { return nil }
        return peer
    }
}

// Discovery is open on first use. A trusted setup requires an explicit invitation.
// Re-authenticating an existing peer must not cancel an invitation the user opened.
struct PairingAccess {
    private(set) var hasTrustedPeer: Bool
    private let previouslyPaired: Bool
    init(hasTrustedPeer: Bool, previouslyPaired: Bool = false) {
        self.hasTrustedPeer = hasTrustedPeer
        self.previouslyPaired = previouslyPaired
    }
    var needsInitialSetup: Bool { !hasTrustedPeer && !previouslyPaired }
    private var invited = false
    var isOpen: Bool { needsInitialSetup || invited }
    mutating func open() { invited = true }
    mutating func close() { invited = false }
    mutating func didPair() { hasTrustedPeer = true; invited = false }
    mutating func didAuthenticate() { hasTrustedPeer = true }
}

enum ShortcutAction: Int, CaseIterable {
    case left, right, bringBack, stop
    var title: String {
        switch self {
        case .left: return ui("Switch to the left Mac")
        case .right: return ui("Switch to the right Mac")
        case .bringBack: return ui("Return to this Mac")
        case .stop: return ui("Stop mouse and keyboard sharing")
        }
    }
    var optional: Bool { self == .left || self == .right }
}

struct InputChord: Codable, Equatable {
    let code: Int
    let flags: UInt64
    static let mask: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    // Number-row shortcuts also work on the numeric keypad, as in earlier builds.
    private static let keypad = [82:29, 83:18, 84:19, 85:20, 86:21, 87:23, 88:22, 89:26, 91:28, 92:25]
    private static let special = [36:"↩", 48:"⇥", 49:"Space", 51:"⌫", 53:"Esc",
                                  123:"←", 124:"→", 125:"↓", 126:"↑",
                                  122:"F1", 120:"F2", 99:"F3", 118:"F4", 96:"F5", 97:"F6",
                                  98:"F7", 100:"F8", 101:"F9", 109:"F10", 103:"F11", 111:"F12"]
    private static let spokenSpecial = [36:"Return", 48:"Tab", 49:"Space", 51:"Delete", 53:"Escape",
                                        123:"Left Arrow", 124:"Right Arrow", 125:"Down Arrow", 126:"Up Arrow",
                                        122:"F1", 120:"F2", 99:"F3", 118:"F4", 96:"F5", 97:"F6",
                                        98:"F7", 100:"F8", 101:"F9", 109:"F10", 103:"F11", 111:"F12"]
    private static let printable: Set<Int> = Set(0...50).subtracting([10, 36, 48, 49])
    var valid: Bool {
        let modifiers = CGEventFlags(rawValue: flags)
        guard flags == flags & Self.mask.rawValue,
              !modifiers.intersection([.maskControl, .maskAlternate, .maskCommand]).isEmpty,
              Self.special[code] != nil || Self.printable.contains(code) else { return false }
        return !(code == 53 && modifiers == [.maskAlternate, .maskCommand])
    }
    static func fromEvent(code: Int, flags: UInt64) -> Self? {
        let code = keypad[code] ?? code
        // macOS marks arrow and function keys with Fn even on keyboards with dedicated keys.
        if flags & CGEventFlags.maskSecondaryFn.rawValue != 0 && !(special[code]?.hasPrefix("F") == true || (123...126).contains(code)) { return nil }
        let chord = Self(code: code, flags: flags & mask.rawValue)
        return chord.valid ? chord : nil
    }
    var label: String {
        let mods = CGEventFlags(rawValue: flags)
        let prefix = [(CGEventFlags.maskControl, "⌃"), (.maskAlternate, "⌥"), (.maskShift, "⇧"), (.maskCommand, "⌘")]
            .filter { mods.contains($0.0) }.map { $0.1 }.joined()
        return prefix + (Self.special[code] ?? printableLabel)
    }
    var spokenLabel: String {
        let mods = CGEventFlags(rawValue: flags)
        let modNames = [(CGEventFlags.maskControl, "Control"), (.maskAlternate, "Option"), (.maskShift, "Shift"), (.maskCommand, "Command")]
            .filter { mods.contains($0.0) }.map { $0.1 }
        return (modNames + [Self.spokenSpecial[code] ?? printableLabel]).joined(separator: " ")
    }
    private var printableLabel: String {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData),
              let bytes = CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()) else { return "#\(code)" }
        var chars = [UniChar](repeating: 0, count: 8), dead: UInt32 = 0, count = 0
        let status = UCKeyTranslate(UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self),
                                    UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &count, &chars)
        return status == noErr && count > 0 ? String(utf16CodeUnits: chars, count: count).uppercased() : "#\(code)"
    }
}

struct InputBindings: Codable, Equatable {
    var left: InputChord? = InputChord(code: 18, flags: 0xC0000)
    var right: InputChord? = InputChord(code: 19, flags: 0xC0000)
    var bringBack = InputChord(code: 53, flags: 0x80000)
    var stop = InputChord(code: 53, flags: 0xC0000)
    subscript(_ action: ShortcutAction) -> InputChord? {
        switch action { case .left: return left; case .right: return right; case .bringBack: return bringBack; case .stop: return stop }
    }
    func replacing(_ action: ShortcutAction, with chord: InputChord?) -> Self? {
        guard chord?.valid == true || (chord == nil && action.optional),
              chord == nil || !ShortcutAction.allCases.contains(where: { $0 != action && self[$0] == chord }) else { return nil }
        var next = self
        switch action {
        case .left: next.left = chord
        case .right: next.right = chord
        case .bringBack: if let chord { next.bringBack = chord }
        case .stop: if let chord { next.stop = chord }
        }
        return next
    }
    var switchHint: String {
        [left.map { ui("%1$@ left", $0.label) }, right.map { ui("%1$@ right", $0.label) }]
            .compactMap { $0 }.joined(separator: " · ")
    }
    static let preferenceKey = "inputShortcuts.v1"
    static func load(from defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: preferenceKey), let value = try? JSONDecoder().decode(Self.self, from: data),
           ShortcutAction.allCases.allSatisfy({ value.replacing($0, with: value[$0]) != nil }) { return value }
        var result = Self()
        switch defaults.string(forKey: "macSwitchShortcut") {
        case "controlShift":
            result.left = InputChord(code: 18, flags: 0x60000); result.right = InputChord(code: 19, flags: 0x60000)
        case "off": result.left = nil; result.right = nil
        default: break
        }
        return result
    }
}
