# Bitbucket PRs Tab Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a PRs tab to the Claude Taskbar panel listing Bitbucket Cloud PRs waiting for the user's approval and the user's own open PRs, with counts on the tab and click-to-open in the browser.

**Architecture:** All Bitbucket logic that doesn't touch AppKit (models, URL building, JSON parsing, filtering, fetching with an injectable transport, Keychain, footer text) goes in a new `Bitbucket.swift`, compiled together with `ClaudeTaskbar.swift`. That keeps the logic unit-testable with a small Swift test binary. `ClaudeTaskbar.swift` gets the menu items, setup dialog, tab bar, PR rows and footer, and a 5-minute timer.

**Tech Stack:** Swift + AppKit + Foundation + Security, built with `swiftc` (no Xcode, no packages). Tests: a `swiftc`-built test executable plus the existing Python tests.

**Spec:** `docs/superpowers/specs/2026-12-10-bitbucket-prs-design.md`

## Global Constraints

- No dependencies. Only Apple frameworks. Deployment target stays `macos11` (`build-app.sh`).
- Use completion handlers + `DispatchGroup`, **not** async/await (avoids back-deploying the concurrency runtime into a hand-built bundle).
- Bitbucket Cloud only, read-only. Base URL `https://api.bitbucket.org/2.0`.
- Auth: HTTP Basic, `email:token` (Atlassian API token). Scopes shown to the user: `read:user:bitbucket`, `read:repository:bitbucket`, `read:pullrequest:bitbucket`. Token page: `https://id.atlassian.com/manage-profile/security/api-tokens`.
- Token lives **only** in the Keychain: generic password, service `com.claudetaskbar.bitbucket`, account = email, default access list (never an open one). Read it once at launch and after saving settings; never from the timer.
- Non-secret settings in `UserDefaults`: `bbEmail`, `bbWorkspace`, `bbRepos` ([String]), `bbUserUUID`, `prTab` (Bool), `prFilter` ("review" | "mine").
- Refresh every **300 s**, on launch, on Refresh, and on opening the PRs tab if data is older than **60 s**. At most **4** repo requests at once. `pagelen=50`, follow `next`, at most **10** pages per list.
- Drafts are excluded from both lists and both counts. "To review" = open, not draft, user is a reviewer, user's participant entry `approved == false` (changes-requested stays in). "Mine" = workspace-wide, open, not draft.
- Users who never connect Bitbucket see no change at all. The Claude tab is exactly today's panel. Question cards show on both tabs. Menu bar count stays Claude-only.
- Footer copy (exact): `Updated just now` / `Updated N min ago`; `Bitbucket login failed — open Bitbucket Settings`; `Bitbucket rate limit, retrying later`; `Couldn't reach Bitbucket · last updated N min ago`; `Keychain access denied`; suffix ` · 1 repo couldn't be checked` / ` · N repos couldn't be checked`. Empty states: `Nothing waiting for your review.` / `You have no open PRs.`
- Work on branch `bitbucket-prs`. Stage only the files each task names: the working tree has the user's unrelated uncommitted changes (`CLAUDE.md`, `README.md`, `claude_hook.py`, `site/index.html`, `tests/test_hook.py`).

## Review Focus

1. **Repos typed in different forms** (`web-app`, `Mozilor/web-app`, `https://bitbucket.org/mozilor/web-app/`, blank lines, duplicates) should all normalize to the slug `web-app`. Covered by Task 1 `testParseRepoList`.
2. **Bitbucket timestamps with microseconds** (`2026-12-09T10:11:12.123456+00:00`) must parse. `ISO8601DateFormatter` rejects 6 fractional digits. Covered by Task 1 `testParseDate`.
3. **UUIDs with braces in URLs and in `q=`** (`{abc-123}`) must be percent-encoded and quoted, or every request 400s. Covered by Task 2 `testURLs`.
4. **More than 50 PRs, or a `next` loop**: follow pages, stop at 10. Covered by Task 2 `testPaging`.
5. **One repo renamed or deleted (404)** should not blank the list; the others still show and the footer says how many failed. **A revoked token (401)** hides the counts instead of showing 0. Covered by Task 2 `testRepo404` and `testAuthError`, plus Task 4's manual check.

---

### Task 1: Models, parsing and the Swift test harness

**Files:**
- Create: `Bitbucket.swift`
- Create: `tests/bitbucket/BitbucketTests.swift`, `tests/test_bitbucket.sh`
- Modify: `ClaudeTaskbar.swift:2175-2181` (entry point), `build-app.sh:32-33`, `tests/run.sh`, `.gitignore` (already has `.superpowers/`)

