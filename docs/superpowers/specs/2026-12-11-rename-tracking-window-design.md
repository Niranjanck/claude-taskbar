# Rename: Claude Taskbar → Tracking Window (short design)

## Why
"Claude" is Anthropic's trademark; the product name shouldn't use it. The owner has the domain
trackingwindow.com, so the new name is **Tracking Window**. Descriptions may still say what it
works with ("for Claude Code and claude.ai"), with the existing "not made by or affiliated with
Anthropic" note.

## Approaches
1. **Rename everything people see; keep hidden IDs (chosen).** App, site, menus, dialogs,
   extension, installers, command. Hidden IDs stay, so existing installs keep their settings,
   Bitbucket login, hooks and extension link with no migration.
2. Rename hidden IDs too (clean break): every user's settings, Keychain item, hooks and Chrome
   bridge must be migrated; high risk for no visible gain.
3. Change only the display name: leaves "claude-tb" and "Claude-Taskbar-x.dmg" in front of people.

## What changes
- App: `Tracking Window.app`, executable `TrackingWindow`, CFBundleName "Tracking Window".
  Installers `Tracking-Window-<version>.dmg/.pkg`. Version 1.5.0.
- All user-facing text: menus, dialogs, cards, About, INSTALL.txt, README, site, Chrome
  extension name/description, notifications.
- Command `claude-tb` → `tw` (new launcher, same behavior). The old `claude-tb` keeps working
  for existing users (same launcher, not advertised). PATH line unchanged (same folder).
- Peer check (`panel_link.py`) accepts `/Applications/Tracking Window.app/Contents/MacOS/TrackingWindow`
  only. `pkg-scripts/postinstall` uses the new path.
- Moving from the old app: single-instance check also quits a running `ClaudeTaskbar`.
  The .pkg postinstall deletes `/Applications/Claude Taskbar.app`; the app, on launch, finds an
  old copy in /Applications and moves it to the Trash (it can no longer answer anyway).
  "Open at Login" re-registers the new app.
- Site: same Cloudflare Pages project; owner adds trackingwindow.com as a custom domain
  (Cloudflare dashboard → Pages → Custom domains). Links in the app/README point to
  https://trackingwindow.com.
- GitHub repo: owner renames it in GitHub settings (old URL redirects); remote URL updated.

## What stays (hidden IDs)
`~/.claude-taskbar/`, `com.claudetaskbar.app` bundle ID, Keychain service
`com.claudetaskbar.bitbucket`, Chrome native host `com.claudetaskbar.bridge` and the extension
key/ID, UserDefaults keys, hook marker `/.claude-taskbar/claude_hook.py`, source file names.
Users never see these. Renaming them is a later, separate change if ever wanted.

## Expected side effects
macOS asks once for Keychain access and Accessibility must be re-granted (new app path), as with
every ad-hoc update. Logo/icon unchanged (it has no Claude branding).

## Tests
Existing suite with updated paths; a grep check that no user-facing file says "Claude Taskbar"
(except the migration code and the changelog note).
