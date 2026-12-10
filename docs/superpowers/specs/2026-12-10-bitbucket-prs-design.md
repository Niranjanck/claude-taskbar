# Bitbucket PRs tab: design

Date: 2026-12-10. Status: Implemented on branch bitbucket-prs (2026-12-10); manual checks with a real Bitbucket token pending. Builder check done; open questions answered by the user (Keychain: accept one prompt per update; drafts: excluded).

## Why

The user wants to see, without opening bitbucket.org, (1) how many of their own pull requests are still open and (2) how many PRs are waiting for their approval, and to see the PRs themselves and open one in the browser with a click. They chose to put this in Claude Taskbar because the panel is already always on screen.

This is the app's first non-Claude feature. The tagline ("Every Claude task, always on top") and the "not affiliated with Anthropic" note stay as they are; the PRs tab is an add-on the user switches on.

## Goals

- A **Claude | PRs** switch at the top of the panel. The PRs label always shows two counts: waiting for my approval (orange badge) and my open PRs (grey badge), so they're visible from the Claude tab too.
- Inside the PRs tab, a **To review / Mine** filter (layout "B" from the mockup). One list at a time.
- **To review**: open PRs, in the repos the user picked, where the user is a reviewer and has not approved yet.
- **Mine**: the user's own open PRs, across the whole workspace.
- **Draft PRs are left out of both lists and both counts** (user's decision).
- Each row: PR title, `repo · author` (To review) or `repo · approval status` (Mine: "✓ N approved", "changes requested", or nothing), age. Click opens the PR's `links.html.href` in the default browser.
- Footer line: "Updated N min ago", and a Refresh action.

## Non-goals

- Bitbucket Server / Data Center. Cloud only.
- Approving, commenting, merging or adding reviewers from the panel. Read-only.
- Notifications, sounds or question cards for PRs. Counts and a list are enough.
- GitHub or other hosts (structure the code so one could be added later, but don't build it).
- Several workspaces. One workspace.

## Anti-goals (would make this a failure even if it works)

- The Claude part of the panel gets slower, flickers, or changes behavior. PR fetching must never run on the 0.5 s refresh loop or block the main thread.
- The API token ends up in a file (`~/.claude-taskbar/`, UserDefaults, logs). It lives only in the Keychain.
- Users who never connect Bitbucket see any change at all: no tab switch, no empty PRs tab.

## Constraints

- The app is `ClaudeTaskbar.swift` (AppKit UI) plus `Bitbucket.swift` (the Bitbucket logic: fetching, parsing, Keychain, footer text; Foundation and Security only, unit-tested by `tests/test_bitbucket.sh`), compiled together with `swiftc -parse-as-library` (see CLAUDE.md). No dependencies. Networking with a dedicated ephemeral `URLSession` (no cache, no cookies; redirects and `next` links only to `api.bitbucket.org`).
- Bitbucket Cloud auth: app passwords are retired. Use an **Atlassian API token** (scoped token for Bitbucket) with HTTP Basic auth, `email:token`. Scopes needed: `read:user:bitbucket`, `read:workspace:bitbucket` (to list workspaces), `read:repository:bitbucket`, `read:pullrequest:bitbucket`. Setup lists workspaces, then repos, to pick from. The setup dialog links to https://id.atlassian.com/manage-profile/security/api-tokens and lists these scopes.
- Rate limit: about 1,000 API calls per hour per user. One poll = 1 call (Mine) + 1 call per picked repo (To review), plus paging if more than 50 results. At a 5-minute interval that allows about 80 repos; the dialog warns above 50.
- No Bitbucket call can search reviewers across a workspace, which is why the user picks repos (decision below).

## Approaches considered (for finding PRs to review)

1. **Recently active repos**: check the ~30 most recently updated repos automatically. No setup, but can miss a review in a quiet repo.
2. **Repos the user picks** — **chosen by the user.** Exact, cheap on API calls; the user has to keep the list current.
3. **All repos, checked slowly**: complete, but lags 15–30 min and can hit the rate limit in a big workspace.

Layout: the user saw mockups of "A: one list with two sections" and "B: two filters inside the tab", and **chose B**.

## How it works

### Setup

- Menu bar menu gets **Connect Bitbucket…** (becomes **Bitbucket Settings…** once connected, plus **Disconnect Bitbucket**).
- The dialog (an `NSAlert` with an accessory view, like the existing `Setup.alert`) asks for: Atlassian email, API token (secure field), workspace slug, repos (one per line or comma-separated repo slugs).
- On save: call `GET https://api.bitbucket.org/2.0/user` to check the login and get the user's `uuid` and `account_id`. Check each repo exists (`GET /2.0/repositories/{ws}/{repo}`); show which ones failed, and don't save until the login works. Repos that fail can be kept with a warning (builder's call on exact wording).
- Storage (user chose: accept one Keychain prompt per app update): token in the Keychain (`kSecClassGenericPassword`, service `com.claudetaskbar.bitbucket`, account = email). Email, workspace, repo list, user uuid in `UserDefaults`.
- Keychain and ad-hoc signing: every new build has a new code signature, so after each update macOS asks once whether Claude Taskbar may use the item. Read the token **once at launch** (and after saving settings), keep it in memory only, never read it from the 5-minute timer. If the user denies, the PRs tab shows "Keychain access denied" with a **Try Again** action that reads it again. Do not create the item with an open access list.
- Disconnect deletes the Keychain item and those defaults, and hides the tab.

### Fetching

- A `PullRequestSource` (own class) with a `Timer` every **5 minutes**, plus on app launch, on Refresh, and when the PRs tab is opened if the data is older than 1 minute. Network on a background `URLSession`; results handed to the main thread.
- **Mine**: `GET /2.0/workspaces/{ws}/pullrequests/{user_uuid}?state=OPEN&pagelen=50&fields=…` with `fields` asking for `values.id, values.title, values.links.html.href, values.destination.repository.name, values.created_on, values.updated_on, values.participants.approved, values.participants.state, values.participants.role, values.participants.user.uuid, values.draft, next`. Drop PRs with `draft == true`.
- **To review**, per picked repo: `GET /2.0/repositories/{ws}/{repo}/pullrequests?q=state="OPEN" AND reviewers.uuid="{user_uuid}"&pagelen=50&fields=…` (same fields plus `values.author.display_name`). Keep only PRs where `draft` is not true and the user's own participant entry has `approved == false`. A PR where the user requested changes stays in the list (they still haven't approved). Calls for different repos may run concurrently (limit ~4 at once).
- Follow `next` links for paging.
- Sort both lists newest first by `updated_on`. Age text uses the existing `ageText` on `updated_on`.

### Errors

- Keychain denied or item missing: see Setup; no network calls until a token is available.
- 401/403: footer shows "Bitbucket login failed — open Bitbucket Settings"; counts are hidden (not shown as 0).
- 429: skip until the next interval, keep the last good data, footer says "Bitbucket rate limit, retrying later".
- Network down / other errors: keep the last good data, footer shows "Couldn't reach Bitbucket · last updated N min ago".
- A single repo failing (404, renamed): the rest still show; footer notes "1 repo couldn't be checked".

### Panel

- Only when Bitbucket is connected: a segmented control **Claude N | PRs ⬤5 3** under the header. The selected tab is remembered (`UserDefaults`).
- Claude tab: exactly today's panel (question cards, rows, usage footer).
- PRs tab: the **To review / Mine** filter, the rows, the PR footer. **Question cards still show above the PR list** so a Claude question is never hidden by being on the PRs tab. (My call; see below.)
- Menu bar title count stays Claude-only.
- Rows reuse the look of `RowView` (dot, title, subtitle, age); orange dot for To review, blue for Mine, red for Mine with changes requested. Max 12 rows like today, then "N more not shown".
- Empty states: "Nothing waiting for your review." / "You have no open PRs."
- The panel resizes with `resizePanel()` like today; PR data changes only trigger a resize when the list signature changes.

## Calls I made (the user can override)

- Question cards stay visible on the PRs tab.
- "Mine" is workspace-wide (not limited to the picked repos), since Bitbucket offers that in one call.
- 5-minute refresh interval.
- Menu bar count stays Claude-only.
- PRs where the user requested changes count as "waiting for my approval".

## Left to the builder

- Exact view classes and how the segmented control is drawn (native `NSSegmentedControl` or custom labels matching the header).
- Dialog layout details and validation messages.
- Whether `PullRequestSource` uses async/await or completion handlers (must build with the deployment target in `build-app.sh`).
- Tests: the Swift app has no unit tests; verify by building and running against the real workspace. If parsing logic is non-trivial, a small Python test of the query/filter rules is optional.
- Update README, CLAUDE.md (Files / Other behavior), and the site copy if the feature is user-facing in the release.
