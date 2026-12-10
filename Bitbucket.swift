import Foundation
import Security

/// One pull request, reduced to what the panel shows. `updated` is epoch seconds.
struct PullRequest: Equatable {
    let id: Int
    let repo: String
    let title: String
    let author: String
    let url: String
    let updated: Double
    let draft: Bool
    let approvals: Int
    let changesRequested: Bool
    let iApproved: Bool
}

/// Parses Bitbucket's ISO 8601 timestamps, with or without a fractional part.
func parseBitbucketDate(_ s: String) -> Double? {
    var base = s
    var fraction = 0.0
    if let dot = s.firstIndex(of: ".") {
        var end = s.index(after: dot)
        while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
        let digits = s[s.index(after: dot)..<end]
        guard !digits.isEmpty, let f = Double("0." + digits) else { return nil }
        fraction = f
        base = String(s[..<dot]) + String(s[end...])
    }
    guard let date = ISO8601DateFormatter().date(from: base) else { return nil }
    return date.timeIntervalSince1970 + fraction
}

/// Parses one page of the pull request list. Returns nil when the body is not JSON.
func parsePullRequestPage(_ data: Data, myUUID: String) -> (prs: [PullRequest], next: URL?)? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var prs: [PullRequest] = []
    for v in (root["values"] as? [[String: Any]]) ?? [] {
        guard let id = v["id"] as? Int else { continue }
        let repo = (((v["destination"] as? [String: Any])?["repository"]) as? [String: Any])?["slug"] as? String ?? ""
        let author = (v["author"] as? [String: Any])?["display_name"] as? String ?? ""
        let url = (((v["links"] as? [String: Any])?["html"]) as? [String: Any])?["href"] as? String ?? ""
        let updated = (v["updated_on"] as? String).flatMap(parseBitbucketDate) ?? 0
        var approvals = 0
        var changes = false
        var mineApproved = false
        for p in (v["participants"] as? [[String: Any]]) ?? [] {
            let approved = p["approved"] as? Bool ?? false
            if approved { approvals += 1 }
            if p["state"] as? String == "changes_requested" { changes = true }
            if approved, ((p["user"] as? [String: Any])?["uuid"] as? String) == myUUID { mineApproved = true }
        }
        prs.append(PullRequest(id: id, repo: repo, title: v["title"] as? String ?? "", author: author, url: url,
                               updated: updated, draft: v["draft"] as? Bool ?? false, approvals: approvals,
                               changesRequested: changes, iApproved: mineApproved))
    }
    let next = (root["next"] as? String).flatMap { URL(string: $0) }
    return (prs, next)
}

/// PRs waiting for my review: not drafts, not yet approved by me. Newest first.
func toReview(_ prs: [PullRequest]) -> [PullRequest] {
    prs.filter { !$0.draft && !$0.iApproved }.sorted { $0.updated > $1.updated }
}

/// My own PRs, without drafts. Newest first.
func mine(_ prs: [PullRequest]) -> [PullRequest] {
    prs.filter { !$0.draft }.sorted { $0.updated > $1.updated }
}

/// Turns "web-app, Workspace/api\nhttps://bitbucket.org/w/scanner/" into lowercase repo slugs, in order, without duplicates.
func parseRepoList(_ text: String) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for part in text.split(whereSeparator: { $0 == "," || $0 == "\n" }) {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.split(separator: "/").last else { continue }
        let slug = last.lowercased()
        if seen.insert(slug).inserted { out.append(slug) }
    }
    return out
}

// MARK: - Fetching

struct BitbucketAccount: Equatable {
    var email: String
    var workspace: String
    var repos: [String]
    var userUUID: String
}

enum PRFetchError: Error, Equatable { case auth, rateLimited, network, keychain }

struct PRSnapshot {
    var toReview: [PullRequest]
    var mine: [PullRequest]
    var failedRepos: [String]
    var error: PRFetchError?
    var fetchedAt: Double
}

