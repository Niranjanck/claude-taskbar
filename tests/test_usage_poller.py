"""usage_poller.py must write usage.json in statusline.py's format, keep a window the
endpoint didn't send, and leave fresh status line numbers alone."""
import importlib.util, json, os, sys, tempfile, time
repo = sys.argv[1]
home = tempfile.mkdtemp(); os.environ["HOME"] = home
spec = importlib.util.spec_from_file_location("usage_poller", os.path.join(repo, "usage_poller.py"))
up = importlib.util.module_from_spec(spec); spec.loader.exec_module(up)
ok = True
def check(name, cond, extra=""):
    global ok; ok &= bool(cond); print(("PASS " if cond else "FAIL ") + name, extra)

w = up.to_window({"utilization": 13.0, "utilization_precise": 12.9, "resets_at": "2026-12-02T09:40:00+00:00"})
check("converts a window", w == {"used_percentage": 12.9, "resets_at": 1796204400.0}, w)
check("ignores a missing window", up.to_window(None) is None and up.to_window({"utilization": None}) is None)

saved = {"rate_limits": {"seven_day": {"used_percentage": 20, "resets_at": 9999999999}}}
up.write_usage({"five_hour": {"utilization": 30, "resets_at": "2099-01-01T00:00:00+00:00"}, "seven_day": None}, saved)
got = json.load(open(up.USAGE_FILE))
check("writes the received window and keeps the other",
      got["rate_limits"]["five_hour"]["used_percentage"] == 30
      and got["rate_limits"]["seven_day"]["used_percentage"] == 20 and got["source"] == "usage_poller", got)
check("nothing received, nothing written", up.write_usage({}, got) is False)

now = time.time()
check("fresh status line numbers are left alone", up.statusline_is_fresh({"updated": now - 10}))
check("its own numbers are not 'fresh status line'", not up.statusline_is_fresh({"updated": now - 10, "source": "usage_poller"}))
check("old status line numbers get replaced", not up.statusline_is_fresh({"updated": now - 3600}))
check("an expired token is spotted", up.expired({"expiresAt": (now - 5) * 1000}) and not up.expired({"expiresAt": (now + 3600) * 1000}))
print("ALL PASS" if ok else "SOME FAILED")
