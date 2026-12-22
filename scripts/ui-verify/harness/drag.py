#!/usr/bin/env python3
"""One slow drag of one Settings slider, measured move by move.

The report: "you drag and the thumb stops halfway, and carrying on dragging does
nothing." This drives the real page in a real WKWebView with real NSEvents held
down between moves, and reads after each one:

  * the range's value and the value box's text,
  * whether the node under the pointer is still the node that was pressed,
  * whether the pointer movements still reach that node,
  * the page's own height and the window's (the only thing the popover can resize),
  * how many renders and refreshes the page ran, and whether it still holds the slider.

The page is the one the harness shoots - materialised from the same ref, served by
the same fixture server, with the same bridge stub - so a drag here is a drag of
that page. What this host does not have is the NSPopover's glass and arrow; a
window resize can stand in for the popover's (--resize-at).

    sh scripts/ui-verify/harness/drag.sh HEAD   # the page as committed
    sh scripts/ui-verify/harness/drag.sh work   # the working-tree dz/index.html
    sh scripts/ui-verify/harness/drag.sh HEAD --trigger push --row "Frame rate"

--trigger none    no state change during the drag: the control.
--trigger refresh refresh(false) with the fixture unchanged. On a page where the
                  tab switch did not record the signature it paints anyway.
--trigger push    the fixture changes and refresh(false) - the call AppDelegate
                  makes on every state change (dz/AppDelegate.swift:42-52).

Exit: 0 when the run produced a verdict, 4 when --expect does not match it.
"""
import copy
import http.server
import json
import os
import subprocess
import sys
import threading
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, HERE)
import harness          # noqa: E402
import fixtures         # noqa: E402

SOURCE = os.path.join(HERE, "tools", "dragdrive.swift")
STATE = "11-settings-client"


def state_named(name):
    for st in fixtures.states():
        if st["name"] == name:
            return st
    raise SystemExit("no fixture state named " + name)


def build(out_root):
    build_dir = os.path.join(out_root, "build")
    os.makedirs(build_dir, exist_ok=True)
    tool = os.path.join(build_dir, "dragdrive")
    if not os.path.exists(tool) or os.path.getmtime(SOURCE) > os.path.getmtime(tool):
        os.makedirs(os.path.join(build_dir, "mc"), exist_ok=True)
        proc = subprocess.run(["xcrun", "swiftc", "-O",
                               "-module-cache-path", os.path.join(build_dir, "mc"),
                               "-o", tool, SOURCE],
                              capture_output=True, text=True)
        if proc.returncode != 0:
            print(proc.stderr[-4000:], file=sys.stderr)
            raise SystemExit("dragdrive did not compile")
    return tool


def trigger_js(kind):
    if kind == "push":
        return 'return fetch("/api/shift").then(() => refresh(false)).then(() => 1)'
    if kind == "refresh":
        return 'return refresh(false).then(() => 1)'
    if kind == "none":
        return ""
    raise SystemExit("unknown trigger " + kind)


def serve(page, state, out_root):
    """The harness fixture server plus one extra endpoint: a real state change."""
    fx = harness.FixtureServer(page)
    fx.state = state
    Base = harness.make_handler(fx)

    def shift(s):
        s = copy.deepcopy(s)
        # One host setting moves. Any field in signature() would do; this one is
        # also the row being dragged, so the rebuild cannot be mistaken for the
        # live value box following the thumb.
        s.setdefault("session", {}).setdefault("settings", {})
        s["session"]["settings"]["frameRate"] = 59
        return s

    class Handler(Base):
        def do_GET(self):
            path = urllib.parse.urlsplit(self.path).path
            if path == "/api/shift":
                fx.state = shift(fx.state)
                self._send(200, b'{"ok":true}', "application/json")
                return
            super().do_GET()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    port = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return fx, server, port


def run_drag(ref, out_root, row, trigger, steps, settle_ms, resize_at, resize_height):
    page, meta = harness.materialise(ref, out_root)
    st = state_named(STATE)
    fx, server, port = serve(page, st["state"], out_root)
    tool = build(out_root)
    slug = "".join(c if c.isalnum() else "-" for c in row.lower()).strip("-")
    out = os.path.join(out_root, "drag-%s-%s.json" % (slug, trigger))
    job = {
        "url": "http://127.0.0.1:%d/?s=%s&p=drag" % (port, STATE),
        "out": out,
        "width": 380,
        "height": 620,
        "row": row,
        "steps": steps,
        "settleMs": settle_ms,
        "preTab": "settings",
        # For a real state push, get the panel up to date BEFORE the press: the
        # tab switch's own stale signature is a different defect, and it would
        # otherwise be the thing the push test measured.
        "settleRefresh": trigger == "push",
        "triggerAt": steps // 2 if trigger != "none" else -1,
        "triggerJs": trigger_js(trigger),
        "applyAfter": True,
        "resizeAt": resize_at,
        "resizeHeight": resize_height,
    }
    job_path = os.path.join(out_root, "job-%s-%s.json" % (slug, trigger))
    with open(job_path, "w") as fh:
        json.dump(job, fh)
    try:
        proc = subprocess.run([tool, job_path], capture_output=True, text=True, timeout=180)
        if not os.path.exists(out):
            print(proc.stdout[-2000:], proc.stderr[-4000:], file=sys.stderr)
            raise SystemExit("dragdrive did not write " + out)
        with open(out) as fh:
            rec = json.load(fh)
    finally:
        server.shutdown()
        server.server_close()
    return rec, meta, fx


