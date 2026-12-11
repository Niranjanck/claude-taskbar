# Tracking Window

An always-on-top macOS panel that lists every Claude Code session and claude.ai chat, and shows Claude's questions (permission prompts, multiple-choice questions, questions at the end of a reply) so they can be answered without hunting for the right terminal. Tagline: "Every AI coding task, always on top." It's an independent tool, not made by or affiliated with Anthropic; keep that note in user-facing copy.

**Name:** called Claude Taskbar until 1.5.0; renamed to Tracking Window (domain trackingwindow.com) because "Claude" is Anthropic's trademark. Copy may say what it works with ("for Claude Code and claude.ai"), never use Claude in the product name. Hidden IDs kept on purpose so installs carry over without migration: `~/.claude-taskbar/`, bundle id `com.claudetaskbar.app`, Keychain service `com.claudetaskbar.bitbucket`, native host `com.claudetaskbar.bridge`, the MCP server name `claude-taskbar`, UserDefaults keys, source file names. Executable is `TrackingWindow`; the launcher is `tw` (`claude-tb` still installed for existing users). On launch the app moves an old `/Applications/Claude Taskbar.app` (same bundle id) to the Trash; the .pkg postinstall deletes it.

## How it fits together

```
Claude Code ── hooks ──> claude_hook.py ──> sessions/*.json, questions/*.json ──┐
            <── answer ── claude_hook.py <══ panel.sock (checked peer) ═══════┤
            ── channel ─> channel_server.py ─> questions/*.json               ├── ClaudeTaskbar.app (panel)
            <── verdict ─ channel_server.py <══ panel.sock ════════════════════┤
claude.ai tab ── extension ── native messaging ─> native_host.py ─> web/*.json ┤
              <── reply ───────────────────────── native_host.py <══ panel.sock┘
```

State goes through files in `~/.claude-taskbar/` (owner-only, 0700). **Answers never do**: the panel sends them only over the Unix socket `panel.sock` (0600). Clients (`panel_link.py`) accept a peer only if `LOCAL_PEERPID` + `proc_pidpath` gives exactly `/Applications/Tracking Window.app/Contents/MacOS/ClaudeTaskbar` (`~/Applications` was dropped in 1.5.0: any same-user program can create it), and an answer only if its `shown` hash matches the card they asked (title, description, body, choice labels, each written as `<utf-8 byte length>:<text>` and concatenated; `shownHash` in Swift must stay identical, `tests/test_hash_parity.py` checks). The channel server keeps pending requests in memory and ignores card files for verdicts. Not a code-signature check (ad-hoc build): a same-user program that overwrites the installed app, or edits the hooks/settings, can still get around it. Use a Developer ID designated-requirement check once a certificate exists.

| Path | Written by | Read by |
|---|---|---|
| `sessions/<session_id>.json` | hooks | panel |
| `questions/<id>.json` | hooks, channel server | panel |
| `panel.sock` | panel (Unix socket, answers only) | blocking hook, channel server, native host |
| `web/<tab>.json` | native host | panel |
| `channels/<claude_pid>.json` | channel server (marker: this session is synced) | hooks |
| `panel.alive` | panel, touched every 1 s by a timer in `.common` run-loop mode (keeps going while a dialog is open) | hooks (only wait when fresh, < 5 s) |
| `config.json` | user, menu toggles | hooks, app |
| `usage.json` | `statusline.py`, `usage_poller.py` | panel (`UsageFooter`) |
| `mcp.json`, `bin/tw` | app, on every launch | the `tw` launcher |

Writes are atomic (temp file + rename). Ids are validated before use as file names.

## Files

