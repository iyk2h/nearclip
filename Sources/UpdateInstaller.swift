import AppKit
import Security

enum UpdateInstaller {
    static func verifiedHelper(in bundle: Bundle = .main) throws -> URL {
        let url = bundle.bundleURL.appendingPathComponent("Contents/Helpers/NearClipUpdater.app")
        var own: SecCode?, ownStatic: SecStaticCode?, requirement: SecRequirement?, raw: CFString?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &ownStatic) == errSecSuccess, let ownStatic,
              SecCodeCopyDesignatedRequirement(ownStatic, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &raw) == errSecSuccess, let raw else {
            throw ClipError.invalid(ui("Couldn’t verify the app signature."))
        }
        let text = raw as String
        guard text.contains("identifier \"dev.nearclip.mac\""), text.contains("certificate"), !text.contains("cdhash") else {
            throw ClipError.invalid(ui("Install the public release to use in-app updates."))
        }
        let helperText = text.replacingOccurrences(of: "identifier \"dev.nearclip.mac\"", with: "identifier \"dev.nearclip.updater\"")
        var expected: SecRequirement?, helper: SecStaticCode?
        guard SecRequirementCreateWithString(helperText as CFString, [], &expected) == errSecSuccess,
              SecStaticCodeCreateWithPath(url as CFURL, [], &helper) == errSecSuccess, let helper,
              SecStaticCodeCheckValidity(helper, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), expected) == errSecSuccess else {
            throw ClipError.invalid(ui("Couldn’t verify the updater signature. Reinstall the official app."))
        }
        return url
    }
    private static func matchesVerifiedUpdater(pid: pid_t) -> Bool {
        var own: SecCode?, ownStatic: SecStaticCode?, requirement: SecRequirement?, raw: CFString?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &ownStatic) == errSecSuccess, let ownStatic,
              SecCodeCopyDesignatedRequirement(ownStatic, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &raw) == errSecSuccess, let raw else { return false }
        let text = (raw as String).replacingOccurrences(of: "identifier \"dev.nearclip.mac\"", with: "identifier \"dev.nearclip.updater\"")
        var expected: SecRequirement?, guest: SecCode?
        let attributes: NSDictionary = [kSecGuestAttributePid as String: pid]
        guard SecRequirementCreateWithString(text as CFString, [], &expected) == errSecSuccess, let expected,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else { return false }
        return SecCodeCheckValidity(guest, SecCSFlags(rawValue: kSecCSStrictValidate), expected) == errSecSuccess
    }
    static func open(completion: @escaping (Error?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try verifiedHelper() }
            DispatchQueue.main.async {
                switch result {
                case .failure(let error): completion(error)
                case .success(let url):
                    if let running = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.nearclip.updater")
                        .first(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }),
                       matchesVerifiedUpdater(pid: running.processIdentifier) {
                        running.activate(options: [.activateAllWindows]); completion(nil); return
                    }
                    let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
                    configuration.createsNewApplicationInstance = true
                    configuration.arguments = ["-AppleLanguages", "(\(AppLanguage.current))"]
                    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                        DispatchQueue.main.async { completion(error) }
                    }
                }
            }
        }
    }
}

// A private pipe connects this process to the verified updater it launches.
// R means Sparkle has staged a signed update; I permits that helper to relaunch.
final class IdleUpdateInstaller {
    private var attempt: UUID?
    private var process: Process?
    private var command: FileHandle?
    private(set) var ready = false
    var running: Bool { attempt != nil }
    var onReady: (() -> Void)?
    var onFinish: ((Bool) -> Void)?

    func start() {
        guard !running else { return }
        let id = UUID()
        attempt = id
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try UpdateInstaller.verifiedHelper() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.attempt == id else { return }
                do {
                    let helper = try result.get()
                    guard NSRunningApplication.runningApplications(withBundleIdentifier: "dev.nearclip.updater").allSatisfy({
                        $0.bundleURL?.standardizedFileURL != helper.standardizedFileURL
                    }) else { self.finish(id, success: false); return }
                    let task = Process(), input = Pipe(), output = Pipe()
                    task.executableURL = helper.appendingPathComponent("Contents/MacOS/NearClipUpdater")
                    task.arguments = ["--automatic", "-AppleLanguages", "(\(AppLanguage.current))"]
                    task.environment = [:]
                    task.standardInput = input
                    task.standardOutput = output
                    let reader = output.fileHandleForReading
                    reader.readabilityHandler = { [weak self] handle in
                        let data = handle.availableData
                        if data.isEmpty { handle.readabilityHandler = nil; return }
                        guard data.contains(0x52) else { return }
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.attempt == id else { return }
                            self.ready = true
                            self.onReady?()
                        }
                    }
                    task.terminationHandler = { [weak self] task in
                        reader.readabilityHandler = nil
                        DispatchQueue.main.async { [weak self] in
                            self?.finish(id, success: task.terminationStatus == 0)
                        }
                    }
                    let writer = input.fileHandleForWriting
                    _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                    do { try task.run() } catch { reader.readabilityHandler = nil; throw error }
                    self.process = task
                    self.command = writer
                } catch { self.finish(id, success: false) }
            }
        }
    }

    func install() -> Bool {
        guard ready, let command, process?.isRunning == true else { return false }
        do { try command.write(contentsOf: Data([0x49])); return true }
        catch { return false }
    }

    func cancel(hostQuitting: Bool = false) {
        if !hostQuitting { try? command?.write(contentsOf: Data([0x43])) }
        attempt = nil
        ready = false
        try? command?.close()
        command = nil
        process = nil
    }

    private func finish(_ id: UUID, success: Bool) {
        guard attempt == id else { return }
        cancel(hostQuitting: true)
        onFinish?(success)
    }
}