**Interfaces:**
- Produces (in `Bitbucket.swift`, Foundation only):
  - `struct PullRequest: Equatable { let id: Int; let repo: String; let title: String; let author: String; let url: String; let updated: Double; let draft: Bool; let approvals: Int; let changesRequested: Bool; let iApproved: Bool }`. `updated` is epoch seconds, the same as `TaskItem.updated`.
  - `func parseBitbucketDate(_ s: String) -> Double?`
  - `func parsePullRequestPage(_ data: Data, myUUID: String) -> (prs: [PullRequest], next: URL?)?` returns nil for non-JSON.
  - `func toReview(_ prs: [PullRequest]) -> [PullRequest]` and `func mine(_ prs: [PullRequest]) -> [PullRequest]`: filter as in Global Constraints, sorted by `updated` descending.
  - `func parseRepoList(_ text: String) -> [String]`
- Test harness: `tests/bitbucket/BitbucketTests.swift` has `@main enum BitbucketTests { static func main() }` and a `check(_ ok: Bool, _ name: String)` helper that prints `PASS name` / `FAIL name` and, at the end, `SOME FAILED` if any failed (that's what `run.sh` greps for).

- [ ] **Step 1: Create branch.** `git switch -c bitbucket-prs`

- [ ] **Step 2: Make the app build from two files.** In `ClaudeTaskbar.swift`, move the 5 entry-point lines into `@main enum Main { static func main() { … } }`. In `build-app.sh`, both `swiftc` lines become `swiftc -O -parse-as-library -target <arch>-apple-macos11 "$SRC/ClaudeTaskbar.swift" "$SRC/Bitbucket.swift" -o …`. (Checked: with two files, swiftc rejects top-level code outside `main.swift`.) Create `Bitbucket.swift` with just `import Foundation`.

- [ ] **Step 3: Verify the build.** Run `bash build-app.sh`. Expected: it finishes and makes `dist/Claude Taskbar.app`. Then `pkill -x ClaudeTaskbar; open "dist/Claude Taskbar.app"`: the panel looks and behaves as before.

- [ ] **Step 4: Write the test runner and failing tests.** `tests/test_bitbucket.sh` compiles with `swiftc -parse-as-library "$REPO/Bitbucket.swift" "$REPO/tests/bitbucket/BitbucketTests.swift" -o "$TMP/bbtests"`, then runs it. Add it to `tests/run.sh` after the Python loop, using the same grep for failures. Tests:

```swift
// testParseDate
check(abs((parseBitbucketDate("2026-12-09T10:11:12.123456+00:00") ?? 0) - 1796811072.123456) < 0.001, "date with microseconds")
check(parseBitbucketDate("2026-12-09T10:11:12+00:00") == 1796811072, "date without fraction")
check(parseBitbucketDate("garbage") == nil, "bad date")

// testParseRepoList
check(parseRepoList("web-app, Mozilor/api-service\nhttps://bitbucket.org/mozilor/scanner/\n\nweb-app")
      == ["web-app", "api-service", "scanner"], "repo list normalizes and dedupes")
check(parseRepoList("Web-App") == ["web-app"], "repo slugs lowercased")

// testParsePage — fixture: two PRs, me = "{me}"
//  PR 1: repo "web-app", title "New billing page", author "Meera", draft false,
//        participants [{user.uuid "{me}", role REVIEWER, approved false, state null},
//                      {user.uuid "{x}", role REVIEWER, approved true, state "approved"}],
//        updated_on "2026-12-09T10:11:12.5+00:00", links.html.href "https://bitbucket.org/w/web-app/pull-requests/1",
//        next "https://api.bitbucket.org/2.0/x?page=2"
//  PR 2: same but id 2, draft true, my participant approved true
let page = parsePullRequestPage(fixture, myUUID: "{me}")!
check(page.prs.count == 2 && page.next?.absoluteString == "https://api.bitbucket.org/2.0/x?page=2", "page parsed")
check(page.prs[0] == PullRequest(id: 1, repo: "web-app", title: "New billing page", author: "Meera",
      url: "https://bitbucket.org/w/web-app/pull-requests/1", updated: 1796811072.5, draft: false,
      approvals: 1, changesRequested: false, iApproved: false), "PR fields")
check(parsePullRequestPage(Data("nope".utf8), myUUID: "{me}") == nil, "non-JSON page")

// testFilters
check(toReview(page.prs).map { $0.id } == [1], "to review drops drafts and ones I approved")
check(mine(page.prs).map { $0.id } == [1], "mine drops drafts")
// changes requested by me, not approved -> still in toReview
```

- [ ] **Step 5: Run and see them fail.** `bash tests/test_bitbucket.sh`. Expected: compile errors for the missing functions.

- [ ] **Step 6: Implement** the Task 1 functions in `Bitbucket.swift`.
  - Dates: strip the fractional part, parse the rest with `ISO8601DateFormatter`, then add the fraction back as a `Double`.
  - `parseRepoList`: split on commas and newlines, trim, take the last non-empty path component, lowercase, dedupe and keep order.
  - Pages: use `JSONSerialization` (the codebase's style).

- [ ] **Step 7: Run the tests.** `bash tests/run.sh`. Expected: `All tests passed.`

- [ ] **Step 8: Commit.**
```bash
git add Bitbucket.swift ClaudeTaskbar.swift build-app.sh tests/run.sh tests/test_bitbucket.sh tests/bitbucket/BitbucketTests.swift .gitignore docs/superpowers/specs/2026-12-10-bitbucket-prs-design.md docs/superpowers/plans/2026-12-10-bitbucket-prs.md
git commit -m "Bitbucket PRs: models, parsing, Swift test harness"
```
Before committing, check `git diff --cached ClaudeTaskbar.swift`: it should contain only the entry-point change.

### Task 2: Fetching, errors and footer text

**Files:**
- Modify: `Bitbucket.swift`, `tests/bitbucket/BitbucketTests.swift`

**Interfaces:**
- Consumes: Task 1's `PullRequest`, `parsePullRequestPage`, `toReview`, `mine`.
- Produces:
  - `struct BitbucketAccount: Equatable { var email: String; var workspace: String; var repos: [String]; var userUUID: String }`
  - `enum PRFetchError: Equatable { case auth, rateLimited, network, keychain }`
  - `struct PRSnapshot { var toReview: [PullRequest]; var mine: [PullRequest]; var failedRepos: [String]; var error: PRFetchError?; var fetchedAt: Double }`
  - `typealias Transport = (URLRequest, @escaping (Data?, Int, Error?) -> Void) -> Void`. The `Int` is the HTTP status, 0 on a network error.
  - `let urlSessionTransport: Transport`, a wrapper over `URLSession.shared.dataTask` with a 20 s timeout.
  - `func basicAuth(email: String, token: String) -> String` returns `"Basic " + base64("email:token")`.
  - `func mineURL(_ a: BitbucketAccount) -> URL` and `func reviewURL(_ a: BitbucketAccount, repo: String) -> URL`
  - `final class PRFetcher { init(transport: Transport); func fetch(_ a: BitbucketAccount, token: String, done: @escaping (PRSnapshot) -> Void) }`. `done` is called once, on any queue.
  - `func prFooterText(_ s: PRSnapshot?, lastGood: Double?, now: Double) -> String`

- [ ] **Step 1: Write the failing tests** with a fake `Transport` that maps URL substrings to `(json, status)` and records requests.

```swift
// testURLs — account(workspace "mozilor", userUUID "{ab-1}")
// mineURL path == "/2.0/workspaces/mozilor/pullrequests/%7Bab-1%7D", query has state=OPEN, pagelen=50, fields=… (includes values.draft)
// reviewURL(repo "web-app") path == "/2.0/repositories/mozilor/web-app/pullrequests",
//   decoded q == "state=\"OPEN\" AND reviewers.uuid=\"{ab-1}\"", and the raw query contains no "{" or "\""
check(basicAuth(email: "a@b.c", token: "t") == "Basic YUBiLmM6dA==", "basic auth")

// testFetchHappy: mine returns PR 1 (mine, not draft) + a draft; repos ["web-app","api"] each return one PR to review
// -> snapshot.mine.count == 1, snapshot.toReview.count == 2, error == nil, failedRepos == []
// every request has an Authorization header equal to basicAuth(...)

// testPaging: page 1 has next -> page 2; page 2 has next -> page 2 again (loop)
// -> requests to that list stop at 10, PRs from page 1 and page 2 are kept (dedupe by id)

// testRepo404: "api" returns 404 -> failedRepos == ["api"], toReview has web-app's PRs, error == nil
// testAuthError: mine returns 401 -> error == .auth
// testRateLimit: any request returns 429 -> error == .rateLimited
// testNetwork: mine returns status 0 with an Error -> error == .network
// testConcurrency: with 10 repos and a fake transport that answers asynchronously, at most 4 requests are in flight at once

// testFooter (now = 10_000)
check(prFooterText(snap(fetchedAt: 9_990), lastGood: 9_990, now: 10_000) == "Updated just now", "footer fresh")
check(prFooterText(snap(fetchedAt: 9_700), lastGood: 9_700, now: 10_000) == "Updated 5 min ago", "footer minutes")
check(prFooterText(snap(error: .auth), lastGood: 9_000, now: 10_000) == "Bitbucket login failed — open Bitbucket Settings", "footer auth")
check(prFooterText(snap(error: .rateLimited), lastGood: 9_000, now: 10_000) == "Bitbucket rate limit, retrying later", "footer 429")
check(prFooterText(snap(error: .network), lastGood: 9_400, now: 10_000) == "Couldn't reach Bitbucket · last updated 10 min ago", "footer offline")
check(prFooterText(snap(error: .keychain), lastGood: nil, now: 10_000) == "Keychain access denied", "footer keychain")
check(prFooterText(snap(fetchedAt: 9_990, failed: ["a","b"]), lastGood: 9_990, now: 10_000) == "Updated just now · 2 repos couldn't be checked", "footer failed repos")
```

To wait for `done`, the tests use a `DispatchSemaphore` with a 5 s timeout.

- [ ] **Step 2: Run and see them fail.** `bash tests/test_bitbucket.sh`. Expected: compile errors.

- [ ] **Step 3: Implement.**
  - Build URLs with `URLComponents`. Set `percentEncodedQuery` yourself so `{`, `}` and `"` are encoded.
  - Error precedence: `.auth` (401/403 on any request) > `.rateLimited` (429 on any) > `.network` (Mine failed with status 0). A repo returning 404 or another non-2xx goes into `failedRepos`. If every repo request and Mine fail with status 0, the error is `.network`.
  - On error, `toReview` and `mine` are empty; the caller keeps the last good data.
  - Use a semaphore or a request queue for the limit of 4.
  - Footer rule: show the error text if there is one. Otherwise show `Updated just now` when less than 60 s old, or `Updated N min ago`. Add the failed-repo suffix only when there is no error.

- [ ] **Step 4: Run the tests.** `bash tests/run.sh`. Expected: `All tests passed.`

- [ ] **Step 5: Commit.** `git add Bitbucket.swift tests/bitbucket/BitbucketTests.swift && git commit -m "Bitbucket PRs: fetcher, error handling, footer text"`

### Task 3: Keychain, settings and the Connect Bitbucket dialog

**Files:**
- Modify: `Bitbucket.swift` (Keychain, settings), `ClaudeTaskbar.swift` (`buildStatusItem()` ~1656, new `Setup`-style dialog, Controller state)

**Interfaces:**
- Consumes: Task 2's `BitbucketAccount`, `basicAuth`, `urlSessionTransport`.
- Produces:
  - `enum BitbucketKeychain { static func save(_ token: String, account: String) -> Bool; static func read(account: String) -> Result<String, PRFetchError>` (an error status, including `errSecAuthFailed` / `errSecUserCanceled` / `errSecInteractionNotAllowed`, maps to `.keychain`) `; static func delete(account: String) }`
  - `enum BitbucketSettings { static func load() -> BitbucketAccount?` (nil unless email, workspace and userUUID are set) `; static func save(_ a: BitbucketAccount); static func clear() }` using the `UserDefaults` keys in Global Constraints.
  - `func checkLogin(email: String, token: String, transport: Transport, done: @escaping (Result<String, PRFetchError>) -> Void)`: `GET /2.0/user`, returns `uuid`.
  - `func checkRepos(_ a: BitbucketAccount, token: String, transport: Transport, done: @escaping ([String]) -> Void)`: `GET /2.0/repositories/{ws}/{repo}`, returns the repos that didn't answer 200.
  - Controller: `private var bbAccount: BitbucketAccount?`, `private var bbToken: String?`, `private var bbTokenError: PRFetchError?`, `@objc func bitbucketSettings()`, `@objc func disconnectBitbucket()`, `func loadBitbucket()` (reads settings and the Keychain once; called from `applicationDidFinishLaunching` and after saving).

- [ ] **Step 1: Write the failing tests** for `checkLogin` (200 with `{"uuid":"{me}"}` gives `.success("{me}")`, 401 gives `.failure(.auth)`) and `checkRepos` (one 404 gives `["api"]`), using the fake transport. Keychain and `UserDefaults` are not unit tested (a test keychain item could prompt). They are checked by hand in Step 5.

- [ ] **Step 2: Run and see them fail.** `bash tests/test_bitbucket.sh`

- [ ] **Step 3: Implement** the `Bitbucket.swift` parts.
  - Keychain save: `SecItemDelete`, then `SecItemAdd`, with `kSecClassGenericPassword`, `kSecAttrService` `com.claudetaskbar.bitbucket`, `kSecAttrAccount` email. Don't set `kSecAttrAccess`.

- [ ] **Step 4: Add the menu and dialog in `ClaudeTaskbar.swift`.**
  - Menu: after `chrome`, add `Connect Bitbucket…`. When connected, its title is `Bitbucket Settings…` and a `Disconnect Bitbucket` item is shown; update both in `menuWillOpen`.
  - The dialog is `Setup.alert` with an accessory: an `NSStackView` of labeled fields for Atlassian email, API token (`NSSecureTextField`, placeholder `Leave blank to keep the saved token` once connected), workspace, and repos (`NSTextField`, comma-separated, prefilled with `bbRepos.joined(separator: ", ")`).
  - The informative text names the token page URL and the three scopes. Buttons: `Connect` / `Cancel`.
  - On Connect, run `checkLogin` and then `checkRepos`, waiting on a `DispatchSemaphore` (25 s timeout) after the dialog closes. This is a one-time, user-started step.
  - Login fails: alert `Couldn't sign in to Bitbucket`, then reopen the dialog with the values kept.
  - Some repos fail: alert listing them, with buttons `Save Anyway` / `Edit Repos`.
  - On save: `BitbucketKeychain.save` (only if a new token was typed), `BitbucketSettings.save`, `loadBitbucket()`, then start a fetch (Task 4).
  - Disconnect: confirm, then `BitbucketKeychain.delete`, `BitbucketSettings.clear()`, set `bbAccount = nil` and `bbToken = nil`, and switch the panel to the Claude tab.

- [ ] **Step 5: Verify by hand.**
  - `bash tests/run.sh`: all pass.
  - Build and launch. Connect with a real token and two repos, one misspelled. Expected: the `Save Anyway` alert names the misspelled repo.
  - `security find-generic-password -s com.claudetaskbar.bitbucket` shows the item.
  - `defaults read` on the app's bundle id shows `bbEmail`/`bbWorkspace`/`bbRepos`/`bbUserUUID`, and no token.
  - `grep -r "<first 8 chars of token>" ~/.claude-taskbar ~/Library/Preferences` finds nothing.
  - Disconnect removes the item.

- [ ] **Step 6: Commit.** `git add Bitbucket.swift ClaudeTaskbar.swift tests/bitbucket/BitbucketTests.swift && git commit -m "Bitbucket PRs: Keychain token, settings dialog, menu items"`

### Task 4: The PRs tab in the panel

**Files:**
- Modify: `ClaudeTaskbar.swift`. New views near `RowView` (~391), Controller `buildPanel()` (~1608), `refresh()` (~1739), timer setup in `applicationDidFinishLaunching`.

**Interfaces:**
- Consumes: `PRFetcher`, `PRSnapshot`, `prFooterText`, `PullRequest`, `ageText`, `stateColor`, Task 3's Controller state.
- Produces (AppKit, in `ClaudeTaskbar.swift`):
  - `final class TabBarView: NSView`. `var onSelect: ((Bool) -> Void)?` (true = PRs). `func update(claudeCount: Int, review: Int?, mine: Int?, prTab: Bool)`: `nil` counts hide the badges. The review badge is orange (`.systemOrange`, black text) and the mine badge grey.
  - `final class PRFilterView: NSView`. `var onSelect: ((String) -> Void)?`. `func update(filter: String, review: Int, mine: Int)`: pills `To review N` / `Mine N`, with the selected one filled orange like the mockup.
  - `final class PRRowView: ClickableView`, `init(pr: PullRequest, list: String)`. Line 1: title. Line 2: `repo · author` (review), or for mine `repo · ✓ N approved` / `repo · changes requested` / `repo`. Age on the right via `ageText(pr.updated)`. Dot colors: review `.systemOrange`; mine `.systemBlue`, or `.systemRed` when `changesRequested`. Click calls `onClick`, which opens `pr.url` with `NSWorkspace.shared.open`. No remove ✕. Tooltip is the full title.
  - `final class PRFooterView: NSView`: separator plus a text label (`prFooterText`) and a `Refresh` clickable label on the right.
  - Controller: `prTab` and `prFilter` (persisted), `prSnapshot: PRSnapshot?` (last good lists), `prLastError: PRFetchError?`, `prFailedRepos: [String]`, `prFetching: Bool`, `prTimer: Timer?`, `func fetchPRs()`, `func updatePRViews() -> Bool` (signature check like `updateRows`).

- [ ] **Step 1: Build the views and wire them up.**
  - Stack order: `header, tabBar, cardsStack, rowsStack, prFilter, prRowsStack, usageFooter, prFooter`.
  - Visibility: `tabBar` only when `bbAccount != nil`. On the Claude tab (or when not connected): `rowsStack` + `usageFooter`. On the PRs tab: `prFilter` + `prRowsStack` + `prFooter`. `cardsStack` on both. Collapsing hides `rowsStack` / `prFilter` / `prRowsStack`.
  - Lists: max `maxRows` (12) rows, then the existing `note("N more not shown")`. Empty-state notes use the exact copy from Global Constraints.

- [ ] **Step 2: Fetching.**
  - Call `fetchPRs()` on launch (if connected), every 300 s (`prTimer`), on Refresh, after saving settings, and when switching to the PRs tab if `now - fetchedAt > 60`.
  - Skip it when `bbToken == nil` (set `prLastError = bbTokenError ?? .keychain`) or when `prFetching`.
  - On `done`, hop to main. If there's no error, replace `prSnapshot`. Always update `prLastError` / `prFailedRepos`.
  - Counts passed to the tab bar are `nil` when `prLastError` is `.auth` or `.keychain`. Otherwise they come from `prSnapshot` (nil if there isn't one yet).
  - `tabBar`'s Claude count uses the same `active` number as the menu bar.
  - When `prLastError == .keychain`, the footer's Refresh label reads `Try Again` and calls `loadBitbucket()` and then `fetchPRs()`.

- [ ] **Step 3: Refresh loop.** At the end of `refresh()`, OR `updatePRViews()` and the tab-bar update into the existing `resizePanel()` condition. `updatePRViews()` must do no work when nothing changed. Its signature includes `ageText` values so ages tick over.

- [ ] **Step 4: Verify by hand.**
  - `bash tests/run.sh` passes.
  - `bash build-app.sh && pkill -x ClaudeTaskbar; open "dist/Claude Taskbar.app"`, then check:
    1. Not connected: the panel is identical to before (no tab bar).
    2. Connect, and the tab bar appears with the counts. The numbers match bitbucket.org (your open PRs; PRs in the picked repos where you're a reviewer and haven't approved, without drafts).
    3. Switch To review / Mine.
    4. Click a row, and the PR opens in the default browser.
    5. Quit and relaunch: the tab and filter are remembered.
    6. Trigger a Claude Code permission prompt while on the PRs tab, and the card shows above the PR list.
    7. Turn off Wi-Fi and press Refresh: the old list stays and the footer says `Couldn't reach Bitbucket · …`.
    8. Revoke the token at id.atlassian.com and press Refresh: the counts disappear and the footer says `Bitbucket login failed — open Bitbucket Settings`.
    9. The panel stays responsive with Activity Monitor open; no CPU spikes every 0.5 s.

- [ ] **Step 5: Commit.** `git add ClaudeTaskbar.swift && git commit -m "Bitbucket PRs: tab bar, PR list, footer, 5-minute refresh"`

### Task 5: Docs

**Files:**
- Modify: `CLAUDE.md` (Files: `Bitbucket.swift`, and the build note that the app is now two files built with `-parse-as-library`; Other behavior: PRs tab rules; Testing: `tests/test_bitbucket.sh`), `README.md` (a short "Bitbucket PRs (optional)" section: creating the token, scopes, picking repos, the Keychain prompt after each update), spec status line → `Implemented`.

- [ ] **Step 1: Write the doc changes** above, keeping the "independent tool, not affiliated with Anthropic" note.

- [ ] **Step 2: Commit carefully.** `CLAUDE.md` and `README.md` already have the user's uncommitted changes. Commit only the spec file: `git add docs/superpowers/specs/2026-12-10-bitbucket-prs-design.md && git commit -m "Bitbucket PRs: docs"`. Leave the `CLAUDE.md` / `README.md` edits uncommitted and tell the user they're mixed with their own pending changes.
