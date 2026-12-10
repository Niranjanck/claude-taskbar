import Foundation

var failed = false
func check(_ ok: Bool, _ name: String) {
    print((ok ? "PASS " : "FAIL ") + name)
    if !ok { failed = true }
}

func prJSON(id: Int, draft: Bool, myApproved: Bool, repo: String = "web-app") -> String {
    return """
    {"id": \(id), "title": "New billing page", "draft": \(draft),
     "author": {"display_name": "Meera"},
     "destination": {"repository": {"slug": "\(repo)"}},
     "updated_on": "2026-12-09T10:11:12.5+00:00",
     "links": {"html": {"href": "https://bitbucket.org/w/web-app/pull-requests/\(id)"}},
     "participants": [
       {"user": {"uuid": "{me}"}, "role": "REVIEWER", "approved": \(myApproved), "state": null},
       {"user": {"uuid": "{x}"}, "role": "REVIEWER", "approved": true, "state": "approved"}
     ]}
    """
}


let acct = BitbucketAccount(email: "a@b.c", workspace: "mozilor", repos: ["web-app", "api"], userUUID: "{ab-1}")

func pageJSON(_ prs: [String], next: String? = nil) -> String {
    let n = next.map { ", \"next\": \"\($0)\"" } ?? ""
    return "{\"values\": [\(prs.joined(separator: ","))]\(n)}"
}

/// Fake network: answers each request from `handler` (body, status). Status 0 means a network error.
final class FakeNet {
    let lock = NSLock()
    var requests: [URLRequest] = []
    var inFlight = 0
    var maxInFlight = 0
    var async = false
    let handler: (URLRequest) -> (String, Int)
    init(_ handler: @escaping (URLRequest) -> (String, Int)) { self.handler = handler }
    var transport: Transport {
        return { req, cb in
            self.lock.lock()
            self.requests.append(req)
            self.inFlight += 1
            self.maxInFlight = max(self.maxInFlight, self.inFlight)
            self.lock.unlock()
            let (body, status) = self.handler(req)
            let reply = {
                self.lock.lock(); self.inFlight -= 1; self.lock.unlock()
                if status == 0 { cb(nil, 0, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)) }
                else { cb(Data(body.utf8), status, nil) }
            }
            if self.async { DispatchQueue.global().asyncAfter(deadline: .now() + 0.02, execute: reply) } else { reply() }
        }
    }
    func count(_ substring: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.url!.absoluteString.contains(substring) }.count
    }
}

/// Runs a fetch and waits up to 5 s. Returns nil (and reports FAIL) on timeout.
func runFetch(_ net: FakeNet, _ a: BitbucketAccount = acct, _ name: String) -> PRSnapshot? {
    let sem = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var result: PRSnapshot?
    var calls = 0
    PRFetcher(transport: net.transport).fetch(a, token: "t") { s in
        lock.lock(); result = s; calls += 1; lock.unlock()
        sem.signal()
    }
    if sem.wait(timeout: .now() + 5) == .timedOut { check(false, "\(name): done called within 5 s"); return nil }
    Thread.sleep(forTimeInterval: 0.1)
    lock.lock(); defer { lock.unlock() }
    check(calls == 1, "\(name): done called exactly once")
    return result
}

func snap(fetchedAt: Double = 0, error: PRFetchError? = nil, failed: [String] = []) -> PRSnapshot {
    PRSnapshot(toReview: [], mine: [], failedRepos: failed, error: error, fetchedAt: fetchedAt)
}

func isMine(_ r: URLRequest) -> Bool { r.url!.absoluteString.contains("/workspaces/") }
func repoOf(_ r: URLRequest) -> String { r.url!.pathComponents[4] }

