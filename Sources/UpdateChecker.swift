import Foundation

struct PublicRelease: Decodable {
    struct Asset: Decodable { let name: String; let browser_download_url: URL }
    let tag_name: String
    let html_url: URL
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    var version: AppVersion? { AppVersion.releaseTag(tag_name) }
    static func trustedURL(_ url: URL, download: Bool = false) -> Bool {
        guard url.scheme == "https", url.host == "github.com", url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil else { return false }
        let parts = url.pathComponents
        return parts.count >= (download ? 7 : 6) && Array(parts.prefix(5)) == ["/", "iyk2h", "nearclip-releases", "releases", download ? "download" : "tag"] && !parts.contains("..")
    }
    var downloadURL: URL? {
        assets.first { $0.name.hasPrefix("NearClip-") && $0.name.hasSuffix("-macOS.dmg") && Self.trustedURL($0.browser_download_url, download: true) }?.browser_download_url
    }
    static func newest(_ data: Data, includeBeta: Bool) throws -> Self? {
        guard data.count <= 2 * 1024 * 1024 else { throw ClipError.invalid(ui("Update response exceeds the size limit.")) }
        let releases = try JSONDecoder().decode([Self].self, from: data)
        return releases.filter { !$0.draft && (includeBeta || !$0.prerelease) && $0.version != nil && trustedURL($0.html_url) && $0.downloadURL != nil }
            .max { $0.version! < $1.version! }
    }
}

final class UpdateChecker: NSObject, URLSessionTaskDelegate {
    static let releasesURL = URL(string: "https://github.com/iyk2h/nearclip-releases/releases")!
    private(set) var checking = false
    private var session: URLSession?
    private var task: URLSessionDataTask?
    // No cookies, credentials, pairing metadata, or clipboard data are sent.
    func check(includeBeta: Bool = true, completion: @escaping (Result<PublicRelease?, Error>) -> Void) {
        guard !checking else { return }; checking = true
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12; config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil); self.session = session
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/iyk2h/nearclip-releases/releases?per_page=100")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("NearClip-Update-Check", forHTTPHeaderField: "User-Agent")
        task = session.dataTask(with: request) { [weak self] data, response, error in
            let result: Result<PublicRelease?, Error>
            if let error { result = .failure(error) }
            else if let response = response as? HTTPURLResponse, response.statusCode == 200, let data {
                result = Result { try PublicRelease.newest(data, includeBeta: includeBeta) }
            } else { result = .failure(ClipError.invalid(ui("Couldn’t check for updates. Try again shortly."))) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking = false; self.task = nil; self.session?.finishTasksAndInvalidate(); self.session = nil
                completion(result)
            }
        }
        task?.resume()
    }
    func cancel() { task?.cancel(); task = nil; session?.invalidateAndCancel(); session = nil; checking = false }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // A moved repository must be reviewed in an app update.
    }
}

// Only a fresh answer from the current authenticated connection can authorize
// an automatic restart. The peer never chooses the update or starts an install.
struct IdleUpdateQuery: Codable {
    let id: UUID
    var idle: Bool? = nil
}

struct IdleUpdateGate {
    static let quietPeriod: TimeInterval = 300
    static let replyLifetime: TimeInterval = 3
    private var topologyChanged: TimeInterval
    private var pending: (id: UUID, peer: UUID, time: TimeInterval)?
    private var approval: (peer: UUID, time: TimeInterval)?

    init(now: TimeInterval) { topologyChanged = now }

    func locallyReady(now: TimeInterval, idleSeconds: TimeInterval, busy: Bool) -> Bool {
        !busy && idleSeconds.isFinite && idleSeconds >= Self.quietPeriod && now - topologyChanged >= Self.quietPeriod
    }

    mutating func request(peer: UUID, now: TimeInterval) -> IdleUpdateQuery {
        let query = IdleUpdateQuery(id: UUID())
        pending = (query.id, peer, now)
        approval = nil
        return query
    }

    mutating func receive(_ reply: IdleUpdateQuery, peer: UUID, now: TimeInterval) -> Bool {
        guard let pending, pending.peer == peer, reply.id == pending.id, let idle = reply.idle else { return false }
        self.pending = nil
        guard idle, (0...Self.replyLifetime).contains(now - pending.time) else { return false }
        approval = (peer, pending.time)
        return true
    }

    func peerAllowsRestart(_ peer: UUID?, count: Int, now: TimeInterval) -> Bool {
        if count == 0 { return peer == nil }
        guard count == 1, let approval, approval.peer == peer else { return false }
        return (0...Self.replyLifetime).contains(now - approval.time)
    }
}