/// Sends a request and reports (body, HTTP status, error). The status is 0 on a network error.
typealias Transport = (URLRequest, @escaping (Data?, Int, Error?) -> Void) -> Void

/// True only for https://api.bitbucket.org URLs: the one host that may receive the Authorization header.
func isBitbucketAPI(_ url: URL?) -> Bool {
    guard let u = url, u.scheme?.lowercased() == "https", u.host?.lowercased() == "api.bitbucket.org",
          u.user == nil, u.port == nil || u.port == 443 else { return false }
    return true
}

/// Refuses redirects to any other host, so the manually set Authorization header can't travel along.
final class BitbucketRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(isBitbucketAPI(request.url) ? request : nil)
    }
}

/// No disk or memory cache (Bitbucket sends max-age=900, and a cached entry would hold the Authorization
/// header in Cache.db), no cookies, no stored credentials.
func bitbucketSessionConfiguration() -> URLSessionConfiguration {
    let c = URLSessionConfiguration.ephemeral
    c.urlCache = nil
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    c.httpCookieStorage = nil
    c.httpShouldSetCookies = false
    c.urlCredentialStorage = nil
    c.timeoutIntervalForRequest = 20
    return c
}

/// The session every Bitbucket call uses (fetcher, checkLogin, checkRepos). Never URLSession.shared.
let bitbucketSession = URLSession(configuration: bitbucketSessionConfiguration(), delegate: BitbucketRedirectGuard(), delegateQueue: nil)

/// Per-request settings: always go to the network, 20 s timeout.
func bitbucketPrepared(_ request: URLRequest) -> URLRequest {
    var r = request
    r.timeoutInterval = 20
    r.cachePolicy = .reloadIgnoringLocalCacheData
    return r
}

let urlSessionTransport: Transport = { request, completion in
    bitbucketSession.dataTask(with: bitbucketPrepared(request)) { data, response, error in
        completion(data, (response as? HTTPURLResponse)?.statusCode ?? 0, error)
    }.resume()
}

func basicAuth(email: String, token: String) -> String {
    "Basic " + Data("\(email):\(token)".utf8).base64EncodedString()
}

private let pullRequestFields = [
    "next", "values.id", "values.title", "values.draft", "values.updated_on", "values.author.display_name",
    "values.destination.repository.slug", "values.links.html.href", "values.participants.approved",
    "values.participants.state", "values.participants.user.uuid",
].joined(separator: ",")

/// Percent-encodes everything except unreserved characters, so `{`, `}` and `"` never reach the wire raw.
private func encodeComponent(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? s
}

private func bitbucketURL(path: [String], query: [(String, String)]) -> URL {
    var c = URLComponents()
    c.scheme = "https"
    c.host = "api.bitbucket.org"
    c.percentEncodedPath = "/2.0/" + path.map(encodeComponent).joined(separator: "/")
    c.percentEncodedQuery = query.map { "\($0.0)=\(encodeComponent($0.1))" }.joined(separator: "&")
    return c.url!
}

/// All my open PRs in the workspace.
func mineURL(_ a: BitbucketAccount) -> URL {
    bitbucketURL(path: ["workspaces", a.workspace, "pullrequests", a.userUUID],
                 query: [("state", "OPEN"), ("pagelen", "50"), ("fields", pullRequestFields)])
}

/// Open PRs in one repo where I am a reviewer.
func reviewURL(_ a: BitbucketAccount, repo: String) -> URL {
    bitbucketURL(path: ["repositories", a.workspace, repo, "pullrequests"],
                 query: [("q", "state=\"OPEN\" AND reviewers.uuid=\"\(a.userUUID)\""), ("pagelen", "50"), ("fields", pullRequestFields)])
}

final class PRFetcher {
    private let transport: Transport
    private let queue = DispatchQueue(label: "PRFetcher")
    private let maxConcurrent = 4
    private let maxPages = 10

    init(transport: @escaping Transport) { self.transport = transport }