def table(rec):
    print("%-10s %7s %6s %6s %4s %4s %8s %6s %5s %6s %6s %5s %5s" % (
        "sample", "t(ms)", "value", "box", "same", "ptr", "target", "active", "held", "defer", "appH", "innerH", "rnd"))
    for s in rec.get("samples", []):
        if "error" in s:
            print("%-10s  error: %s" % (s.get("tag"), s["error"]))
            continue
        print("%-10s %7.1f %6s %6s %4s %4s %8s %6s %5s %6s %6s %5s %5s" % (
            s.get("tag"), s.get("t", 0), s.get("value"), s.get("box"),
            "yes" if s.get("same") else "NO",
            "yes" if s.get("pointerOnRange") else "no",
            s.get("moveTarget"), (s.get("active") or "-")[:6],
            "yes" if s.get("held") else ("no" if s.get("held") is False else "-"),
            "yes" if s.get("deferred") else ("no" if s.get("deferred") is False else "-"),
            s.get("appH"), s.get("innerH"), s.get("renders")))


def verdict(rec, row):
    samples = [s for s in rec.get("samples", []) if "error" not in s and s.get("tag", "").startswith("move-")]
    if not samples:
        return "NO SAMPLES"
    trig = rec.get("job", {}).get("triggerAt", -1)
    after = [s for s in samples if int(str(s["tag"]).split("-")[1]) > trig]
    first = samples[0]
    release = next((s for s in rec.get("samples", []) if s.get("tag") == "release"), samples[-1])
    lost = next((s for s in after if not s.get("same")), None)
    if lost:
        return ("LOST at %s: the pressed node is gone; the thumb is frozen at %s for the "
                "%d moves after it, while the pointer keeps moving over a new row"
                % (lost["tag"], lost["value"], len(after)))
    if not any(s.get("value") != first.get("value") for s in after):
        return "HELD but the value never moved"
    return "HELD: %s -> %s over %d samples, same node throughout" % (
        first.get("value"), release.get("value"), len(samples))


def draft_value(rec):
    try:
        return json.loads(rec.get("after", "{}")).get("draft", {})
    except (ValueError, TypeError):
        return {}


def main(argv):
    ref = "work"
    out_root = os.environ.get("UI_VERIFY_OUT") or os.path.join(REPO, ".agents", "tmp", "verify")
    out_root = os.path.join(out_root, "harness-drag")
    row = "Frame rate"
    trigger = "push"
    expect = None
    steps = 40
    settle_ms = 25
    resize_at = -1
    resize_height = 0
    args = list(argv)
    if args and not args[0].startswith("-"):
        ref = args.pop(0)
    while args:
        a = args.pop(0)
        if a == "--row":
            row = args.pop(0)
        elif a == "--trigger":
            trigger = args.pop(0)
        elif a == "--expect":
            expect = args.pop(0)
        elif a == "--steps":
            steps = int(args.pop(0))
        elif a == "--settle":
            settle_ms = int(args.pop(0))
        elif a == "--resize-at":
            resize_at = int(args.pop(0))
        elif a == "--resize-height":
            resize_height = float(args.pop(0))
        elif a == "--out":
            out_root = os.path.abspath(args.pop(0))
        elif a == "--json":
            pass
        else:
            raise SystemExit("unknown option " + a)
    os.makedirs(out_root, exist_ok=True)

    rec, meta, fx = run_drag(ref, out_root, row, trigger, steps, settle_ms, resize_at, resize_height)
    print("drag: page %s %s (sha256 %s)  row %r  trigger %r" % (
        meta["mode"], meta["commit"][:9], meta["sourceSha256"][:16], row, trigger))
    print("  before the press: " + str(rec.get("beforeDrag")))
    print("  row: " + json.dumps(rec.get("row")))
    print("  press: " + json.dumps(rec.get("press")))
    if rec.get("triggerResult") is not None:
        print("  trigger result: " + str(rec.get("triggerResult")))
    table(rec)
    v = verdict(rec, row)
    print("VERDICT " + v)
    print("  draft after release: " + json.dumps(draft_value(rec)))
    print("  page errors: " + json.dumps(rec.get("errors") or (rec.get("after") and json.loads(rec["after"]).get("errors")) or []))
    posts = [p for p in fx.posts if p["path"] == "/api/settings"]
    if posts:
        print("  Apply sent: " + json.dumps(posts[-1]["body"]))
    else:
        print("  Apply sent: nothing")
    if expect:
        ok = (expect == "held") == v.startswith("HELD")
        if not ok:
            print("EXPECTED %s, GOT %s" % (expect, v.split(":")[0]))
            return 4
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))