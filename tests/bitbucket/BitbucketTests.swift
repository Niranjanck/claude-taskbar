import Foundation

var failed = false
func check(_ ok: Bool, _ name: String) {
    print((ok ? "PASS " : "FAIL ") + name)
    if !ok { failed = true }
}

func prJSON(id: Int, draft: Bool, myApproved: Bool) -> String {
    return """
    {"id": \(id), "title": "New billing page", "draft": \(draft),
     "author": {"display_name": "Meera"},
     "destination": {"repository": {"slug": "web-app"}},
     "updated_on": "2026-12-09T10:11:12.5+00:00",
     "links": {"html": {"href": "https://bitbucket.org/w/web-app/pull-requests/\(id)"}},
     "participants": [
       {"user": {"uuid": "{me}"}, "role": "REVIEWER", "approved": \(myApproved), "state": null},
       {"user": {"uuid": "{x}"}, "role": "REVIEWER", "approved": true, "state": "approved"}
     ]}
    """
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

        print(failed ? "SOME FAILED" : "ALL PASSED")
        exit(failed ? 1 : 0)
    }
}