    private struct Outcome {
        var prs: [PullRequest] = []
        var status = 200   // 0 network error, -1 unreadable body, otherwise the failing HTTP status
        var ok: Bool { (200..<300).contains(status) }
    }

    /// Fetches one list, following `next` links. Pages are fetched one after another.
    private func fetchList(_ url: URL, auth: String, myUUID: String, done: @escaping (Outcome) -> Void) {
        var seen = Set<String>()
        var all: [PullRequest] = []
        func page(_ url: URL, _ n: Int) {
            var req = URLRequest(url: url)
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            transport(req) { data, status, _ in
                guard (200..<300).contains(status) else { done(Outcome(prs: all, status: status)); return }
                guard let data = data, let p = parsePullRequestPage(data, myUUID: myUUID) else { done(Outcome(prs: all, status: -1)); return }
                for pr in p.prs where seen.insert("\(pr.repo)#\(pr.id)").inserted { all.append(pr) }
                guard let next = p.next, n < self.maxPages else { done(Outcome(prs: all, status: status)); return }
                // The token goes only to api.bitbucket.org: a `next` link anywhere else makes the list fail.
                guard isBitbucketAPI(next) else { done(Outcome(prs: all, status: -1)); return }
                page(next, n + 1)
            }
        }
        page(url, 1)
    }

    /// `done` is called once, on the fetcher's queue.
    func fetch(_ a: BitbucketAccount, token: String, done: @escaping (PRSnapshot) -> Void) {
        let auth = basicAuth(email: a.email, token: token)
        // Task 0 is Mine, the rest are the repos in order. At most `maxConcurrent` lists run at once.
        let urls = [mineURL(a)] + a.repos.map { reviewURL(a, repo: $0) }
        var outcomes = [Outcome?](repeating: nil, count: urls.count)
        var next = 0, running = 0, finished = 0

        func finish() {
            let statuses = outcomes.compactMap { $0?.status }
            let mineOutcome = outcomes[0]!
            var error: PRFetchError?
            // 401 anywhere means the login is bad. 403 only counts on Mine: on a repo it means
            // no access to that repo, which is reported like a 404 (failedRepos).
            if statuses.contains(401) || mineOutcome.status == 403 { error = .auth }
            else if statuses.contains(429) { error = .rateLimited }
            else if !mineOutcome.ok { error = .network }
            var failed: [String] = []
            for (i, repo) in a.repos.enumerated() where !outcomes[i + 1]!.ok { failed.append(repo) }
            let now = Date().timeIntervalSince1970
            if error != nil {
                done(PRSnapshot(toReview: [], mine: [], failedRepos: failed, error: error, fetchedAt: now))
                return
            }
            let reviewing = outcomes.dropFirst().filter { $0!.ok }.flatMap { $0!.prs }   // a failed list adds nothing
            done(PRSnapshot(toReview: toReview(reviewing), mine: mine(mineOutcome.prs), failedRepos: failed, error: nil, fetchedAt: now))
        }

        func pump() {
            while running < maxConcurrent && next < urls.count {
                let i = next
                next += 1
                running += 1
                fetchList(urls[i], auth: auth, myUUID: a.userUUID) { outcome in
                    self.queue.async {
                        outcomes[i] = outcome
                        running -= 1
                        finished += 1
                        if finished == urls.count { finish() } else { pump() }
                    }
                }
            }
        }
        queue.async { pump() }
    }
}

// MARK: - Footer

