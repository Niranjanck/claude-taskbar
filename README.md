# Claude Taskbar

An always-on-top panel for macOS that lists your Claude work in one place and lets you answer Claude's questions without switching windows:

- **Claude Code sessions**, from any terminal or editor, via Claude Code hooks
- **claude.ai chats** open in Chrome, via a small Chrome extension

The panel stays above other windows, appears on every Space, and also shows over full-screen apps.

## Build and share it

Claude Taskbar is a regular Mac app. On a Mac with the Xcode Command Line Tools:

```bash
bash build-app.sh
```

This builds `dist/Claude Taskbar.app` for both Apple silicon and Intel Macs, and packs it two ways:

- `dist/Claude-Taskbar-1.4.2.dmg`: the file you share. It contains the app, a shortcut to Applications, and a "Read Me First" for the person installing it (the same text as `INSTALL.txt`).
- `dist/Claude-Taskbar-1.4.2.pkg`: an installer that puts the app in /Applications, for deploying through MDM. Set `INSTALLER_ID="Developer ID Installer: Your Company (TEAMID)"` to sign it.

To set the version number: `VERSION=1.4.2 bash build-app.sh`.

### Opening without a security warning

By default the app is signed ad hoc, so the first time someone opens it, macOS asks them to confirm (the steps are in `INSTALL.txt`). To remove that step, sign and notarize it with an Apple Developer ID. This needs an Apple Developer account ($99 a year, or your company's):

```bash
xcrun notarytool store-credentials claude-taskbar --apple-id you@example.com --team-id TEAMID   # once
DEVELOPER_ID="Developer ID Application: Your Company (TEAMID)" NOTARY_PROFILE="claude-taskbar" bash build-app.sh
```

## What the app does on first launch

- Shows a welcome window. **Connect to Claude Code** adds the hooks to `~/.claude/settings.json`, after saving a backup. It also offers to open the app at login (macOS 13 and later).
- Copies its hook and bridge scripts to `~/.claude-taskbar/`. It does this on every launch, so updating the app updates them too.
- Runs the local bridge for the Chrome extension itself, and stops it when you quit.
- Removes the launchd agents that older versions created with `install.sh`.

Everything is in the menu bar icon afterwards: **Connect/Disconnect from Claude Code**, **Set Up Chrome Extension…**, **Open at Login**, and **About**.

Python 3 is needed for the hooks. It comes with Apple's Command Line Tools, which most developers already have. If they're missing, the app offers to install them.

## Answering questions in the panel

When Claude needs you, a card appears at the top of the panel with a soft sound. **Claude Code never waits for the panel**: the question is still in the terminal, and whichever side you answer, the other clears.

### Two-way sync: start Claude Code with `claude-tb`

Choose **Two-Way Sync with claude-tb…** in the menu bar icon once (it can add `~/.claude-taskbar/bin` to your PATH). Then run `claude-tb` instead of `claude`; it takes the same arguments. It starts Claude Code with Claude Taskbar's channel (`channel_server.py`), so:

| Claude is asking | Panel | Terminal |
|---|---|---|
| Permission to run a command, edit a file, or use a tool | **Allow** / **Deny** | its usual dialog; first answer wins |
| A question at the end of its reply | type a reply, press Return | type your reply as usual |
| A multiple-choice question | shown read-only | pick in Claude Code's picker |

Channels are a Claude Code research preview: Claude Code shows a warning about development channels on every start (choose "I am using this for local development"), and Team/Enterprise organizations must allow channels.

### Answer in the panel, terminal waits

Without channels (or when your organization has turned them off; Claude Code then says "blocked by org policy" when `claude-tb` starts), the panel can't share a prompt with the terminal. This mode is separate from channels: it uses Claude Code's standard hooks and doesn't load or enable a channel. It is off by default. Because it lets the panel approve permission prompts, an organization that turned channels off should decide whether to allow it before rolling Claude Taskbar out; managed settings can restrict hooks. Choose **Answer Questions in Panel (Terminal Waits)** in the menu bar icon (`"blocking": true` in `config.json`): permission prompts get **Yes / No** and multiple-choice questions get their options. Claude Code waits for your answer, and the terminal can't answer while it waits; **Answer in terminal** hands the question back, and so does a timeout (`timeout_seconds`, 60 seconds by default) or quitting the panel. Press Esc in the terminal to stop waiting right away. Questions at the end of a reply never wait, even in this mode: reply in the terminal (Claude Code would hold a reply typed there until the panel's wait ended).

### Sessions started with plain `claude`

Questions show as read-only cards with **Open Claude Code** (brings the terminal forward) and **Dismiss**.

### claude.ai

When a claude.ai reply ends with a question, type a reply and press Return, or **Open chat** / **Dismiss**.

A "question at the end of its reply" means the last line of Claude's message ends with a question mark.

### Settings

Create `~/.claude-taskbar/config.json` to change what the panel shows:

```json
{
  "permissions": true,
  "choices": true,
  "replies": true,
  "blocking": false,
  "timeout_seconds": 60
}
```

Set any of the first three to `false` to keep that kind of question in the terminal only. `"blocking": true` brings back the old behavior for sessions without `claude-tb`: the panel takes permission prompts and multiple-choice questions and Claude Code waits for them (**Answer in terminal** hands it back; after `timeout_seconds` it goes back by itself).

### Plan usage without a terminal (optional)

The usage bar normally gets its numbers from a terminal session's status line, which the Claude desktop app doesn't run. If you only use the desktop app, choose **Show Plan Usage Without a Terminal** in the menu bar icon (`"desktop_usage": true` in `config.json`). It's off by default.

While it's on, Claude Taskbar runs `usage_poller.py` every 3 minutes. It reads Claude Code's own login from your Keychain and asks Anthropic's usage endpoint for the same numbers `/usage` shows. It makes no model call, and the login is only held in memory, never saved or logged. Caveats:

- **The endpoint isn't documented**, so it may change or stop working without notice. The bar then keeps its last numbers.
- **It uses the terminal's Claude Code login**, not the desktop app's. That login expires every few hours; when it has, the poller runs one tiny `claude -p` call (Haiku, no tools or hooks, at most once per 30 minutes) so Claude Code renews it, which uses a sliver of your plan. If the terminal is logged out altogether, run `claude auth login` once.
- When a terminal session's status line has written usage in the last few minutes, the poller leaves it alone.

Problems are logged to `~/.claude-taskbar/usage_poller.log`.

## Bitbucket PRs (optional)

The panel can also list your Bitbucket Cloud pull requests. It's off until you turn it on, and read-only: it never changes anything on Bitbucket.

1. In the menu bar icon, choose **Connect Bitbucket…**.
2. Create an API token at https://id.atlassian.com/manage-profile/security/api-tokens with the scopes `read:user:bitbucket`, `read:workspace:bitbucket`, `read:repository:bitbucket` and `read:pullrequest:bitbucket`. After signing in you pick the workspace and repos from lists.
3. Enter your Atlassian email, the token and your workspace, then pick the repositories to watch.

A **Claude | PRs** switch appears at the top with counts: orange for PRs waiting for your approval, grey for your own open PRs. **To review** shows PRs waiting on you in the picked repositories; **Mine** shows your open PRs across the whole workspace. Drafts are left out. Click a PR to open it in your browser. To hide one you don't care about, hover and click **✕** (or right-click → **Remove from List**); **Show Removed PRs** in the menu brings them back. The list refreshes every 5 minutes, or use **Refresh**. The menu bar count still counts only Claude tasks.

The token is stored in the macOS Keychain. Because the app is not signed with a Developer ID, macOS asks for Keychain access once after each app update; choose **Always Allow**. **Bitbucket Settings…** edits the connection and **Disconnect Bitbucket** removes it.

## The task list

| Dot | Meaning |
|---|---|
| Blue, pulsing | Claude is working |
| Orange | Claude needs you |
| Green | Claude finished its reply |
| Grey | Idle |

- **Plan usage:** the bottom of the panel shows how much of your plan's current session (5-hour) limit is used, as a bar with the reset time, plus the weekly limit underneath — the same numbers as Claude Code's `/usage`. Claude Code shares them only with a status line command, so Claude Taskbar adds one (`statusline.py`, showing the model and these percentages) if you don't already have a status line; it never replaces yours, and Disconnect removes it. The bar appears after a Claude Code session has drawn its status line, and only for plans that report usage. If you only use the Claude desktop app, see **Plan usage without a terminal** below.
- **Subagents:** a Claude Code row shows how many subagents are working on that task (for example "· 3 subagents"); hover over the row to see what each one is doing. A task whose turn has ended stays blue while background subagents are still running.
- **Click a Claude Code row** to bring its terminal or editor app to the front.
- **Click a claude.ai row** to switch to that Chrome tab. macOS asks once for permission to control Chrome.
- **Drag the header** to move the panel; **click the header** to collapse the task list. Question cards stay visible when it's collapsed.
- **Hide the panel** with the round button at the right of the header, or press **Control-Option-C** from any app. Press it again, click the menu bar icon, or open Claude Taskbar from Spotlight to bring it back. A new question from Claude also brings it back.
- The **menu bar icon** shows how many tasks are active, and lets you hide the panel or quit.

## Limits

- **Claude desktop app and Cowork tasks aren't shown.** They don't offer any way for outside tools to read their status or answer for you. Chats you run on claude.ai in Chrome are tracked.
- **claude.ai depends on its page markup.** The extension finds the Stop button, Claude's replies, the message box, and the send button by selectors at the top of `chrome-extension/content.js`. If claude.ai changes its page and something stops working, update those.
- **claude.ai's tappable option buttons aren't shown as options.** Type the option's name as your reply instead, which Claude reads the same way.
- **A reply typed for claude.ai replaces any unsent draft** in that chat's message box.
- **Replies to a claude.ai tab you haven't looked at for a while can take up to a minute,** because Chrome slows down background tabs.
- **Commands are visible on screen.** Permission cards show the full command Claude wants to run. Keep this in mind when sharing your screen.

## Uninstall

In the menu bar icon, choose **Disconnect from Claude Code**, then **Quit**, and delete the app. Or run `bash uninstall.sh`, which also removes `~/.claude-taskbar` and anything older versions installed.

## How it fits together

```
Claude Code ── hooks ──> claude_hook.py ──> sessions/*.json, questions/*.json ──┐
            <── answer ── claude_hook.py <══ panel.sock (checked peer) ═══════┤
            ── channel ─> channel_server.py ─> questions/*.json               ├── ClaudeTaskbar.app (panel)
            <── verdict ─ channel_server.py <══ panel.sock ════════════════════┤
claude.ai tab ── extension ── native messaging ─> native_host.py ─> web/*.json ┤
              <── reply ───────────────────────── native_host.py <══ panel.sock┘
```

Questions, sessions and tab state live in `~/.claude-taskbar/` (only your account can read it). Answers are never written to files: the panel sends them over a Unix socket, and the hook, channel and Chrome host only accept them from the app installed in `/Applications`. Each answer also carries a hash of what the card showed, so an answer to a card whose text was changed is discarded. This stops a dropped file, or an answer meant for a different card, from approving a prompt or sending a reply. It does not protect against a program already running as you: the check looks at where the app runs from, not at its code signature (the app is ad-hoc signed), so such a program could replace the installed app (admin accounts can write to `/Applications`), take over the socket while the panel isn't running, or edit the hook scripts or Claude Code's settings. The Chrome extension uses Chrome native messaging, so there's no network port.

## License

MIT. See [LICENSE](LICENSE).