- `ClaudeTaskbar.swift`: the app (with `Bitbucket.swift`, below), AppKit, no dependencies. Non-activating `NSPanel` (floating, all Spaces, full-screen auxiliary), menu bar status item, Carbon global hot key Control-Option-C, first-launch setup (`enum Setup`), `AnswerServer` (panel.sock), follow-the-mouse across screens, single-instance enforcement. Entry point is `@main enum Main`. Built with `swiftc -O -parse-as-library ... ClaudeTaskbar.swift Bitbucket.swift`, not Xcode.
- `Bitbucket.swift`: Foundation/Security-only Bitbucket logic (models, parsing, fetcher with injectable transport, Keychain, settings, footer text); no AppKit so it compiles into the test harness. UI for the PRs tab (`TabBarView`, `PRRowView`, Bitbucket settings dialog) is in `ClaudeTaskbar.swift`.
- `claude_hook.py`: Claude Code hook. Plain mode records session state on SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Notification, Stop, SessionEnd. `--ask` mode handles PermissionRequest, PreToolUse(AskUserQuestion) and Stop. Never prints anything except decision JSON (stdout on UserPromptSubmit becomes model context).
- `install_hooks.py`: adds/removes hooks in `~/.claude/settings.json`, keeps other hooks, backs up first, idempotent. Hook commands are identified by the marker `/.claude-taskbar/claude_hook.py`.
- `channel_server.py`: MCP channel server (stdio JSON-RPC, stdlib only) for two-way sync. Declares `claude/channel` and `claude/channel/permission`; receives `notifications/claude/channel/permission_request`, writes a card, sends `notifications/claude/channel/permission` with the panel's verdict; delivers panel replies as `notifications/claude/channel`. Answers `protocolVersion` 2025-06-18 or older (Claude Code won't register a channel on 2026-07-28).
- `statusline.py`: Claude Code status line (installed by `install_hooks.py` only when the user has none; removed on disconnect only if ours). Saves `rate_limits` (five_hour, seven_day, used_percentage 0-100, resets_at epoch) from its stdin to `usage.json` for the panel's usage footer (`UsageFooter`). This is the only documented source of plan usage; verified present on a Claude Team plan on 2026-11-25 although the docs list only Pro/Max/Ultra.
- `usage_poller.py`: opt-in usage for desktop-app-only users (`config.json` `"desktop_usage": true`, menu item "Show Plan Usage Without a Terminal", confirm dialog before it turns on). The app runs it every 3 min (`startUsageTimer`/`pollUsage`, off the main thread, one at a time). Reads Claude Code's login (Keychain item `Claude Code-credentials`, `claudeAiOauth.accessToken`), GETs `https://api.anthropic.com/api/oauth/usage` (header `anthropic-beta: oauth-2025-04-20`; undocumented, no model call), writes `usage.json` with `"source": "usage_poller"`. Never refreshes the token itself (a refresh would rotate it under Claude Code); when expired it runs `claude -p` (Haiku, `disableAllHooks`, no tools/MCP/session) so Claude Code renews it, at most once per 30 min. Skips when `statusline.py` wrote within 150 s. The desktop app keeps its own login elsewhere and never renews this one; a wiped terminal login (seen once, cause unknown) is logged as "run `claude auth login`". Log: `usage_poller.log` (rotated at 64 KB). Tested on a Team plan 2026-12-02/10.
- `panel_link.py`: client side of `panel.sock` with the peer check; used by the hook, channel server and native host.
- `native_host.py`, `chrome-extension/`: claude.ai tab status and replies over Chrome native messaging (`com.claudetaskbar.bridge`, manifest in `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`, `allowed_origins` = the extension only). The manifest's `key` fixes the extension ID to `hdlholpbfnbghdhgbdaafdjfnnickejb`; don't change it. Only `https://claude.ai/` URLs are accepted. Replaced the localhost HTTP bridge (`web_bridge.py`, port 47823) in 1.2.0, which any local process or other account could reach.
- `build-app.sh`: universal (arm64 + x86_64) app bundle in `dist/`, ad-hoc signed unless `DEVELOPER_ID` is set, plus a `.dmg` and a `.pkg` (non-relocatable, installs to /Applications). `VERSION`, `INSTALLER_ID`, `NOTARY_PROFILE` env vars.
- `site/`: static landing page for Cloudflare Pages (project `claude-task-tracker`; live at https://trackingwindow.com, DNS on Cloudflare since 2026-12-11, also https://claude-task-tracker.pages.dev). Own look since 1.5.0 (cool grays, system sans headings, dark buttons, the icon's blue/orange/green); never Claude's ivory/clay or Anthropic fonts. Download buttons point to `Tracking-Window-1.5.0.dmg` in the same folder.
- `logo/`, `AppIcon.icns`: icon (1.5.0) is a dark rounded square with a light window floating on top of a darker one; inside, a vertical track links three status dots (blue working, orange needs you, green finished) with task bars. The menu bar glyph (`diamondGlyph`, name kept) is that window outline with two dots, as a template image. 16 and 32 pt use simplified art (one window, three big dots, thick bars), because the full drawing blurs there. Sources: `logo/draw-icon.swift` (1024 px) and `logo/draw-icon-small.swift` (16/32/64 px); `iconutil` builds `AppIcon.icns` from both. The site uses the same drawing as inline SVG and `icon-*.png` (`icon-64.png` = small art).

## How questions work (important design decisions)

Claude Code runs the PermissionRequest hook *before* showing its own prompt and waits for it. The first design made the hook wait for the panel, which left the terminal unusable while a card was open. Current design: **Claude Code never waits on the panel**, and whichever side answers, the other clears.

- Sessions started with `tw` (two-way sync): `tw` runs `claude --mcp-config ~/.claude-taskbar/mcp.json --dangerously-load-development-channels server:claude-taskbar`. Permission prompts are relayed by the channel, so both the terminal dialog and the panel card are live; Claude Code applies the first answer. Replies to end-of-turn questions typed in the panel go in through the channel.
- Other sessions (plain `claude`, the Claude app's Code tab): view-only cards (`permission-info`, `choice-info`, `reply-info`) with an "Open Claude Code" button.
- Live permission cards: Claude Code's `input_preview` is shortened, so the channel shows the full text from the hook's read-only card it replaces, but only if the preview is the start of that card's `input_json` (the hook's compact JSON of `tool_input`). Otherwise it shows the preview with a note that it's shortened. Text over 20,000 characters is cut with a visible note, never silently (`clip` in the hook). `tests/test_live_card.py`.
- Multiple-choice (AskUserQuestion) is always view-only: Claude Code only accepts that answer in its picker.
- Clearing cards answered in Claude Code (`clear_questions` in the hook): PostToolUse with the same tool name (allowed), UserPromptSubmit / Stop / SessionEnd (anything pending), Notification containing "waiting for your input" (a denied permission). Claude Code doesn't tell a channel when the terminal answered first, so the hooks do it.
- Non-blocking cards carry `claude_pid` instead of `hook_pid`; the panel removes cards whose process is gone.
- `config.json` `"blocking": true` restores the old behavior for permission prompts, multiple choice and end-of-reply questions (panel takes the question, Claude Code waits, "Answer in terminal" hands it back, `timeout_seconds` default 60 s). The terminal is unusable while it waits, which users reported as "answered in the terminal but nothing happened"; for end-of-reply questions Claude Code holds a reply typed in the terminal until the Stop hook returns. End-of-reply questions were non-blocking from 9be46ea (Dec 10) until Dec 11, when the reply field came back in blocking mode because the menu item promises "Answer Questions in Panel (Terminal Waits)".
- Tested for real on 2026-11-24 in a Claude Team org: Claude Code printed "--dangerously-load-development-channels blocked by org policy" (channelsEnabled not set), plus "server:claude-taskbar · no MCP server configured with that name" (a server from `--mcp-config` may not count for `server:`; untested whether `.mcp.json` or user-scope config fixes it). Because a blocked channel drops messages silently, the hook always writes the read-only card and the channel only swaps it for a live card after Claude Code has relayed a prompt to it (`verified` in the channel marker); replies go through the channel only once verified.
- Hooks run without a controlling terminal (checked in Warp and VS Code), so typing answers into the terminal with TIOCSTI is not possible.
- Channels are a research preview. Custom channels need the development flag, which shows a warning screen on every start. Team/Enterprise orgs must enable channels (`channelsEnabled`). Docs: https://code.claude.com/docs/en/channels-reference

## Other behavior to preserve

- Task title: Claude Code's own session title from the transcript (`custom-title` from /rename > `ai-title` > `agent-name` > `summary`), falling back to the first prompt. Subtitle is the latest prompt (markup like `<agent-message>` stripped), third line is "project: what Claude is doing".
- Removing a task hides it until that session gets a new prompt (`prompt_count` changes); a removed claude.ai chat returns when a new reply starts.
- The panel only takes keyboard focus when a text field is clicked, and hands focus back after answering.
- Only one copy runs; launching another quits the older one. Old launchd agents from the former `install.sh` are removed on launch (exact path comparison).
- Bitbucket PRs tab (optional, off until "Connect Bitbucket…" in the menu; becomes "Bitbucket Settings…" + "Disconnect Bitbucket"). Bitbucket Cloud only, read-only. Auth: Atlassian email + API token (scopes `read:user:bitbucket`, `read:workspace:bitbucket`, `read:repository:bitbucket`, `read:pullrequest:bitbucket`; https://id.atlassian.com/manage-profile/security/api-tokens), then the workspace (popup from `/2.0/user/workspaces`) and repos (checkboxes from `/2.0/repositories/{ws}`); either falls back to typing if the list fails. The token lives only in the Keychain (service `com.claudetaskbar.bitbucket`); the rest in UserDefaults (`bbEmail`, `bbWorkspace`, `bbRepos`, `bbUserUUID`, `prTab`, `prFilter`). Claude | PRs switch shows counts (orange = waiting for my approval, grey = my open PRs); To review / Mine filter. "To review" checks only the picked repos, "Mine" is workspace-wide. Drafts excluded. Click opens the PR in the browser (https only). ✕ on hover / right-click "Remove from List" hides a PR (`prRemoved`, keys `repo#id`); it stays hidden until "Show Removed PRs" in the menu, and the key is forgotten once the PR is in neither list after a complete fetch (`pruneRemoved`). Refresh every 5 min plus a Refresh button. Question cards stay visible on the PRs tab; the menu bar count is Claude-only. Ad-hoc builds: macOS asks for Keychain access once per app update ("Always Allow").
- Distribution: unsigned builds trigger Gatekeeper; managed Macs may not allow "Open Anyway". The plan for colleagues is the `.pkg` deployed through MDM. No Developer ID certificate is available yet.

## Known limits

- Cowork can't be tracked: it runs in a VM where user hooks don't run.
- Regular chats in the Claude desktop app have no API; only claude.ai in Chrome is tracked (via the extension, which depends on claude.ai's markup; selectors are at the top of `content.js`).
- Requires Python 3 from Apple's Command Line Tools (`/usr/bin/python3`).
- A Windows/Linux version (Tauri rewrite) was started and deliberately abandoned; macOS only for now.

## Testing

- `bash tests/run.sh` runs everything (temporary HOME; the peer check against the running panel needs it installed in /Applications).
- Python: `python3 -m py_compile claude_hook.py channel_server.py install_hooks.py panel_link.py native_host.py`. Hooks can be exercised by piping hook JSON into `claude_hook.py` with `HOME` pointed at a temp folder. The channel server can be driven by writing JSON-RPC lines to its stdin.
- Bitbucket: `bash tests/test_bitbucket.sh` compiles `Bitbucket.swift` with `tests/bitbucket/BitbucketTests.swift` and runs it (also part of `tests/run.sh`). The UI side is not unit tested.
- Swift: `bash build-app.sh`, then `pkill -x ClaudeTaskbar; open "dist/Tracking Window.app"`. Not unit tested.
- Two-way sync, manual: start `tw` in a project, ask Claude to create a file; the panel and the terminal both show the prompt. Answer in one, check the other clears. Repeat answering on the other side.
- The two-way sync and the view-only cards were tested with simulated messages but not yet in a real `tw` session; verify that first.

## Open work

- Verify two-way sync end to end with real Claude Code (above).
- Repo: https://github.com/Niranjanck/claude-taskbar (public); local `main` tracks `origin/main`. The pre-GitHub local history is kept on branch `old-local`.
- MDM: IT has the .pkg (320 KB for 1.0.0; `build-app.sh` now makes `Tracking-Window-1.5.0.pkg`, about 400 KB); waiting to hear whether it must be signed with a Developer ID Installer certificate.
- Website: update the download file name and version text when releasing a new version.