func prFooterText(_ s: PRSnapshot?, lastGood: Double?, now: Double) -> String {
    guard let s = s else { return "" }
    func minutes(_ t: Double) -> Int { max(0, Int((now - t) / 60)) }
    switch s.error {
    case .auth?: return "Bitbucket login failed \u{2014} open Bitbucket Settings"
    case .rateLimited?: return "Bitbucket rate limit, retrying later"
    case .keychain?: return "Keychain access denied"
    case .network?:
        guard let t = lastGood else { return "Couldn't reach Bitbucket" }
        return "Couldn't reach Bitbucket \u{00B7} last updated \(minutes(t)) min ago"
    case nil:
        let m = minutes(s.fetchedAt)
        var text = m < 1 ? "Updated just now" : "Updated \(m) min ago"
        if s.failedRepos.count == 1 { text += " \u{00B7} 1 repo couldn't be checked" }
        else if s.failedRepos.count > 1 { text += " \u{00B7} \(s.failedRepos.count) repos couldn't be checked" }
        return text
    }
}

// MARK: - Keychain and settings

/// The API token lives only here: a generic password with the default access list.
enum BitbucketKeychain {
    static let service = "com.claudetaskbar.bitbucket"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func save(_ token: String, account: String) -> Bool {
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData as String] = Data(token.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    /// Any failure (not found, denied, cancelled, no UI available) is `.keychain`.
    static func read(account: String) -> Result<String, PRFetchError> {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, let token = String(data: data, encoding: .utf8) else { return .failure(.keychain) }
        return .success(token)
    }

    static func delete(account: String) { SecItemDelete(query(account) as CFDictionary) }
}

/// Non-secret settings, in UserDefaults.
enum BitbucketSettings {
    static func load() -> BitbucketAccount? {
        let d = UserDefaults.standard
        guard let email = d.string(forKey: "bbEmail"), !email.isEmpty,
              let ws = d.string(forKey: "bbWorkspace"), !ws.isEmpty,
              let uuid = d.string(forKey: "bbUserUUID"), !uuid.isEmpty else { return nil }
        return BitbucketAccount(email: email, workspace: ws, repos: d.stringArray(forKey: "bbRepos") ?? [], userUUID: uuid)
    }

    static func save(_ a: BitbucketAccount) {
        let d = UserDefaults.standard
        d.set(a.email, forKey: "bbEmail")
        d.set(a.workspace, forKey: "bbWorkspace")
        d.set(a.repos, forKey: "bbRepos")
        d.set(a.userUUID, forKey: "bbUserUUID")
    }

    static func clear() {
        let d = UserDefaults.standard
        for k in ["bbEmail", "bbWorkspace", "bbRepos", "bbUserUUID"] { d.removeObject(forKey: k) }
    }
}

private func authedGET(_ url: URL, email: String, token: String) -> URLRequest {
    var r = URLRequest(url: url)
    r.setValue(basicAuth(email: email, token: token), forHTTPHeaderField: "Authorization")
    r.setValue("application/json", forHTTPHeaderField: "Accept")
    return r
}

/// Signs in with the token and returns the user's uuid.
func checkLogin(email: String, token: String, transport: Transport, done: @escaping (Result<String, PRFetchError>) -> Void) {
    transport(authedGET(bitbucketURL(path: ["user"], query: []), email: email, token: token)) { data, status, _ in
        if status == 401 || status == 403 { done(.failure(.auth)); return }
        if status == 429 { done(.failure(.rateLimited)); return }
        guard (200..<300).contains(status), let data = data,
              let uuid = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["uuid"] as? String, !uuid.isEmpty
        else { done(.failure(.network)); return }
        done(.success(uuid))
    }
}

/// Returns the repos (in order) that didn't answer 200. The callback may run on any queue.
func checkRepos(_ a: BitbucketAccount, token: String, transport: Transport, done: @escaping ([String]) -> Void) {
    guard !a.repos.isEmpty else { done([]); return }
    let lock = NSLock()
    var ok = [Bool](repeating: false, count: a.repos.count)
    var left = a.repos.count
    for (i, repo) in a.repos.enumerated() {
        transport(authedGET(bitbucketURL(path: ["repositories", a.workspace, repo], query: [("fields", "slug")]),
                            email: a.email, token: token)) { _, status, _ in
            lock.lock()
            ok[i] = status == 200
            left -= 1
            let finished = left == 0
            let snapshot = ok
            lock.unlock()
            if finished { done(a.repos.enumerated().filter { !snapshot[$0.offset] }.map { $0.element }) }
        }
    }
}

// MARK: - Pickers (workspaces, repos)

/// One entry in a picker: the slug used in API paths and a display name.
struct BitbucketChoice: Equatable {
    var slug: String
    var name: String
}

/// A page of /2.0/user/workspaces (entries wrap a `workspace` object) or /2.0/repositories/{ws} (flat entries).
func parseChoicePage(_ data: Data) -> (choices: [BitbucketChoice], next: URL?)? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let values = obj["values"] as? [[String: Any]] else { return nil }
    let choices: [BitbucketChoice] = values.compactMap { v in
        let item = (v["workspace"] as? [String: Any]) ?? v
        guard let slug = item["slug"] as? String, !slug.isEmpty else { return nil }
        let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? slug
        return BitbucketChoice(slug: slug, name: name)
    }
    return (choices, (obj["next"] as? String).flatMap(URL.init(string:)))
}

