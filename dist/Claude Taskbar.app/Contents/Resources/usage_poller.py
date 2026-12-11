#!/usr/bin/env python3
"""Plan usage for people who don't run Claude Code in a terminal (opt-in).

Claude Code shares plan usage only with a terminal session's status line (statusline.py),
so someone who only uses the Claude desktop app never gets a usage bar. When
config.json has "desktop_usage": true, the app runs this every 3 minutes. It:

1. reads Claude Code's own login (Keychain item "Claude Code-credentials"),
2. asks Anthropic's usage endpoint for plan usage (read-only, no model call; the same
   numbers as /usage, but the endpoint is not documented and may change),
3. writes usage.json in the format statusline.py uses.

The token stays in memory: never printed, logged or saved. This script never refreshes
it. When it has expired, it runs one tiny `claude -p` Haiku call (no hooks, tools, MCP
servers or saved session) so Claude Code renews its own login, at most once per 30
minutes. Any failure leaves usage.json as it was and is logged to usage_poller.log.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime

BASE = os.path.expanduser("~/.claude-taskbar")
USAGE_FILE = os.path.join(BASE, "usage.json")
LOG_FILE = os.path.join(BASE, "usage_poller.log")
RENEW_STAMP = os.path.join(BASE, ".usage_renew")
URL = "https://api.anthropic.com/api/oauth/usage"
WINDOWS = ("five_hour", "seven_day")
RENEW_EVERY = 30 * 60      # never retry a renewal more often than this
STATUSLINE_FRESH = 150     # a terminal status line wrote usage this recently: leave it alone
CLAUDE_PATHS = ("~/.local/bin/claude", "~/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude")


def log(msg):
    try:
        if os.path.getsize(LOG_FILE) > 64 * 1024:
            os.replace(LOG_FILE, LOG_FILE + ".old")
    except OSError:
        pass
    try:
        with open(LOG_FILE, "a") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except OSError:
        pass


def read_oauth():
    r = subprocess.run(["/usr/bin/security", "find-generic-password", "-s",
                        "Claude Code-credentials", "-w"], capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        log(f"no Claude Code login in the Keychain (exit {r.returncode})")
        return None
    try:
        return (json.loads(r.stdout) or {}).get("claudeAiOauth") or {}
    except ValueError:
        log("Claude Code login in the Keychain is not JSON")
        return None


def expired(oauth):
    exp = oauth.get("expiresAt")
    return bool(exp) and exp / 1000 < time.time() + 60


def claude_binary():
    for p in CLAUDE_PATHS:
        p = os.path.expanduser(p)
        if os.access(p, os.X_OK):
            return p
    return shutil.which("claude")


def renew():
    """Let Claude Code renew its own login with one tiny Haiku call."""
    try:
        if time.time() - os.path.getmtime(RENEW_STAMP) < RENEW_EVERY:
            return False
    except OSError:
        pass
    claude = claude_binary()
    if not claude:
        log("token expired and the claude command was not found; can't renew")
        return False
    open(RENEW_STAMP, "w").close()
    cmd = [claude, "-p", "Reply with OK", "--model", "haiku", "--no-session-persistence",
           "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
           "--setting-sources", "user", "--settings", '{"disableAllHooks": true}']
    try:
        r = subprocess.run(cmd, cwd=BASE, capture_output=True, text=True, timeout=120,
                           stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired) as e:
        log(f"renew failed: {type(e).__name__}")
        return False
    log(f"token expired; renewed via claude -p (exit {r.returncode})")
    return r.returncode == 0


def token():
    oauth = read_oauth()
    if oauth is None:
        return None
    if not oauth.get("accessToken"):
        log("Claude Code is logged out in the terminal; run `claude auth login` once")
        return None
    if expired(oauth):
        if not renew():
            return None
        oauth = read_oauth() or {}
        if expired(oauth) or not oauth.get("accessToken"):
            log("token still expired after renewal")
            return None
    return oauth.get("accessToken")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """urllib would follow a redirect with the Authorization header still attached,
    even to another host; the login token must only ever go to api.anthropic.com."""
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def fetch(tok):
    req = urllib.request.Request(URL, headers={
        "Authorization": f"Bearer {tok}",
        "anthropic-beta": "oauth-2025-04-20",
        "Content-Type": "application/json",
        "User-Agent": "claude-taskbar",
    })
    try:
        with OPENER.open(req, timeout=20) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        log(f"HTTP {e.code}")
    except (urllib.error.URLError, TimeoutError, ValueError) as e:
        log(f"request failed: {type(e).__name__}")
    return None


def to_window(w):
    """The endpoint's window ({utilization, resets_at ISO}) in statusline.py's format."""
    if not isinstance(w, dict):
        return None
    used = w.get("utilization_precise", w.get("utilization"))
    if not isinstance(used, (int, float)) or isinstance(used, bool):
        return None
    out = {"used_percentage": used}
    try:
        out["resets_at"] = datetime.fromisoformat(w["resets_at"]).timestamp()
    except (KeyError, TypeError, ValueError):
        pass
    return out


def load_saved():
    try:
        with open(USAGE_FILE) as f:
            saved = json.load(f)
        return saved if isinstance(saved, dict) else {}
    except (OSError, ValueError):
        return {}


def statusline_is_fresh(saved):
    """statusline.py's numbers come straight from Claude Code; don't overwrite fresh ones."""
    updated = saved.get("updated")
    return ("source" not in saved and isinstance(updated, (int, float))
            and time.time() - updated < STATUSLINE_FRESH)


def write_usage(data, saved):
    fresh = {k: v for k in WINDOWS if (v := to_window(data.get(k)))}
    if not fresh:
        log("no usage windows in the response")
        return False
    limits = saved.get("rate_limits") if isinstance(saved.get("rate_limits"), dict) else {}
    limits = dict(limits)
    limits.update(fresh)
    rec = {"rate_limits": limits, "updated": time.time(), "source": "usage_poller"}
    os.makedirs(BASE, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=BASE, suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(rec, f)
    os.replace(tmp, USAGE_FILE)
    return True


def main():
    saved = load_saved()
    if statusline_is_fresh(saved):
        return
    tok = token()
    if not tok:
        return
    data = fetch(tok)
    if isinstance(data, dict):
        write_usage(data, saved)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # never let a traceback carry anything sensitive
        log(f"error: {type(e).__name__}")
    sys.exit(0)
