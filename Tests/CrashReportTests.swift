import Foundation

func crashReportTests() throws {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: directory) }
    let uuid = "AABBCCDD-1111-2222-3333-444455556666"
    let secret = "PRIVATE-FIXTURE"
    func ips(bundle: String = "dev.nearclip.mac", kind: String = "309", version: String = "0.4.4") throws -> Data {
        let metadata = ["bug_type": kind, "bundleID": bundle, "incident_id": secret]
        let report: [String: Any] = [
            "bundleInfo": ["CFBundleIdentifier": bundle, "CFBundleVersion": "78", "CFBundleShortVersionString": version],
            "exception": ["type": "EXC_BREAKPOINT", "signal": "SIGTRAP", "message": secret],
            "osVersion": ["train": "macOS 15.4.1"], "asi": [secret], "procPath": secret,
            "usedImages": [["name": "NearClip", "uuid": uuid], ["name": secret]],
            "threads": [["frames": [["imageIndex": 1, "imageOffset": 123], ["imageIndex": 0, "imageOffset": 512, "symbol": secret]]]],
            "faultingThread": 0
        ]
        return try JSONSerialization.data(withJSONObject: metadata) + Data([10]) + JSONSerialization.data(withJSONObject: report)
    }
    let valid = try ips()
    let expected = "NearClip 0.4.4 (build 78)\nmacOS 15.4.1\nEXC_BREAKPOINT\nSIGTRAP\nBinary UUID: " + uuid + "\nNearClip frame offsets (hex): 200"
    let parsed = CrashReport.parse(valid)
    try Check.that(parsed?.summary == expected, "crash summary includes only approved fields and NearClip frame offsets")
    let url = parsed.flatMap { URLComponents(url: $0.issueDraft, resolvingAgainstBaseURL: false) }
    try Check.that(url?.host == "github.com" && url?.path == "/iyk2h/nearclip-releases/issues/new" &&
        url?.queryItems?.first(where: { $0.name == "body" })?.value == expected, "GitHub draft receives exactly the reviewed summary")
    try Check.that(try CrashReport.parse(ips(bundle: "another.app")) == nil, "another app's crash is excluded")
    try Check.that(try CrashReport.parse(ips(kind: "288")) == nil, "non-crash diagnostics are excluded")
    try Check.that(try CrashReport.parse(ips(version: secret))?.summary.contains(secret) == false, "untrusted text cannot enter the version field")
    try Check.that(CrashReport.parse(Data("invalid".utf8)) == nil, "partial or malformed reports are ignored")
    let source = directory.appendingPathComponent("NearClip-fixture.ips")
    try valid.write(to: source)
    let older = Date(timeIntervalSince1970: 1_000_000)
    try manager.setAttributes([.modificationDate: older], ofItemAtPath: source.path)
    try Data("incomplete".utf8).write(to: directory.appendingPathComponent("NearClip-new.ips"))
    try manager.createSymbolicLink(at: directory.appendingPathComponent("NearClip-link.ips"), withDestinationURL: source)
    try valid.write(to: directory.appendingPathComponent("Another-fixture.ips"))
    try Check.that(try CrashReport.latest(in: directory, after: .distantPast)?.date == older, "latest readable report skips damaged files, links and other processes")
    try Check.that(try CrashReport.latest(in: directory, after: older) == nil, "reminders skip reports predating consent or already reviewed")
    try Check.that(try CrashReport.latest(in: directory.appendingPathComponent("missing"), after: .distantPast) == nil, "a Mac without reports has an empty state")
}