func workspacesURL() -> URL {
    bitbucketURL(path: ["user", "workspaces"], query: [("pagelen", "100")])
}

func reposURL(workspace: String) -> URL {
    bitbucketURL(path: ["repositories", workspace],
                 query: [("pagelen", "100"), ("sort", "slug"), ("fields", "next,values.slug,values.name")])
}

/// Follows `next` (at most 10 pages, api.bitbucket.org only) and returns every choice, sorted by name.
/// 401/403 is .auth (for workspaces this usually means the token lacks read:workspace:bitbucket).
private func listChoices(_ url: URL, email: String, token: String, transport: @escaping Transport,
                         done: @escaping (Result<[BitbucketChoice], PRFetchError>) -> Void) {
    var all: [BitbucketChoice] = []
    var seen = Set<String>()
    func page(_ url: URL, _ n: Int) {
        transport(authedGET(url, email: email, token: token)) { data, status, _ in
            if status == 401 || status == 403 { done(.failure(.auth)); return }
            if status == 429 { done(.failure(.rateLimited)); return }
            guard (200..<300).contains(status), let data = data, let p = parseChoicePage(data) else { done(.failure(.network)); return }
            for c in p.choices where seen.insert(c.slug.lowercased()).inserted { all.append(c) }
            if let next = p.next, n < 10 {
                guard isBitbucketAPI(next) else { done(.failure(.network)); return }
                page(next, n + 1)
            } else {
                done(.success(all.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }))
            }
        }
    }
    page(url, 1)
}

func listWorkspaces(email: String, token: String, transport: @escaping Transport,
                    done: @escaping (Result<[BitbucketChoice], PRFetchError>) -> Void) {
    listChoices(workspacesURL(), email: email, token: token, transport: transport, done: done)
}

func listRepos(workspace: String, email: String, token: String, transport: @escaping Transport,
               done: @escaping (Result<[BitbucketChoice], PRFetchError>) -> Void) {
    listChoices(reposURL(workspace: workspace), email: email, token: token, transport: transport, done: done)
}

// MARK: - Removed PRs

/// Identifies a PR across both lists: "repo#id".
func prKey(_ pr: PullRequest) -> String { "\(pr.repo)#\(pr.id)" }

/// The list without the PRs the user removed.
func withoutRemoved(_ prs: [PullRequest], _ removed: Set<String>) -> [PullRequest] {
    removed.isEmpty ? prs : prs.filter { !removed.contains(prKey($0)) }
}

/// Forgets removed PRs that are in neither list any more (merged, declined, or no longer mine to review),
/// but only after a complete fetch: an error or an unreachable repo could hide a PR that is still open.
func pruneRemoved(_ removed: Set<String>, after s: PRSnapshot) -> Set<String> {
    guard s.error == nil, s.failedRepos.isEmpty else { return removed }
    let open = Set((s.toReview + s.mine).map(prKey))
    return removed.intersection(open)
}