func testURLs() {
    let m = URLComponents(url: mineURL(acct), resolvingAgainstBaseURL: false)!
    check(m.percentEncodedPath == "/2.0/workspaces/mozilor/pullrequests/%7Bab-1%7D", "mine path")
    check(m.host == "api.bitbucket.org" && m.scheme == "https", "mine host")
    let mq = Dictionary(uniqueKeysWithValues: (m.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    check(mq["state"] == "OPEN" && mq["pagelen"] == "50" && (mq["fields"] ?? "").contains("values.draft"), "mine query")
    let r = URLComponents(url: reviewURL(acct, repo: "web-app"), resolvingAgainstBaseURL: false)!
    check(r.percentEncodedPath == "/2.0/repositories/mozilor/web-app/pullrequests", "review path")
    let rq = Dictionary(uniqueKeysWithValues: (r.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    check(rq["q"] == "state=\"OPEN\" AND reviewers.uuid=\"{ab-1}\"", "review q decoded")
    let raw = r.percentEncodedQuery ?? ""
    check(!raw.contains("{") && !raw.contains("\"") && !raw.contains("}"), "review raw query encoded")
    check(rq["pagelen"] == "50", "review pagelen")
    check(basicAuth(email: "a@b.c", token: "t") == "Basic YUBiLmM6dA==", "basic auth")
}

func happyHandler(_ r: URLRequest) -> (String, Int) {
    if isMine(r) { return (pageJSON([prJSON(id: 1, draft: false, myApproved: false), prJSON(id: 2, draft: true, myApproved: false)]), 200) }
    let repo = repoOf(r)
    return (pageJSON([prJSON(id: repo == "api" ? 20 : 10, draft: false, myApproved: false, repo: repo)]), 200)
}

func testFetchHappy() {
    let net = FakeNet(happyHandler)
    guard let s = runFetch(net, acct, "happy") else { return }
    check(s.mine.map { $0.id } == [1], "happy: mine excludes draft")
    check(Set(s.toReview.map { $0.id }) == [10, 20] && s.toReview.count == 2, "happy: to review from both repos")
    check(s.error == nil && s.failedRepos.isEmpty, "happy: no error")
    let auth = basicAuth(email: acct.email, token: "t")
    check(net.requests.count == 3 && net.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == auth }, "happy: auth header on every request")
}

func testPaging() {
    let net = FakeNet { r in
        guard isMine(r) else { return (pageJSON([]), 200) }
        let base = "https://api.bitbucket.org/2.0/workspaces/mozilor/pullrequests/%7Bab-1%7D?page=2"
        if r.url!.absoluteString.contains("page=2") {
            return (pageJSON([prJSON(id: 1, draft: false, myApproved: false), prJSON(id: 2, draft: false, myApproved: false)], next: base), 200)
        }
        return (pageJSON([prJSON(id: 1, draft: false, myApproved: false)], next: base), 200)
    }
    guard let s = runFetch(net, acct, "paging") else { return }
    check(net.count("/workspaces/") == 10, "paging: stops at 10 requests (got \(net.count("/workspaces/")))")
    check(Set(s.mine.map { $0.id }) == [1, 2] && s.mine.count == 2, "paging: pages merged and deduped")
}

func testForeignNext() {
    // Mine's first page points `next` at another host: it must not be requested, and Mine fails.
    let mineNet = FakeNet { r in
        if isMine(r) { return (pageJSON([prJSON(id: 1, draft: false, myApproved: false)], next: "https://evil.example.com/2.0/x?page=2"), 200) }
        return happyHandler(r)
    }
    if let s = runFetch(mineNet, acct, "foreign next on mine") {
        check(mineNet.requests.allSatisfy { $0.url!.host == "api.bitbucket.org" }, "foreign next host is never requested")
        check(mineNet.count("evil.example.com") == 0 && mineNet.requests.count == 3, "foreign next: only the 3 first pages requested")
        check(s.error == .network, "foreign next on mine fails the snapshot as .network")
    }
    // On a repo list it fails just that repo.
    let repoNet = FakeNet { r in
        if !isMine(r) && repoOf(r) == "api" {
            return (pageJSON([prJSON(id: 20, draft: false, myApproved: false, repo: "api")], next: "http://api.bitbucket.org/2.0/x?page=2"), 200)
        }
        return happyHandler(r)
    }
    if let s = runFetch(repoNet, acct, "foreign next on repo") {
        check(repoNet.requests.count == 3 && repoNet.count("http://") == 0, "plain http next is never requested")
        check(s.error == nil && s.failedRepos == ["api"] && s.toReview.map { $0.id } == [10], "foreign next on a repo goes to failedRepos")
    }
    check(isBitbucketAPI(URL(string: "https://api.bitbucket.org/2.0/x")), "api host accepted")
    check(isBitbucketAPI(URL(string: "https://API.Bitbucket.org/2.0/x")), "api host case-insensitive")
    for bad in ["http://api.bitbucket.org/2.0/x", "https://api.bitbucket.org.evil.com/x", "https://bitbucket.org/x",
                "https://evil.com/api.bitbucket.org", "https://u@api.bitbucket.org/x", "https://api.bitbucket.org:8443/x"] {
        check(!isBitbucketAPI(URL(string: bad)), "rejected: \(bad)")
    }
}

func testSession() {
    let c = bitbucketSession.configuration
    check(c.urlCache == nil, "session has no URL cache")
    check(c.requestCachePolicy == .reloadIgnoringLocalCacheData, "session ignores cached data")
    check(c.httpCookieStorage == nil && c.urlCredentialStorage == nil, "session stores no cookies or credentials")
    check(bitbucketSession !== URLSession.shared, "not the shared session")
    let r = bitbucketPrepared(URLRequest(url: mineURL(acct)))
    check(r.cachePolicy == .reloadIgnoringLocalCacheData && r.timeoutInterval == 20, "each request ignores the cache")

    // Redirect guard: same host passes, anything else is refused.
    let guardDelegate = BitbucketRedirectGuard()
    let task = bitbucketSession.dataTask(with: mineURL(acct))
    let resp = HTTPURLResponse(url: mineURL(acct), statusCode: 302, httpVersion: nil, headerFields: nil)!
    func follow(_ to: String) -> URLRequest? {
        var out: URLRequest?
        guardDelegate.urlSession(bitbucketSession, task: task, willPerformHTTPRedirection: resp,
                                 newRequest: URLRequest(url: URL(string: to)!)) { out = $0 }
        return out
    }
    check(follow("https://api.bitbucket.org/2.0/other") != nil, "redirect within api.bitbucket.org followed")
    check(follow("https://evil.example.com/steal") == nil, "redirect to another host refused")
    check(follow("http://api.bitbucket.org/2.0/other") == nil, "redirect to plain http refused")
    task.cancel()
}

func testErrors() {
    let net404 = FakeNet { r in repoOf2(r) == "api" ? ("{}", 404) : happyHandler(r) }
    if let s = runFetch(net404, acct, "repo404") {
        check(s.failedRepos == ["api"] && s.toReview.map { $0.id } == [10] && s.error == nil, "repo 404 goes to failedRepos")
    }
    let net401 = FakeNet { r in isMine(r) ? ("{}", 401) : happyHandler(r) }
    if let s = runFetch(net401, acct, "auth") {
        check(s.error == .auth && s.toReview.isEmpty && s.mine.isEmpty, "401 on mine is .auth, lists empty")
    }
    let net403 = FakeNet { r in !isMine(r) && repoOf(r) == "api" ? ("{}", 403) : happyHandler(r) }
    if let s = runFetch(net403, acct, "repo403") {
        check(s.error == nil && s.failedRepos == ["api"], "403 on a repo goes to failedRepos, no error")
        check(s.toReview.map { $0.id } == [10] && s.mine.map { $0.id } == [1], "403 on a repo: other lists still shown")
    }
    let mine403 = FakeNet { r in isMine(r) ? ("{}", 403) : happyHandler(r) }
    if let s = runFetch(mine403, acct, "mine403") {
        check(s.error == .auth && s.toReview.isEmpty && s.mine.isEmpty, "403 on mine is .auth")
    }
    let repo401 = FakeNet { r in !isMine(r) && repoOf(r) == "api" ? ("{}", 401) : happyHandler(r) }
    if let s = runFetch(repo401, acct, "repo401") { check(s.error == .auth, "401 on a repo is .auth") }
    let net429 = FakeNet { r in !isMine(r) && repoOf(r) == "api" ? ("{}", 429) : happyHandler(r) }
    if let s = runFetch(net429, acct, "429") { check(s.error == .rateLimited && s.mine.isEmpty, "429 is .rateLimited") }
    let both = FakeNet { r in isMine(r) ? ("{}", 401) : ("{}", 429) }
    if let s = runFetch(both, acct, "precedence") { check(s.error == .auth, "auth beats rate limit") }
    let netDown = FakeNet { r in isMine(r) ? ("", 0) : happyHandler(r) }
    if let s = runFetch(netDown, acct, "network") { check(s.error == .network && s.toReview.isEmpty, "mine status 0 is .network") }
    let allDown = FakeNet { _ in ("", 0) }
    if let s = runFetch(allDown, acct, "alldown") { check(s.error == .network, "everything status 0 is .network") }
    let mine500 = FakeNet { r in isMine(r) ? ("{}", 500) : happyHandler(r) }
    if let s = runFetch(mine500, acct, "mine500") { check(s.error == .network, "mine 500 is .network (stale data kept by caller)") }
}

func testLoginAndRepos() {
    func login(_ net: FakeNet) -> Result<String, PRFetchError>? {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<String, PRFetchError>?
        checkLogin(email: "a@b.c", token: "t", transport: net.transport) { out = $0; sem.signal() }
        return sem.wait(timeout: .now() + 5) == .success ? out : nil
    }
    check(login(FakeNet { _ in ("{\"uuid\":\"{me}\"}", 200) }) == .success("{me}"), "checkLogin 200 gives uuid")
    check(login(FakeNet { _ in ("{}", 401) }) == .failure(.auth), "checkLogin 401 is .auth")
    check(login(FakeNet { _ in ("", 0) }) == .failure(.network), "checkLogin status 0 is .network")
    check(login(FakeNet { _ in ("{}", 200) }) == .failure(.network), "checkLogin 200 without uuid fails")
    let net = FakeNet { r in r.url!.path.hasSuffix("/api") ? ("{}", 404) : ("{}", 200) }
    let sem = DispatchSemaphore(value: 0)
    var bad: [String] = []
    checkRepos(acct, token: "t", transport: net.transport) { bad = $0; sem.signal() }
    check(sem.wait(timeout: .now() + 5) == .success && bad == ["api"], "checkRepos returns the repos that failed")
    check(net.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == basicAuth(email: "a@b.c", token: "t") }, "checkRepos sends Basic auth")
}

func testRemoved() {
    func pr(_ id: Int, _ repo: String) -> PullRequest {
        PullRequest(id: id, repo: repo, title: "t", author: "a", url: "u", updated: 0, draft: false,
                    approvals: 0, changesRequested: false, iApproved: false)
    }
    let a = pr(1, "api"), b = pr(1, "web-app"), c = pr(2, "api")
    check(prKey(a) == "api#1", "prKey is repo#id")
    check(withoutRemoved([a, b, c], ["api#1"]).map(prKey) == ["web-app#1", "api#2"], "withoutRemoved drops only that repo's PR")
    let full = PRSnapshot(toReview: [a], mine: [c], failedRepos: [], error: nil, fetchedAt: 0)
    check(pruneRemoved(["api#1", "api#2", "web-app#9"], after: full) == ["api#1", "api#2"], "prune forgets PRs in neither list")
    let partial = PRSnapshot(toReview: [a], mine: [], failedRepos: ["web-app"], error: nil, fetchedAt: 0)
    check(pruneRemoved(["web-app#9"], after: partial) == ["web-app#9"], "prune keeps all when a repo failed")
    let failed = PRSnapshot(toReview: [], mine: [], failedRepos: [], error: .network, fetchedAt: 0)
    check(pruneRemoved(["api#1"], after: failed) == ["api#1"], "prune keeps all on an error")
}

func testPickers() {
    // parsing: wrapped workspaces, flat repos, missing name falls back to slug
    let ws = parseChoicePage(Data(#"{"values":[{"workspace":{"slug":"acme","name":"Acme Inc"}},{"workspace":{"slug":"solo"}}],"next":"https://api.bitbucket.org/2.0/user/workspaces?page=2"}"#.utf8))
    check(ws?.choices == [BitbucketChoice(slug: "acme", name: "Acme Inc"), BitbucketChoice(slug: "solo", name: "solo")], "workspace page parses wrapped entries")
    check(ws?.next?.absoluteString == "https://api.bitbucket.org/2.0/user/workspaces?page=2", "workspace page keeps next")
    let rp = parseChoicePage(Data(#"{"values":[{"slug":"web-app","name":"Web App"},{"name":"no slug"}]}"#.utf8))
    check(rp?.choices == [BitbucketChoice(slug: "web-app", name: "Web App")], "repo page parses flat entries, skips ones without slug")
    check(parseChoicePage(Data("nope".utf8)) == nil, "bad JSON is nil")
    check(workspacesURL().absoluteString == "https://api.bitbucket.org/2.0/user/workspaces?pagelen=100", "workspaces URL")
    check(reposURL(workspace: "acme").absoluteString.hasPrefix("https://api.bitbucket.org/2.0/repositories/acme?pagelen=100"), "repos URL")

    func run(_ net: FakeNet, _ start: (FakeNet, @escaping (Result<[BitbucketChoice], PRFetchError>) -> Void) -> Void) -> Result<[BitbucketChoice], PRFetchError>? {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<[BitbucketChoice], PRFetchError>?
        start(net) { out = $0; sem.signal() }
        return sem.wait(timeout: .now() + 5) == .success ? out : nil
    }
    // paging, dedupe, sorted by name
    let paged = FakeNet { r in
        r.url!.absoluteString.contains("page=2")
            ? (#"{"values":[{"slug":"api","name":"api"},{"slug":"Zeta","name":"zeta"}]}"#, 200)
            : (#"{"values":[{"slug":"zeta","name":"zeta"},{"slug":"Beta","name":"Beta"}],"next":"https://api.bitbucket.org/2.0/repositories/acme?page=2"}"#, 200)
    }
    let r1 = run(paged) { listRepos(workspace: "acme", email: "a@b.c", token: "t", transport: $0.transport, done: $1) }
    check(r1 == .success([BitbucketChoice(slug: "api", name: "api"), BitbucketChoice(slug: "Beta", name: "Beta"), BitbucketChoice(slug: "zeta", name: "zeta")]),
          "listRepos follows next, drops duplicates, sorts by name")
    check(paged.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == basicAuth(email: "a@b.c", token: "t") }, "listRepos sends Basic auth")
    let foreign = FakeNet { _ in (#"{"values":[],"next":"https://evil.example/2.0/x"}"#, 200) }
    check(run(foreign) { listRepos(workspace: "acme", email: "a@b.c", token: "t", transport: $0.transport, done: $1) } == .failure(.network)
          && foreign.requests.count == 1, "foreign next is refused")
    check(run(FakeNet { _ in ("{}", 403) }) { listWorkspaces(email: "a@b.c", token: "t", transport: $0.transport, done: $1) } == .failure(.auth), "workspaces 403 is .auth")
    check(run(FakeNet { _ in ("", 0) }) { listWorkspaces(email: "a@b.c", token: "t", transport: $0.transport, done: $1) } == .failure(.network), "workspaces network error")
    check(run(FakeNet { _ in ("{}", 429) }) { listWorkspaces(email: "a@b.c", token: "t", transport: $0.transport, done: $1) } == .failure(.rateLimited), "workspaces 429")
    let endless = FakeNet { _ in (#"{"values":[{"slug":"x"}],"next":"https://api.bitbucket.org/2.0/user/workspaces?page=n"}"#, 200) }
    _ = run(endless) { listWorkspaces(email: "a@b.c", token: "t", transport: $0.transport, done: $1) }
    check(endless.requests.count == 10, "at most 10 pages")
}

func repoOf2(_ r: URLRequest) -> String { isMine(r) ? "" : repoOf(r) }

func testConcurrency() {
    var a = acct
    a.repos = (1...10).map { "repo\($0)" }
    let net = FakeNet(happyHandler)
    net.async = true
    guard let s = runFetch(net, a, "concurrency") else { return }
    check(net.maxInFlight <= 4, "at most 4 requests in flight (max \(net.maxInFlight))")
    check(net.maxInFlight >= 2, "requests do run in parallel")
    check(s.toReview.count == 10 && s.failedRepos.isEmpty, "concurrency: all repos fetched")
}

func testFooter() {
    check(prFooterText(snap(fetchedAt: 9_990), lastGood: 9_990, now: 10_000) == "Updated just now", "footer fresh")
    check(prFooterText(snap(fetchedAt: 9_700), lastGood: 9_700, now: 10_000) == "Updated 5 min ago", "footer minutes")
    check(prFooterText(snap(error: .auth), lastGood: 9_000, now: 10_000) == "Bitbucket login failed \u{2014} open Bitbucket Settings", "footer auth")
    check(prFooterText(snap(error: .rateLimited), lastGood: 9_000, now: 10_000) == "Bitbucket rate limit, retrying later", "footer 429")
    check(prFooterText(snap(error: .network), lastGood: 9_400, now: 10_000) == "Couldn't reach Bitbucket \u{00B7} last updated 10 min ago", "footer offline")
    check(prFooterText(snap(error: .network), lastGood: nil, now: 10_000) == "Couldn't reach Bitbucket", "footer offline, no last good")
    check(prFooterText(snap(error: .keychain), lastGood: nil, now: 10_000) == "Keychain access denied", "footer keychain")
    check(prFooterText(snap(fetchedAt: 9_990, failed: ["a", "b"]), lastGood: 9_990, now: 10_000) == "Updated just now \u{00B7} 2 repos couldn't be checked", "footer failed repos")
    check(prFooterText(snap(fetchedAt: 9_990, failed: ["a"]), lastGood: 9_990, now: 10_000) == "Updated just now \u{00B7} 1 repo couldn't be checked", "footer one failed repo")
    check(prFooterText(snap(error: .auth, failed: ["a"]), lastGood: nil, now: 10_000) == "Bitbucket login failed \u{2014} open Bitbucket Settings", "footer error hides repo suffix")
    check(prFooterText(nil, lastGood: nil, now: 10_000) == "", "footer nil snapshot")
}

@main
enum BitbucketTests {
    static func main() {
        // dates
        check(abs((parseBitbucketDate("2026-12-09T10:11:12.123456+00:00") ?? 0) - 1796811072.123456) < 0.001, "date with microseconds")
        check(parseBitbucketDate("2026-12-09T10:11:12+00:00") == 1796811072, "date without fraction")
        check(parseBitbucketDate("garbage") == nil, "bad date")

        // repo list
        check(parseRepoList("web-app, Mozilor/api-service\nhttps://bitbucket.org/mozilor/scanner/\n\nweb-app")
              == ["web-app", "api-service", "scanner"], "repo list normalizes and dedupes")
        check(parseRepoList("Web-App") == ["web-app"], "repo slugs lowercased")

        // page
        let json = "{\"values\": [\(prJSON(id: 1, draft: false, myApproved: false)), \(prJSON(id: 2, draft: true, myApproved: true))], \"next\": \"https://api.bitbucket.org/2.0/x?page=2\"}"
        let page = parsePullRequestPage(Data(json.utf8), myUUID: "{me}")!
        check(page.prs.count == 2 && page.next?.absoluteString == "https://api.bitbucket.org/2.0/x?page=2", "page parsed")
        check(page.prs[0] == PullRequest(id: 1, repo: "web-app", title: "New billing page", author: "Meera",
              url: "https://bitbucket.org/w/web-app/pull-requests/1", updated: 1796811072.5, draft: false,
              approvals: 1, changesRequested: false, iApproved: false), "PR fields")
        check(parsePullRequestPage(Data("nope".utf8), myUUID: "{me}") == nil, "non-JSON page")

        // filters
        check(toReview(page.prs).map { $0.id } == [1], "to review drops drafts and ones I approved")
        check(mine(page.prs).map { $0.id } == [1], "mine drops drafts")
        let approvedNotDraft = PullRequest(id: 5, repo: "r", title: "t", author: "a", url: "u", updated: 7, draft: false,
                                           approvals: 1, changesRequested: false, iApproved: true)
        let draftNotApproved = PullRequest(id: 6, repo: "r", title: "t", author: "a", url: "u", updated: 8, draft: true,
                                           approvals: 0, changesRequested: false, iApproved: false)
        check(toReview([approvedNotDraft, draftNotApproved]).isEmpty, "to review drops approved non-drafts and unapproved drafts")
        check(mine([approvedNotDraft, draftNotApproved]).map { $0.id } == [5], "mine keeps approved non-draft, drops draft")
        let cr = PullRequest(id: 3, repo: "r", title: "t", author: "a", url: "u", updated: 5, draft: false,
                             approvals: 0, changesRequested: true, iApproved: false)
        let newer = PullRequest(id: 4, repo: "r", title: "t", author: "a", url: "u", updated: 9, draft: false,
                                approvals: 0, changesRequested: false, iApproved: false)
        check(toReview([cr, newer]).map { $0.id } == [4, 3], "changes-requested stays in, sorted newest first")
        check(mine([cr, newer]).map { $0.id } == [4, 3], "mine sorted newest first")

        testURLs()
        testFetchHappy()
        testPaging()
        testErrors()
        testForeignNext()
        testSession()
        testConcurrency()
        testFooter()
        testLoginAndRepos()
        testPickers()
        testRemoved()

        print(failed ? "SOME FAILED" : "ALL PASSED")
        exit(failed ? 1 : 0)
    }
}
