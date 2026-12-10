import Foundation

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

enum PRFetchError: Equatable { case auth, rateLimited, network, keychain }

struct PRSnapshot {
    var toReview: [PullRequest]
    var mine: [PullRequest]
    var failedRepos: [String]
    var error: PRFetchError?
    var fetchedAt: Double
}

/// Sends a request and reports (body, HTTP status, error). The status is 0 on a network error.
typealias Transport = (URLRequest, @escaping (Data?, Int, Error?) -> Void) -> Void

let urlSessionTransport: Transport = { request, completion in
    var r = request
    r.timeoutInterval = 20
    URLSession.shared.dataTask(with: r) { data, response, error in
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
                if let next = p.next, n < self.maxPages { page(next, n + 1) } else { done(Outcome(prs: all, status: status)) }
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
            if statuses.contains(where: { $0 == 401 || $0 == 403 }) { error = .auth }
            else if statuses.contains(429) { error = .rateLimited }
            else if !mineOutcome.ok { error = .network }
            var failed: [String] = []
            for (i, repo) in a.repos.enumerated() where !outcomes[i + 1]!.ok { failed.append(repo) }
            let now = Date().timeIntervalSince1970
            if error != nil {
                done(PRSnapshot(toReview: [], mine: [], failedRepos: failed, error: error, fetchedAt: now))
                return
            }
            let reviewing = outcomes.dropFirst().flatMap { $0!.prs }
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
