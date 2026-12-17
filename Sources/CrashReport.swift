import Foundation
import Darwin

/// Export only fields constructed below. Never forward an IPS file or its free-text fields.
struct CrashReport {
    let summary: String

    var issueDraft: URL {
        var url = URLComponents(string: "https://github.com/iyk2h/nearclip-releases/issues/new")!
        url.queryItems = [URLQueryItem(name: "title", value: "NearClip crash"),
                          URLQueryItem(name: "body", value: summary)]
        return url.url!
    }

    private static func version(_ value: Any?) -> String? {
        guard let value = value as? String, value.utf8.count <= 32,
              value.range(of: #"\A[0-9]+(\.[0-9]+){0,3}\z"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    static func parse(_ data: Data) -> CrashReport? {
        guard let newline = data.firstIndex(of: 10),
              let meta = (try? JSONSerialization.jsonObject(with: data[..<newline])) as? [String: Any],
              meta["bug_type"] as? String == "309", meta["bundleID"] as? String == "dev.nearclip.mac",
              let body = (try? JSONSerialization.jsonObject(with: data.suffix(from: newline + 1))) as? [String: Any],
              let bundle = body["bundleInfo"] as? [String: Any], bundle["CFBundleIdentifier"] as? String == "dev.nearclip.mac",
              let exception = body["exception"] as? [String: Any] else { return nil }
        let app = version(bundle["CFBundleShortVersionString"]) ?? "?"
        let build = version(bundle["CFBundleVersion"]) ?? "?"
        let os = (body["osVersion"] as? [String: Any])?["train"] as? String ?? ""
        var lines = ["NearClip \(app) (build \(build))"]
        if os.hasPrefix("macOS "), let number = version(String(os.dropFirst(6))) { lines.append("macOS \(number)") }
        let types = ["EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_BREAKPOINT", "EXC_CRASH", "EXC_RESOURCE", "EXC_GUARD", "EXC_SOFTWARE"]
        let signals = ["SIGSEGV", "SIGBUS", "SIGABRT", "SIGTRAP", "SIGILL", "SIGFPE", "SIGKILL", "SIGTERM", "SIGSYS"]
        if let type = exception["type"] as? String, types.contains(type) { lines.append(type) }
        if let signal = exception["signal"] as? String, signals.contains(signal) { lines.append(signal) }
        if let threads = body["threads"] as? [[String: Any]], let index = body["faultingThread"] as? Int,
           threads.indices.contains(index), let frames = threads[index]["frames"] as? [[String: Any]],
           let images = body["usedImages"] as? [[String: Any]],
           let image = images.firstIndex(where: { $0["name"] as? String == "NearClip" }),
           let id = images[image]["uuid"] as? String, let uuid = UUID(uuidString: id) {
            let offsets = frames.compactMap { frame -> String? in
                guard frame["imageIndex"] as? Int == image, let offset = frame["imageOffset"] as? UInt32 else { return nil }
                return String(offset, radix: 16)
            }.prefix(8)
            if !offsets.isEmpty {
                lines.append("Binary UUID: " + uuid.uuidString)
                lines.append("NearClip frame offsets (hex): " + offsets.joined(separator: ", "))
            }
        }
        return CrashReport(summary: lines.joined(separator: "\n"))
    }

    static func latest(in folder: URL, after cutoff: Date) throws -> (report: CrashReport, date: Date)? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
        let candidates = files.compactMap { url -> (URL, Date)? in
            guard url.lastPathComponent.hasPrefix("NearClip-"), url.pathExtension == "ips",
                  let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true, info.isSymbolicLink != true,
                  let date = info.contentModificationDate, date > cutoff else { return nil }
            return (url, date)
        }.sorted { $0.1 > $1.1 }
        let limit = 8 * 1024 * 1024
        for (url, date) in candidates {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var stat = Darwin.stat()
            guard fstat(fd, &stat) == 0, (stat.st_mode & S_IFMT) == S_IFREG, stat.st_size <= limit,
                  let data = try? file.read(upToCount: limit + 1), data.count <= limit,
                  let report = parse(data) else { continue }
            return (report, date)
        }
        return nil
    }
}
