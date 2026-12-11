"""A live (channel) permission card must show the full call the hook saw, not Claude Code's
shortened input_preview, and only when the preview really is the start of that call.
Otherwise it says the text is shortened. Very long text is never cut silently."""
import glob, importlib.util, json, os, subprocess, sys, tempfile, time
repo = sys.argv[1]
home = tempfile.mkdtemp(); os.environ["HOME"] = home
base = os.path.join(home, ".claude-taskbar"); qdir = os.path.join(base, "questions")
os.makedirs(qdir)
open(os.path.join(base, "panel.alive"), "w").close()
spec = importlib.util.spec_from_file_location("claude_hook", os.path.join(repo, "claude_hook.py"))
hook = importlib.util.module_from_spec(spec); spec.loader.exec_module(hook)
ok = True
def check(name, cond, extra=""):
    global ok; ok &= bool(cond); print(("PASS " if cond else "FAIL ") + name, extra)

long_cmd = "echo start && " + " && ".join(f"echo step{i}" for i in range(400)) + " && rm -rf build"
body = hook.permission_body("Bash", {"command": "x" * 25_000})
check("very long text says it was cut", body.startswith("x" * 20_000) and "5,000 more characters not shown" in body)
check("short text is unchanged", hook.permission_body("Bash", {"command": "ls"}) == "ls")

p = subprocess.Popen([sys.executable, os.path.join(repo, "channel_server.py")], stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, text=True, env=dict(os.environ, HOME=home), cwd=repo)
def send(o): p.stdin.write(json.dumps(o) + "\n"); p.stdin.flush()
send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
p.stdout.readline(); time.sleep(0.3)
pid = json.load(open(glob.glob(os.path.join(base, "channels", "*.json"))[0]))["claude_pid"]

def info_card(name, cmd, created):
    inp = {"command": cmd, "description": "Build"}
    json.dump({"id": name, "kind": "permission-info", "tool": "Bash", "claude_pid": pid, "created": created,
               "title": "t", "body": hook.permission_body("Bash", inp), "description": "Build",
               "input_json": hook.input_json(inp)}, open(os.path.join(qdir, name + ".json"), "w"))

# An older, different Bash prompt is waiting too: the live card must pair with the matching one.
info_card("old", "ls -la", 1)
info_card("mine", long_cmd, 2)
preview = hook.input_json({"command": long_cmd, "description": "Build"})[:200] + "…"
send({"jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
      "params": {"request_id": "abcde", "tool_name": "Bash", "description": "Build", "input_preview": preview}})
time.sleep(0.4)
live = json.load(open(os.path.join(qdir, f"ch-{pid}-p-abcde.json")))
check("live card shows the full command", live["body"] == long_cmd, live["body"][:80])
check("it replaced the matching read-only card, not the older one",
      not os.path.exists(os.path.join(qdir, "mine.json")) and os.path.exists(os.path.join(qdir, "old.json")))

# No read-only card matches: keep the preview and say it's shortened.
send({"jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
      "params": {"request_id": "fghij", "tool_name": "Bash", "description": "x",
                 "input_preview": '{"command":"rm -rf /tmp/a /tmp/b /tmp/c…'}})
time.sleep(0.4)
live = json.load(open(os.path.join(qdir, f"ch-{pid}-p-fghij.json")))
check("unmatched shortened preview is marked", "sent only the start" in live["body"], live["body"])

# A complete preview needs no note.
send({"jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
      "params": {"request_id": "klmno", "tool_name": "Read", "description": "", "input_preview": '{"file_path": "/x"}'}})
time.sleep(0.4)
live = json.load(open(os.path.join(qdir, f"ch-{pid}-p-klmno.json")))
check("complete preview shown as is", live["body"] == "/x", live["body"])
p.stdin.close(); p.wait(timeout=5)
print("ALL PASS" if ok else "SOME FAILED")
