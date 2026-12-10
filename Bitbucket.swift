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
