#!/usr/bin/env python3
"""dz UI harness: render dz/index.html in a real WebKit, one PNG plus machine
readable geometry and animation records per state.

    sh scripts/ui-verify/harness/shoot.sh HEAD  .agents/tmp/verify/harness/before
    sh scripts/ui-verify/harness/shoot.sh work  .agents/tmp/verify/harness/after

"work" is the generated dz/index.html: build it first (scripts/build-ui.sh runs
scripts/gen-index-html.py and re-checks) or this shoots the last build.

Its own build products - the 2x renderer and the run lock - go to the scratch
output root (.agents/tmp/verify by default, override with UI_VERIFY_OUT), never
into the checkout.

What it does, per state:
  1. points /api/state at that state's fixture and loads a fresh document,
  2. optionally drives the page (click, freeze) the way a person would,
  3. resizes the browser viewport to exactly 380 x content height,
  4. reads every named element's rect + computed style, writes the JSON,
  5. screenshots the viewport into <out>/<state>.png.

Determinism: states.json holds no clock, no path, no timestamp, and every float
is rounded; the same source renders the same JSON twice. animations.json keeps
the timing data, which by nature is not repeatable.
"""
import argparse
import fcntl
import hashlib
import json
import os
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import zlib
import threading
import time
import urllib.parse
import http.server

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import fixtures as FX  # noqa: E402

# Nothing this instrument builds or locks is source: both go to the scratch
# output root, so the checkout stays clean while a run is in flight.
OUT_ROOT = os.environ.get("UI_VERIFY_OUT") or os.path.join(
    os.path.abspath(os.path.join(HERE, "..", "..", "..")), ".agents", "tmp", "verify")
BUILD_DIR = os.path.join(OUT_ROOT, "harness")

STATE_SCHEMA = "dz-ui-harness/states/1"
ANIM_SCHEMA = "dz-ui-harness/animations/1"
VIEWPORT_WIDTH = 380           # dz/MenuUI.swift:159  fx.widthAnchor == 380
# The native height clamp lives in Swift, not in the page. Read it from the
# working tree so the number stays true if the native side changes; fall back to
# what HEAD ships (dz/MenuUI.swift:188, max(58, min(720, raw))) if it no longer
# matches, and say which one was used.
DEFAULT_FLOOR = 58
DEFAULT_CEILING = 720

JS_COLLECT = open(os.path.join(HERE, "js", "collect.js")).read()
JS_RECORD_FLIGHT = open(os.path.join(HERE, "js", "record-flight.js")).read()
JS_FREEZE = open(os.path.join(HERE, "js", "freeze.js")).read()
JS_INJECT = open(os.path.join(HERE, "js", "inject.js")).read()
# The state probes: one file per question, so the JS that answers "what does
# this control look like under the pointer" is readable on its own.
JS_READ_CONTROL = open(os.path.join(HERE, "js", "read-control.js")).read()
JS_SAMPLE_PRESS = open(os.path.join(HERE, "js", "sample-press.js")).read()
JS_READ_SCROLL = open(os.path.join(HERE, "js", "read-scroll.js")).read()
JS_SCROLL_TO_MAX = open(os.path.join(HERE, "js", "scroll-to-max.js")).read()
JS_FIELD_STATE = open(os.path.join(HERE, "js", "field-state.js")).read()
JS_SET_FIELD = open(os.path.join(HERE, "js", "set-field-value.js")).read()
JS_FIND_HAIRLINES = open(os.path.join(HERE, "js", "find-hairlines.js")).read()

# The 2x renderer: a WKWebView with pageZoom 2, built from scripts/ui-verify/harness/tools/wk2x.swift.
# WebDriver cannot set devicePixelRatio and this Mac has no Retina display, so
# this is the only way to rasterise the panel at two device pixels per CSS pixel.
WK2X_SOURCE = os.path.join(HERE, "tools", "wk2x.swift")
WK2X_TOOL = os.path.join(BUILD_DIR, "wk2x")
WK2X_DARK_BACKDROP = (28, 28, 28)  # Safari's own canvas: what the 1x PNGs compose over

JS_TIMED = """return JSON.stringify({
  height: (window.__DZREK ? window.__DZREK.height : []),
  perm: (window.__DZREK ? window.__DZREK.perm : []),
  about: (window.__DZREK ? window.__DZREK.about : []),
  bridgeInstalled: (window.__DZREK ? !!window.__DZREK.bridgeInstalled : false)
});"""


class HarnessError(RuntimeError):
    pass


def log(msg):
    print(msg, flush=True)


# --------------------------------------------------------------------------
# fixtures: what /api/state and /api/* answer
# --------------------------------------------------------------------------

class FixtureServer:
    def __init__(self, html):
        self.html = html
        self.state = {}
        self.requests = []
        # POST bodies, so a probe can see the payload the page actually sends
        # rather than guessing at what it would have sent.
        self.posts = []
        self._server = None
        self._thread = None
        self.port = 0

    def start(self):
        outer = self
        handler = make_handler(outer)
        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self._server.daemon_threads = True
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return self.port

    def stop(self):
        if self._server:
            self._server.shutdown()
            self._server.server_close()


def make_handler(fx):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _send(self, code, body, ctype="application/json"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            path = urllib.parse.urlsplit(self.path).path
            fx.requests.append(("GET", path))
            if path in ("/", "/index.html"):
                self._send(200, fx.html, "text/html; charset=utf-8")
            elif path == "/api/state":
                self._send(200, json.dumps(fx.state).encode("utf-8"))
            elif path == "/api/share":
                self._send(200, b'{"ok":true}')
            else:
                self._send(404, b'{"error":"not found"}')

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            path = urllib.parse.urlsplit(self.path).path
            fx.requests.append(("POST", path))
            text = raw.decode("utf-8", "replace")
            try:
                body = json.loads(text) if text else None
            except ValueError:
                body = text
            fx.posts.append({"path": path, "body": body})
            self._send(200, b'{"ok":true}')

        def log_message(self, *a):
            pass

    return Handler


# --------------------------------------------------------------------------
# safari
# --------------------------------------------------------------------------

def safari_pids():
    out = subprocess.run(["/usr/bin/pgrep", "-x", "Safari"],
                         capture_output=True, text=True).stdout
    return set(out.split())


class Safari:
    """One safaridriver process, one browsing session. Never share it."""

    def __init__(self):
        self.safari_before = safari_pids()
        self.safari_owned = set()
        self.proc = subprocess.Popen(
            ["/usr/bin/safaridriver", "--mcp"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self._n = 0
        self._rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                 "clientInfo": {"name": "dz-ui-harness", "version": "1"}})
        self.adopt_safari()
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0",
                                          "method": "notifications/initialized",
                                          "params": {}}) + "\n")
        self.proc.stdin.flush()

    def adopt_safari(self):
        """Remember only the Safari instances this run launched.

        A Safari the user opens while the harness is running must not be
        reaped at the end, so ownership is sampled at the points where
        safaridriver starts or navigates its own browser, not at close().
        """
        self.safari_owned |= safari_pids() - self.safari_before

    def _rpc(self, method, params, timeout=120):
        self._n += 1
        ident = self._n
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": ident,
                                          "method": method, "params": params}) + "\n")
        self.proc.stdin.flush()
        deadline = time.time() + timeout
        while time.time() < deadline:
            ready, _, _ = select.select([self.proc.stdout], [], [], 0.5)
            if not ready:
                continue
            line = self.proc.stdout.readline()
            if not line:
                raise HarnessError("safaridriver closed its output")
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if msg.get("id") == ident:
                return msg
        raise HarnessError("safaridriver timed out on %s" % method)

    def call(self, tool, **args):
        res = self._rpc("tools/call", {"name": tool, "arguments": args})
        if tool in ("create_tab", "new_session", "navigate_to_url"):
            self.adopt_safari()
        if "error" in res:
            raise HarnessError("%s failed: %s" % (tool, json.dumps(res["error"])))
        result = res.get("result") or {}
        text = "".join(b.get("text", "") for b in (result.get("content") or [])
                       if b.get("type") == "text")
        if result.get("isError"):
            raise HarnessError("%s: %s" % (tool, text.strip()))
        if result.get("structuredContent") is not None:
            return result["structuredContent"]
        return text

    def ev(self, expr, retries=1):
        """Evaluate a function body and decode what it returned."""
        last = None
        for attempt in range(retries + 1):
            try:
                text = self.call("evaluate_javascript", expression=expr)
                break
            except HarnessError as err:
                last = err
                if attempt < retries and "No active tab" in str(err):
                    time.sleep(0.4)
                    continue
                raise
        if not isinstance(text, str):
            return text
        try:
            value = json.loads(text)
        except ValueError:
            return text
        if isinstance(value, str):
            try:
                return json.loads(value)
            except ValueError:
                return value
        return value

    def close(self):
        try:
            self.proc.kill()
        except Exception:
            pass
        # Killing the driver leaves its Safari instance running; only the pids
        # this run adopted are ours to reap.
        for pid in self.safari_owned & safari_pids():
            try:
                os.kill(int(pid), signal.SIGTERM)
            except Exception:
                pass


# --------------------------------------------------------------------------
# source materialisation
# --------------------------------------------------------------------------

def repo_root():
    # scripts/ui-verify/harness -> the checkout
    return os.path.abspath(os.path.join(HERE, "..", "..", ".."))


def read_menu_ui(ref=None):
    """dz/MenuUI.swift as it will ship: that git ref's copy, or the working tree."""
    root = repo_root()
    if ref:
        out = subprocess.run(["git", "-C", root, "show", "%s:dz/MenuUI.swift" % ref],
                             capture_output=True, text=True)
        if out.returncode == 0:
            return out.stdout, "git show %s:dz/MenuUI.swift" % ref
        return None, "git show %s:dz/MenuUI.swift failed" % ref
    try:
        with open(os.path.join(root, "dz", "MenuUI.swift"), "r", encoding="utf-8") as fh:
            return fh.read(), "dz/MenuUI.swift (working tree)"
    except OSError:
        return None, "dz/MenuUI.swift unreadable"


def native_clamp(avail_height, ref=None):
    """How tall the popover would let the panel be, and where that came from.

    Reads the clamp out of dz/MenuUI.swift instead of hard-coding it, because it
    has already changed shape once:

        max(58, min(720, raw))                               (at 5309ac1)
        max(Self.minimumPanelHeight, min(screenBudget, raw))  (after D4), where
        screenBudget = max(320, screen.visibleFrame.height - 96)

    The visible frame is an AppKit fact a browser cannot see, so
    screen.availHeight stands in for it and the result is flagged approximate.
    Anything unrecognised comes back as None with the expression quoted, so a
    reader can see what the harness failed to model rather than get a guess.
    """
    text, origin = read_menu_ui(ref)
    if text is None:
        return {"floor": None, "ceiling": None, "source": origin, "approximate": True,
                "expression": None, "budget": None}

    def constant(name):
        if re.match(r"^-?\d", name):
            return float(name)
        tail = name.split(".")[-1]
        found = re.search(r"(?:static\s+)?(?:let|var)\s+" + re.escape(tail)
                          + r"\s*:\s*[\w.]+\s*=\s*(-?\d+(?:\.\d+)?)", text)
        return float(found.group(1)) if found else None

    def budget(name):
        body = re.search(r"var\s+" + re.escape(name.split(".")[-1])
                         + r"\s*:\s*[\w.]+\s*\{(.*?)\n    \}", text, re.S)
        if not body:
            return None
        block = body.group(1)
        formula = re.search(r"max\(\s*(\d+(?:\.\d+)?)\s*,\s*screen\.visibleFrame\.height"
                            r"\s*-\s*(\d+(?:\.\d+)?)\s*\)", block)
        fallback = re.search(r"return\s+(\d+(?:\.\d+)?)\s*\}", block)
        if not formula:
            literal = re.search(r"max\(\s*(\d+(?:\.\d+)?)\s*,\s*min\(\s*(\d+(?:\.\d+)?)",
                                block)
            if literal:
                return {"low": float(literal.group(1)), "high": float(literal.group(2)),
                        "formula": "literal"}
            return None
        low, offset = float(formula.group(1)), float(formula.group(2))
        detail = {"low": low, "offset": offset,
                  "formula": "max(%g, visibleFrame.height - %g)" % (low, offset),
                  "fallback": float(fallback.group(1)) if fallback else None}
        if avail_height:
            ceiling = max(low, float(avail_height) - offset)
        elif detail["fallback"] is not None:
            ceiling = detail["fallback"]
        else:
            ceiling = None
        detail["ceiling"] = ceiling
        detail["availHeightUsed"] = avail_height
        return detail

    match = re.search(r"max\(\s*((?:Self\.)?[\w.]+|-?\d+(?:\.\d+)?)\s*,"
                      r"\s*min\(\s*((?:Self\.)?[\w.]+|-?\d+(?:\.\d+)?)\s*,\s*raw\s*\)\s*\)",
                      text)
    if not match:
        return {"floor": None, "ceiling": None, "source": origin, "approximate": True,
                "expression": None, "budget": None,
                "note": "the clamp expression no longer has the max(.., min(.., raw)) shape"}

    floor_symbol, ceiling_symbol = match.group(1), match.group(2)
    floor = constant(floor_symbol)
    ceiling = constant(ceiling_symbol)
    detail = None
    approximate = False
    if ceiling is None:
        detail = budget(ceiling_symbol)
        if detail:
            ceiling = detail.get("ceiling")
            approximate = True
    return {
        "floor": floor,
        "ceiling": ceiling,
        "source": "%s: %s" % (origin, match.group(0)),
        "expression": match.group(0),
        "budget": detail,
        "approximate": approximate,
    }


# The baseline every visual claim is measured against. The board pinned it; if
# HEAD ever moves past it, pass the ref explicitly instead of trusting HEAD.
BASELINE_REF = "5309ac1"


def git(root, *args):
    return subprocess.run(["git", "-C", root] + list(args),
                          capture_output=True, text=True)


def materialise(mode, out_root):
    """HEAD = the page as committed; work = dz/index.html; any other value = a git ref."""
    root = repo_root()
    blob = "dz/index.html"
    looks_like_file = mode.startswith("/") or mode.lower().endswith(".html")
    if looks_like_file or (mode.lower() != "work" and os.path.isfile(os.path.join(root, mode))):
        path = mode if os.path.isabs(mode) else os.path.join(root, mode)
        if not os.path.isfile(path):
            raise HarnessError("no page at %s" % path)
        with open(path, "rb") as fh:
            raw = fh.read()
        try:
            rel = os.path.relpath(path, root)
        except ValueError:
            rel = path
        commit = git(root, "rev-parse", "HEAD").stdout.strip()
        label = "file:" + rel
        note = "page read from %s" % rel
        dirty = None
        path_key = rel
        native_ref = None
    elif mode.lower() == "work":
        path = os.path.join(root, blob)
        if not os.path.exists(path):
            raise HarnessError("no %s in the working tree" % blob)
        with open(path, "rb") as fh:
            raw = fh.read()
        commit = git(root, "rev-parse", "HEAD").stdout.strip()
        dirty = bool(git(root, "status", "--porcelain", "--", blob).stdout.strip())
        label, note = "work", "page from the working tree: dz/index.html"
        path_key = blob
        native_ref = None
    else:
        try:
            raw = subprocess.run(["git", "-C", root, "show", "%s:%s" % (mode, blob)],
                                 capture_output=True, check=True).stdout
        except subprocess.CalledProcessError as err:
            raise HarnessError("git show %s:%s failed: %s"
                               % (mode, blob, err.stderr.decode("utf-8", "replace").strip()))
        commit = git(root, "rev-parse", mode).stdout.strip()
        dirty = False
        label = "HEAD" if mode.upper() == "HEAD" else mode
        note = "page as committed: git show %s:%s" % (mode, blob)
        path_key = None
        native_ref = mode

    text = raw.decode("utf-8")
    marker = "</head>"
    if text.count(marker) != 1:
        raise HarnessError("%s has %d </head> markers, expected 1" % (blob, text.count(marker)))
    injected = text.replace(marker, "<script>" + JS_INJECT + "</script>" + marker, 1)

    slug = re.sub(r"[^a-z0-9._-]+", "_", mode.lower())
    src_dir = os.path.join(out_root, "src", slug)
    os.makedirs(src_dir, exist_ok=True)
    served = os.path.join(src_dir, "index.html")
    with open(served, "w", encoding="utf-8") as fh:
        fh.write(injected)

    meta = {
        "mode": label,
        "path": path_key,
        "blob": blob,
        "commit": commit,
        "sourceBytes": len(raw),
        "sourceSha256": hashlib.sha256(raw).hexdigest(),
        "servedBytes": len(injected.encode("utf-8")),
        "workingTreeDirty": dirty,
        "baselineRef": BASELINE_REF,
        "onBaseline": (commit.startswith(BASELINE_REF)
                       if path_key is None else None),
        "nativeRef": native_ref,
        "note": note,
    }
    return injected.encode("utf-8"), meta


# --------------------------------------------------------------------------
# one state
# --------------------------------------------------------------------------

def diagnose(drv):
    """What the page did instead of rendering. A broken candidate is a finding,
    not a harness failure, so say what broke."""
    lines = []
    try:
        info = drv.ev("return JSON.stringify({"
                      "ready: document.readyState,"
                      " body: document.body ? document.body.innerHTML.length : -1,"
                      " app: !!document.querySelector('.app'),"
                      " perms: !!document.getElementById('perms'),"
                      " boot: !!window.__DZREK,"
                      " bridge: window.__DZREK ? !!window.__DZREK.bridgeInstalled : null,"
                      " heights: window.__DZREK ? window.__DZREK.height.length : null,"
                      " errors: window.__DZREK ? window.__DZREK.errors : null,"
                      " unhandled: window.__DZREK ? window.__DZREK.unhandled : null})")
        lines.append("page state: " + json.dumps(info))
    except HarnessError as err:
        lines.append("page state unreadable: %s" % err)
    try:
        console = drv.call("browser_console_messages")
        text = console if isinstance(console, str) else json.dumps(console)
        if text.strip():
            lines.append("console: " + text.strip()[:1500])
    except HarnessError as err:
        lines.append("console unreadable: %s" % err)
    return "\n  ".join(lines)


def wait_boot(drv, timeout=20.0):
    expr = "return !!(window.__DZREK && window.__DZREK.height.length > 0)"
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if drv.ev(expr):
                return
        except HarnessError:
            pass
        time.sleep(0.05)
    raise HarnessError("page never finished its first render (no dzHeight postMessage)\n  "
                       + diagnose(drv))


def wait_for(drv, expr, what, timeout=15.0):
    deadline = time.time() + timeout
    last_error = None
    while time.time() < deadline:
        try:
            if drv.ev(expr):
                return
        except HarnessError as err:
            last_error = err
        time.sleep(0.05)
    raise HarnessError("timed out waiting for %s%s"
                       % (what, (": %s" % last_error) if last_error else ""))


def frames(drv, count=3):
    drv.ev("return new Promise(r => { let n = %d; const step = () => { n -= 1;"
           " if (n <= 0) r(1); else requestAnimationFrame(step); };"
           " requestAnimationFrame(step); })" % count)


# --------------------------------------------------------------------------
# driving a page the way a person does
#
# The first sixteen states are read at rest. These helpers add the states that
# only exist under an input device: a pointer over a control, a key press, a
# typed value, a button held down. They use the WebDriver input actions rather
# than dispatching events from script, because a synthetic Event does not set
# :hover and cannot press anything.
# --------------------------------------------------------------------------

INPUT_STYLE_KEYS = ("background-color", "background-image", "color", "opacity", "box-shadow",
                    "outline-style", "outline-width", "outline-color", "outline-offset",
                    "border-top-color", "border-top-width", "border-bottom-color")


def style_diff(before, after):
    """Which of the properties a probe reads actually moved."""
    return [k for k in INPUT_STYLE_KEYS if (before or {}).get(k) != (after or {}).get(k)]


def page_interactions(drv, *items):
    return drv.call("page_interactions", interactions=list(items))


def hover_at(drv, x, y, purpose="hover"):
    return page_interactions(drv, {"purpose": purpose, "type": "hover",
                                   "point": {"x": x, "y": y}})


def click_at(drv, x, y, purpose="click"):
    return page_interactions(drv, {"purpose": purpose, "type": "click",
                                   "point": {"x": x, "y": y}})


def park_pointer(drv):
    """Leave the pointer on the page's own padding, off every control.

    The pointer stays where the last action left it, so a state is only clean if
    it is parked: otherwise the next document renders with whatever the previous
    one was hovering, and the PNG depends on the order the states ran in.
    """
    hover_at(drv, 1, 1, "park the pointer on the page padding, off every control")
    time.sleep(0.08)


def centre_of(entry):
    r = entry["rect"]
    return round(r["x"] + r["w"] / 2.0, 2), round(r["y"] + r["h"] / 2.0, 2)


def settle_transitions(drv, timeout=3.0):
    """Wait for the page's transitions to finish.

    Reading :hover straight after the pointer lands reads a colour mid-fade,
    which is not the value the design has - it is one frame of getting there.
    """
    try:
        wait_for(drv, "return document.getAnimations()"
                      ".filter(a => a.playState === 'running').length === 0",
                 "the transitions to finish", timeout)
    except HarnessError:
        pass
    time.sleep(0.06)


def read_control(drv, selector):
    return drv.ev("window.__DZSEL = %s;\n%s" % (json.dumps(selector), JS_READ_CONTROL))


def read_field(drv, key):
    return drv.ev("window.__DZKEY = %s;\n%s" % (json.dumps(key), JS_FIELD_STATE))


def fit(drv, chrome):
    """Size the viewport to the page and return its height. Used before a drive
    reads coordinates, so a hover lands where the control actually is."""
    first = drv.ev(JS_COLLECT)
    height = int(first["appHeightCeil"]) or 1
    drv.call("set_viewport_size", width=VIEWPORT_WIDTH, height=height + chrome)
    time.sleep(0.18)
    second = drv.ev(JS_COLLECT)
    if int(second["appHeightCeil"]) != height:
        height = int(second["appHeightCeil"]) or 1
        drv.call("set_viewport_size", width=VIEWPORT_WIDTH, height=height + chrome)
        time.sleep(0.18)
    return height


def editable_uids(drv, panel_selector):
    """The input nodes the page exposes, in document order.

    The WebDriver typing action needs a node UID from get_page_content, and there
    is no way to ask for "the number input of the Bitrate row": the tree gives
    the inputs in document order and nothing else identifies them. So the count
    the page itself reports in the visible panel is checked against the list
    parsed out of the tree, and a mismatch downgrades the drive to a simulated
    input event instead of typing into the wrong field.
    """
    res = drv.call("get_page_content", format="textTree", nodeIds="editable")
    # The driver answers with the tree, with a JSON envelope around the tree, or
    # with a path when the tree is big. All three mean the same thing; reading
    # only one of them silently reduces every tree to its first input line, which
    # is how the first version of this drive fell back to a simulated input event
    # without ever saying so.
    def tree_text(value):
        if isinstance(value, dict):
            return value.get("content") or value.get("text") or ""
        if not isinstance(value, str):
            return str(value)
        text = value
        try:
            envelope = json.loads(text)
        except ValueError:
            envelope = None
        if isinstance(envelope, dict) and isinstance(envelope.get("content"), str):
            text = envelope["content"]
        if "input" not in text and os.path.isfile(text):
            with open(text, "r", encoding="utf-8") as fh:
                text = fh.read()
            try:
                envelope = json.loads(text)
                if isinstance(envelope, dict) and isinstance(envelope.get("content"), str):
                    text = envelope["content"]
            except ValueError:
                pass
        return text

    text = tree_text(res)
    found = {"all": [], "ranges": [], "numbers": [], "text": []}
    for line in (text or "").split("\n"):
        if "input" not in line or "uid=" not in line:
            continue
        m = re.search(r"uid=(\d+)", line)
        if not m:
            continue
        # The uid is a counter that depends on how many nodes the driver has
        # minted, so it is used to drive and never written to the record.
        item = {"uid": "uid=" + m.group(1)}
        found["all"].append(item)
        if "range" in line:
            found["ranges"].append(item)
        elif "number" in line:
            found["numbers"].append(item)
        else:
            found["text"].append(item)
    dom = drv.ev("return JSON.stringify({"
                 " all: document.querySelectorAll(%s + ' input').length,"
                 " ranges: document.querySelectorAll(%s + ' input[type=range]').length,"
                 " numbers: document.querySelectorAll(%s + ' input[type=number]').length,"
                 " text: document.querySelectorAll(%s + ' input:not([type=range]):not([type=number])').length"
                 "})" % tuple([json.dumps(panel_selector)] * 4))
    found["dom"] = dom
    found["counts"] = {k: len(found[k]) for k in ("all", "ranges", "numbers", "text")}
    found["agree"] = {k: (len(found[k]) == int(dom.get(k, -1)))
                      for k in ("all", "ranges", "numbers", "text")}
    return found


def type_into(drv, uid, value):
    page_interactions(drv, {"purpose": "type %r into %s" % (value, uid), "type": "type",
                            "node": uid, "value": value, "replaceAll": True})


def set_field_value(drv, selector, value):
    """The fallback: set the value and fire the one event the page listens for.
    Recorded as a fallback, never as a keystroke."""
    drv.ev("const e = document.querySelector(%s); if (!e) return 0;"
           " e.value = %s; e.dispatchEvent(new Event('input', {bubbles: true})); return 1"
           % (json.dumps(selector), json.dumps(value)))


def wait_for_post(fx, path, timeout=6.0):
    """The payload a button's handler actually put on the wire."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        for post in fx.posts:
            if post.get("path") == path:
                return post
        time.sleep(0.05)
    return None


def focus_reachability(drv):
    """Whether this window can hold keyboard focus at all.

    Measured once per run, because the answer is a fact about the automation
    window rather than about any one control: it decides whether :focus and
    :focus-visible can match, and a probe that quietly reported "no change" per
    control would be hiding an environment limit behind a page finding.
    """
    facts = {"steps": []}
    try:
        first = page_interactions(drv, {"purpose": "click the panel, the way a person would",
                                        "type": "click", "point": {"x": 190, "y": 30}})
        facts["steps"].append({"did": "a real click on the panel"})
    except HarnessError as err:
        facts["steps"].append({"did": "a real click on the panel", "error": str(err)})
    time.sleep(0.15)
    facts["documentHasFocusAfterClick"] = bool(drv.ev("return document.hasFocus()"))
    facts["visibility"] = drv.ev("return document.visibilityState")
    facts["tabWalk"] = []
    for index in range(4):
        try:
            page_interactions(drv, {"purpose": "press Tab, the way a keyboard does",
                                    "type": "keyPress", "value": "Tab"})
        except HarnessError as err:
            facts["tabWalk"].append({"error": str(err)})
            break
        time.sleep(0.15)
        facts["tabWalk"].append(drv.ev(
            "const a = document.activeElement;"
            " return JSON.stringify({tag: a ? a.tagName.toLowerCase() : null,"
            " label: a ? (a.textContent || '').trim().slice(0, 24) : null,"
            " focus: a && a.matches ? a.matches(':focus') : null,"
            " focusVisible: a && a.matches ? a.matches(':focus-visible') : null})"))
    drv.ev("const e = document.querySelector('#actions button'); if (e) e.focus(); return 1")
    time.sleep(0.1)
    facts["programmaticFocus"] = drv.ev(
        "const e = document.querySelector('#actions button');"
        " return JSON.stringify({focus: e ? e.matches(':focus') : null,"
        " focusVisible: e ? e.matches(':focus-visible') : null,"
        " outline: e ? getComputedStyle(e).outlineStyle : null,"
        " documentHasFocus: document.hasFocus()})")
    facts["reachable"] = bool((facts.get("programmaticFocus") or {}).get("focusVisible"))
    facts["why"] = (None if facts["reachable"] else
                    "the page never holds document focus in this automation window: it reports "
                    "document.hasFocus() false before and after a real click and after real key "
                    "presses, so :focus and :focus-visible cannot match even though "
                    "document.activeElement is set. Safari's Tab order also skips buttons unless "
                    "Keyboard Navigation is on in System Settings; both are measured above.")
    return facts


def focus_attempt(drv, selector, resting_styles, facts=None):
    """Put keyboard focus on a control and say what actually matched.

    :focus-visible depends on how the focus arrived, so both routes are tried: a
    programmatic focus, and a real key event followed by one. Whether either
    matched is recorded rather than assumed - and the reason it can fail here is
    recorded too, because an automation window never holds focus.
    """
    attempts = []
    try:
        drv.ev("const e = document.querySelector(%s); if (!e) return 0;"
               " e.focus(); return 1" % json.dumps(selector))
    except HarnessError as err:
        attempts.append({"how": "el.focus()", "error": str(err)})
    settle_transitions(drv, 1.5)
    got = read_control(drv, selector)
    attempts.append({"how": "el.focus(), a programmatic focus on the control",
                     "matched": got.get("matched"), "styles": got.get("styles"),
                     "documentFocused": got.get("documentFocused"),
                     "activeElement": got.get("label")})
    captured = bool((got.get("matched") or {}).get("focusVisible"))
    styles = got.get("styles") or {}
    return {
        "captured": captured,
        "matched": got.get("matched"),
        "styles": styles,
        "changed": style_diff(resting_styles, styles),
        "attempts": attempts,
        "documentFocused": got.get("documentFocused"),
        "why": (None if captured else ((facts or {}).get("why") or
                "no keyboard focus could be established in this window; see "
                "harness.focusReachability in states.json, measured once per run")),
        "seeAlso": "harness.focusReachability",
    }


def press_capture(drv, selector, resting_styles):
    """Press the control with a real click and read it while the button is down.

    :active exists only between mousedown and mouseup, which is shorter than a
    screenshot's round trip. The sampler installed in the page reads the computed
    style inside the event handler, so the number is the style of the press that
    happened, not of the frame after it.
    """
    installed = drv.ev("window.__DZSEL = %s;\n%s" % (json.dumps(selector), JS_SAMPLE_PRESS))
    entry = read_control(drv, selector)
    if not entry.get("present"):
        return {"captured": False, "why": "the control is not in the document"}
    x, y = centre_of(entry)
    click_at(drv, x, y, "press %s" % selector)
    time.sleep(0.25)
    record = drv.ev("return JSON.stringify(window.__DZPRESS)")
    samples = (record or {}).get("samples") or []
    active = [s for s in samples if (s.get("matched") or {}).get("active")]
    first = active[0] if active else None
    return {
        "captured": bool(first),
        "how": "page_interactions click at the control's centre; computed style read "
               "synchronously inside pointerdown/mousedown",
        "when": first.get("when") if first else None,
        "matched": first.get("matched") if first else None,
        "styles": first.get("styles") if first else None,
        "changed": style_diff(resting_styles, first.get("styles") if first else {}),
        # Only the event samples: the frames after the click are however many
        # the run happened to get, and a record whose length depends on timing
        # is not a record.
        "samples": [{"when": s.get("when"),
                     "active": (s.get("matched") or {}).get("active")}
                    for s in samples if str(s.get("when", "")).startswith("event:")],
        "errors": (record or {}).get("errors") or [],
    }


def drive_inputs(drv, st, fresh, fx, rec, focus_facts=None):
    """The input states: one control at a time, in its own fresh document.

    A press is destructive - it runs the control's own handler, which can stop
    a session or stop a lease - so each control gets a document of its own and the
    order of measurement inside it is: at rest, hovered, parked, focused,
    pressed. The side effect of the press is recorded, so a reader can see what
    the click did rather than having to trust that it did nothing.
    """
    controls = {}
    for ctl in st.get("inputs", []):
        selector = ctl["selector"]
        fresh("input-" + re.sub(r"[^a-z0-9]+", "-", ctl["id"].lower()))
        resting = read_control(drv, selector)
        entry = {
            "selector": selector,
            "role": ctl.get("role"),
            "control": bool(ctl.get("control")),
            "present": bool(resting.get("present")),
        }
        if not resting.get("present"):
            controls[ctl["id"]] = entry
            continue
        entry["tag"] = resting.get("tag")
        entry["label"] = resting.get("label")
        entry["disabled"] = resting.get("disabled")
        entry["rect"] = resting.get("rect")
        entry["resting"] = {"matched": resting.get("matched"), "styles": resting.get("styles"),
                            "documentFocused": resting.get("documentFocused")}
        x, y = centre_of(resting)
        hover_at(drv, x, y, "hover %s" % ctl["id"])
        settle_transitions(drv)
        hovered = read_control(drv, selector)
        entry["hover"] = {
            "how": "a real pointer move onto the control's centre, then read once the "
                   "transition has finished",
            "matched": hovered.get("matched"),
            "styles": hovered.get("styles"),
            "changed": style_diff(resting.get("styles"), hovered.get("styles")),
            "changedAny": bool(style_diff(resting.get("styles"), hovered.get("styles"))),
        }
        park_pointer(drv)
        settle_transitions(drv)
        parked = read_control(drv, selector)
        entry["afterPark"] = {"matched": parked.get("matched"), "styles": parked.get("styles"),
                              "changedFromResting": style_diff(resting.get("styles"),
                                                               parked.get("styles"))}
        entry["focus"] = focus_attempt(drv, selector, resting.get("styles"), focus_facts)
        fx.requests.clear()
        fx.posts.clear()
        entry["active"] = press_capture(drv, selector, resting.get("styles"))
        entry["active"]["sideEffects"] = ["%s %s" % (m, p) for (m, p) in fx.requests]
        park_pointer(drv)
        controls[ctl["id"]] = entry
    rec["inputs"] = {
        "purpose": "the computed style of a control at rest, under the pointer, with "
                   "keyboard focus and while pressed - driven with real pointer and key "
                   "input, never by writing inline styles",
        "controls": controls,
    }


def drive_typed(drv, st, fresh, fx, rec):
    """D3: type a value above the slider's max and see what the page does."""
    spec = st["typed"]
    key = spec["field"]
    value = spec["value"]
    # the state, but not the typing the main capture already did: this drive wants
    # the page before and after the keystrokes.
    fresh("typed", kinds=())
    before = read_field(drv, key)
    typed = type_field(drv, key, value)
    settle_transitions(drv)
    after = read_field(drv, key)
    fx.posts.clear()
    drv.ev("const b = [...document.querySelectorAll('#panel-main button')]"
           ".find(b => b.textContent.trim() === 'Apply'); if (!b) return 0; b.click(); return 1")
    post = wait_for_post(fx, "/api/settings", 6.0)
    wire = None
    if post and isinstance(post.get("body"), dict):
        wire = post["body"].get(key)
    rec["typed"] = {
        "field": key,
        "typed": value,
        "controlFound": bool((before.get("number") or {}).get("present")),
        "foundBy": before.get("foundBy"),
        "rowLabel": before.get("rowLabel"),
        "why": spec.get("why"),
        "how": typed,
        "editableNodes": typed.get("counts"),
        "uidAgreement": typed.get("agreement"),
        "before": before,
        "after": after,
        "apply": {
            "how": "the Apply button's own handler was clicked, and the fixture server "
                   "recorded the body it posted",
            "posted": bool(post),
            "path": post.get("path") if post else None,
            "body": post.get("body") if post else None,
            "wireValue": wire,
            "wireMegabits": (round(wire / 1000000.0, 3) if isinstance(wire, (int, float))
                             else None),
        },
    }


def drive_editor(drv, st, fresh, rec):
    """D7, editor half: the primary action's disabled state at 0, 1 and 2 fields."""
    spec = st["editor"]
    box = spec["box"]
    button = spec["button"]
    # the state's own actions open the editor, so the drive sees the same page
    # the picture shows.
    fresh("editor", kinds=("clickText",))
    uids = editable_uids(drv, box)
    fill = spec.get("fill") or []
    phases = []
    inputs_sel = json.dumps(box) + " + ' input'"

    def read_phase(filled):
        got = read_control(drv, button)
        values = drv.ev("return JSON.stringify([...document.querySelectorAll(%s)]"
                        ".map(e => e.value))" % inputs_sel)
        return {
            "filled": filled,
            "values": values,
            "disabled": got.get("disabled"),
            "label": got.get("label"),
            "matched": got.get("matched"),
            "styles": got.get("styles"),
        }

    phases.append(read_phase(0))
    for index, value in enumerate(fill):
        how = None
        if uids["agree"].get("text") and len(uids["text"]) > index:
            try:
                type_into(drv, uids["text"][index]["uid"], value)
                how = "page_interactions type: real keystrokes into editor input %d" % (index + 1)
            except HarnessError:
                how = None
        if how is None:
            set_field_value(drv, "%s input:nth-of-type(%d)" % (box, index + 1), value)
            how = "value + one input event (fallback: no typeable node)"
        time.sleep(0.15)
        phases.append(read_phase(index + 1))
        phases[-1]["how"] = how
    rec["editor"] = {
        "how": spec.get("how"),
        "box": box,
        "button": button,
        "editableNodes": uids.get("counts"),
        "uidAgreement": uids.get("agree"),
        "phases": phases,
        "enabledWith": [p["filled"] for p in phases if p["disabled"] is False],
        "disabledWith": [p["filled"] for p in phases if p["disabled"] is True],
    }


def drive_confirm(drv, st, fresh, rec):
    """D7, confirm half: which of Delete and Cancel carries the stronger fill."""
    spec = st["confirm"]
    # the state's own actions click the ×, so the row is already asking.
    fresh("confirm", kinds=("clickText",))
    rows = drv.ev("return document.querySelectorAll(%s + '.confirming').length"
                  % json.dumps(spec["row"]))

    def button_named(name):
        sel = "%s.confirming button" % spec["row"]
        entry = read_control(drv, sel)
        # buttons are siblings; find the one whose label is the one asked for
        got = drv.ev("const row = document.querySelector(%s + '.confirming');"
                     " if (!row) return null;"
                     " const b = [...row.querySelectorAll('button')]"
                     ".find(b => b.textContent.trim() === %s);"
                     " if (!b) return null;"
                     " const cs = getComputedStyle(b); const r = b.getBoundingClientRect();"
                     " const styles = {};"
                     " for (const p of ['background-color','background-image','color','opacity',"
                     "'box-shadow','outline-style','outline-width','border-top-color',"
                     "'border-top-width','border-bottom-color']) styles[p] = cs.getPropertyValue(p);"
                     " return JSON.stringify({label: b.textContent.trim(), disabled: b.disabled,"
                     " styles: styles, rect: {x: Math.round(r.left*100)/100,"
                     " y: Math.round(r.top*100)/100, w: Math.round(r.width*100)/100,"
                     " h: Math.round(r.height*100)/100}});"
                     % (json.dumps(spec["row"]), json.dumps(name)))
        return got

    delete = button_named(spec.get("deleteText", "Delete"))
    cancel = button_named(spec.get("cancelText", "Cancel"))
    rec["confirmDelete"] = {
        "how": spec.get("how"),
        "row": spec["row"],
        "confirmingRows": rows,
        "delete": delete,
        "cancel": cancel,
        "fill": {"delete": alpha_of((delete or {}).get("styles", {}).get("background-color")),
                 "cancel": alpha_of((cancel or {}).get("styles", {}).get("background-color"))},
    }
    fills = rec["confirmDelete"]["fill"]
    if fills["delete"] is None or fills["cancel"] is None:
        rec["confirmDelete"]["strongerBackground"] = None
    elif fills["delete"] > fills["cancel"]:
        rec["confirmDelete"]["strongerBackground"] = "delete"
    elif fills["cancel"] > fills["delete"]:
        rec["confirmDelete"]["strongerBackground"] = "cancel"
    else:
        rec["confirmDelete"]["strongerBackground"] = "equal"


def alpha_of(color):
    """How solid a background is, from the computed colour.

    Both spellings WebKit uses are understood - rgba(0, 0, 0, 0) and
    color(srgb 1 1 1 / 0.08) - because the page is read through whichever one
    the engine picks and a probe that only understood one would silently call
    every background transparent.
    """
    if not color:
        return None
    text = color.strip()
    m = re.match(r"rgba?\(([^)]*)\)", text)
    if m:
        parts = [p.strip() for p in m.group(1).replace("/", " ").split(",")]
        if len(parts) >= 4:
            try:
                return round(float(parts[3]), 4)
            except ValueError:
                return None
        return 1.0
    m = re.match(r"color\(srgb\s+([^\s]+)\s+([^\s]+)\s+([^\s)]+)\s*(?:/\s*([0-9.]+))?\)", text)
    if m:
        return round(float(m.group(4)), 4) if m.group(4) else 1.0
    return None


def measure_scroll(drv, window_height, rec):
    """D4: is there more page than window, and can a person get to it?"""
    facts = drv.ev(JS_READ_SCROLL)
    reached = drv.ev(JS_SCROLL_TO_MAX)
    overflow = facts.get("overflowY") or {}
    content = facts["document"]["scrollHeight"]
    client = facts["document"]["clientHeight"]
    more = content > client + 1
    # Which overflow actually decides: CSS propagates the root's, and only
    # falls back to the body's when the root's is visible. A body-only scroll
    # box is a real answer, but it also stops documentElement.scrollHeight from
    # being the content height, so the number above would already have said so.
    effective = overflow.get("html")
    propagated_from = "html"
    if effective == "visible":
        effective = overflow.get("body")
        propagated_from = "body"
    user_scrollable = bool(more) and effective not in ("hidden", "clip")
    hidden = max(0, content - client)
    verdict = "fits" if not more else ("scrolls" if user_scrollable else "clipped")
    rec["scroll"] = {
        "window": {"width": VIEWPORT_WIDTH, "height": window_height},
        "document": facts["document"],
        "overflowY": overflow,
        "effectiveOverflowY": {"value": effective, "from": propagated_from,
                               "why": "the root's overflow propagates to the viewport; the "
                                      "body's only does so when the root's is visible"},
        "moreThanAWindow": more,
        "userScrollable": user_scrollable,
        "hiddenPx": hidden,
        "hiddenShare": round(hidden / float(content), 3) if content else 0,
        "lastElement": facts.get("lastElement"),
        "afterScrollingToTheEnd": {
            "how": "document.scrollingElement.scrollTop = scrollHeight, then read the last "
                   "element. Programmatic: it moves even when overflow is hidden, so this "
                   "is where the bottom of the page is, not whether a person can reach it",
            "reached": reached,
        },
        "verdict": verdict,
    }


def decode_png_rows(path, max_row):
    """Rows 0..max_row of a PNG, and its size.

    Only what a hairline needs: one column near the top of the page, so the
    decoder stops as soon as it has the rows in question.
    """
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise HarnessError("%s is not a PNG" % path)
    pos = 8
    width = height = depth = color = interlace = None
    idat = bytearray()
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        kind = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            width, height, depth, color, _c, _f, interlace = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
    if depth != 8 or interlace != 0:
        raise HarnessError("%s: only 8-bit non-interlaced PNGs" % path)
    channels = {0: 1, 2: 3, 4: 2, 6: 4}[color]
    raw = zlib.decompress(bytes(idat))
    stride = width * channels
    out = bytearray(height * stride)
    prev = bytearray(stride)
    p = 0
    last = min(int(max_row), height - 1)
    for row in range(last + 1):
        ftype = raw[p]
        p += 1
        line = bytearray(raw[p:p + stride])
        p += stride
        if ftype == 1:
            for i in range(channels, stride):
                line[i] = (line[i] + line[i - channels]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = line[i - channels] if i >= channels else 0
                b = prev[i]
                c = prev[i - channels] if i >= channels else 0
                q = a + b - c
                pa, pb, pc = abs(q - a), abs(q - b), abs(q - c)
                pred = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pred) & 0xFF
        elif ftype != 0:
            raise HarnessError("%s: bad filter %d" % (path, ftype))
        out[row * stride:(row + 1) * stride] = line
        prev = line
    return {"w": width, "h": height, "channels": channels, "stride": stride,
            "pixels": out, "rows": last + 1}


def measure_hairlines_at(png_path, found, scale):
    """What the stylesheet asked a border to be, and what the pixels are.

    A half-pixel border cannot be drawn as itself: the engine rounds it to whole
    device pixels. At 1x that means a 0.5 CSS px line is painted one whole CSS px
    thick - twice what the stylesheet asked for - while at 2x the same border is
    one device pixel and stays 0.5 CSS px. The computed style already hides this
    (it reports 1px at 1x), so the claim comes from the rule and the answer comes
    from the PNG.
    """
    items = (found or {}).get("items") or []
    if not items:
        return {"scale": scale, "devicePixelsPerCss": scale, "items": [],
                "notMeasured": (found or {}).get("skipped") or [],
                "note": "no half-pixel border in this state sits on a flat backdrop"}
    max_row = max(int(round(it["cssTop"] * scale)) for it in items) + 8
    try:
        img = decode_png_rows(png_path, max_row)
    except HarnessError as err:
        return {"error": str(err)}
    ch, stride, px = img["channels"], img["stride"], img["pixels"]

    def pixel(x, y):
        i = y * stride + x * ch
        return tuple(px[i:i + min(ch, 4)])

    out = []
    for it in items:
        declared = it.get("declaredPx") or 0.5
        dev_y = int(round(it["cssTop"] * scale))
        x = int(round((it.get("cssLeft") or 0) + (it.get("cssWidth") or 0) / 2.0))
        x = max(0, min(img["w"] - 1, x))
        if dev_y < 4 or dev_y + 4 >= img["h"]:
            continue
        # Two backdrops, not one: the row above the edge and the row inside it.
        # A border can sit between two different backgrounds (a hairline on the
        # page, a box edge on the panel fill), and a single reference taken four
        # rows up would be the layer above the box rather than the box.
        outside = pixel(x, max(0, dev_y - 3))
        inside = pixel(x, min(img["h"] - 1, dev_y + 3))
        run = [(y, pixel(x, y)) for y in range(dev_y - 2, dev_y + 3)
               if pixel(x, y)[:3] != outside[:3] and pixel(x, y)[:3] != inside[:3]]
        rows = len(run)
        peak = None
        if run:
            peak = max(run, key=lambda r: sum(abs(r[1][k] - outside[k]) for k in range(3)))
        rendered = round(rows / float(scale), 3)
        out.append({
            "selector": it.get("selector"),
            "cls": it.get("cls") or it.get("tag"),
            "declaredCss": declared,
            "computedBorderTop": it.get("computedBorderTop"),
            "cssTop": it.get("cssTop"),
            "deviceRow": run[0][0] if run else None,
            "deviceRows": rows,
            "renderedCssThickness": rendered,
            "peak": list(peak[1]) if peak else None,
            "backdropAbove": list(outside),
            "backdropInside": list(inside),
            "verdict": ("missing" if rows == 0 else
                        "exact" if abs(rendered - declared) < 0.01 else
                        "thicker" if rendered > declared else "thinner"),
        })
    thicker = [i for i in out if i["verdict"] == "thicker"]
    return {
        "scale": scale,
        "devicePixelsPerCss": scale,
        "how": ("the half-pixel rules are read from the stylesheet (the computed width is already "
                "rounded to 1px at 1x), then the PNG is decoded at each border's own position: a "
                "hairline is the run of rows that differ from the flat backdrop above it"),
        "items": out,
        "notMeasured": (found or {}).get("skipped") or [],
        "thickerThanAsked": thicker[0] if thicker else None,
    }


def measure_hairlines(drv, png_path, scale):
    try:
        found = drv.ev(JS_FIND_HAIRLINES)
    except HarnessError as err:
        return {"error": str(err)}
    return measure_hairlines_at(png_path, found, scale)


def probes_for(state):
    """What this state can prove or disprove, and what the page actually did.

    A probe is a claim, a measurement and a comparison - not an opinion. Each one
    below is written so that the page as committed fails it, so the run is a
    gate: a FAIL is a decision the rewrite has not met yet, and the same probe
    turning PASS is the only evidence that it has.
    """
    probes = []
    controls = ((state.get("inputs") or {}).get("controls")) or {}

    def probe(pid, decision, claim, observed, ok, note):
        # ok is True, False, or None for "the measurement could not be taken".
        # A probe that cannot find its control must not read as a page failure:
        # that is how a gate starts crying wolf and stops being read.
        verdict = "UNMEASURED" if ok is None else ("PASS" if ok else "FAIL")
        probes.append({"id": pid, "decision": decision, "claim": claim,
                       "observed": observed, "verdict": verdict, "note": note})

    def hover_probe(pid, decision, claim, ctl_id, note):
        ctl = controls.get(ctl_id)
        if not ctl or not ctl.get("present"):
            return
        hov = ctl.get("hover") or {}
        matched = bool((hov.get("matched") or {}).get("hover"))
        changed = hov.get("changed") or []
        probe(pid, decision, claim,
              {"control": ctl.get("selector"),
               "pointerOverIt": matched,
               "restingBackground": (ctl.get("resting") or {}).get("styles", {})
                                    .get("background-color"),
               "hoveredBackground": (hov.get("styles") or {}).get("background-color"),
               "propertiesChanged": changed},
              bool(matched) and bool(changed), note)

    hover_probe("D8.action-hover", "D8",
                "a head action button gains the same quiet hover as everything else", "actionButton",
                "the pointer has to be over it and something has to change")
    hover_probe("D8.quit-hover", "D8", "Quit gains the same quiet hover as everything else",
                "quit", "the pointer has to be over it and something has to change")
    hover_probe("D8.selected-display-hover", "D8",
                "the selected display row gains a hover like the row under it",
                "displaySelected",
                "a rule with equal specificity later in the sheet beats the hover, and this "
                "is what that looks like from outside")
    hover_probe("CTRL.display-hover", None,
                "control: the unselected display row's hover rule works, so a null result "
                "next to it is a finding and not a broken pointer", "displayUnselected",
                "this one is expected to pass today; if it fails, the probe is broken, not "
                "the page")
    hover_probe("CTRL.copyable-hover", None,
                "control: a copyable value's hover rule works", "copyable",
                "same purpose: proves the pointer really landed")

    press = controls.get("smallButton")
    if press and press.get("present"):
        active = press.get("active") or {}
        captured = bool(active.get("captured"))
        changed = active.get("changed") or []
        probe("CTRL.small-press", None,
              "control: a button can be photographed while it is held down", 
              {"control": press.get("selector"),
               "activeCaptured": captured, "at": active.get("when"),
               "propertiesChanged": changed,
               "samples": active.get("samples")},
              captured and bool(changed),
              "without this the :active column would be a promise; this is the proof that "
              "the press sampler reads a real press")

    typed = state.get("typed")
    if typed:
        after = typed.get("after") or {}
        slider = after.get("slider") or {}
        number = after.get("number") or {}
        wire = (typed.get("apply") or {}).get("wireMegabits")
        want = typed.get("typed")
        found = bool(typed.get("controlFound"))
        probe("D3.control-found", "D3",
              "the Bitrate row has a slider and a number input to type into",
              {"foundBy": typed.get("foundBy"), "rowLabel": typed.get("rowLabel"),
               "slider": slider, "number": number},
              found,
              "the drive locates the pair by the row's own label; if this fails, the three "
              "D3 probes below are unmeasured rather than failed")
        try:
            grew = float(slider.get("max") or 0) >= float(want)
        except (TypeError, ValueError):
            grew = False
        shown = str(slider.get("value")) == str(want)
        wire_agrees = (wire is not None and str(slider.get("value")) not in (None, "None")
                       and abs(float(wire) - float(slider.get("value"))) < 0.001)
        if not found:
            grew = shown = wire_agrees = None
        probe("D3.slider-max-grows", "D3",
              "a value typed above the slider's max grows the slider's max",
              {"typed": want, "sliderMax": slider.get("max"), "numberValue": number.get("value")},
              grew, "the slider's max has to reach the value that was typed")
        probe("D3.slider-shows-typed", "D3",
              "the slider shows the value that was typed, not a clamped one",
              {"typed": want, "sliderValue": slider.get("value"),
               "numberValue": number.get("value"), "draft": (after.get("draft") or {}).get("value")},
              shown, "a slider pinned at its old max while the number says more is the "
                     "silent clamp")
        probe("D3.wire-matches-slider", "D3",
              "what the Apply path puts on the wire is what the slider shows",
              {"sliderValue": slider.get("value"), "wireMegabits": wire,
               "postedBody": (typed.get("apply") or {}).get("body")},
              wire_agrees, "the page sends the draft even when it could not show it")

    confirm = state.get("confirmDelete") or {}
    if confirm:
        fill = confirm.get("fill") or {}
        have_row = bool(confirm.get("confirmingRows"))
        probe("D7.confirm-row", "D7",
              "the row asks for its own confirmation after the delete button is used",
              {"confirmingRows": confirm.get("confirmingRows"),
               "delete": (confirm.get("delete") or {}).get("label"),
               "cancel": (confirm.get("cancel") or {}).get("label")},
              have_row,
              "Delete and Cancel on the row are the two buttons D7 is about; without the row "
              "there is nothing to compare")
        probe("D7.delete-filled", "D7",
              "Delete is the filled button and Cancel is the ghost",
              {"deleteBackground": (confirm.get("delete") or {}).get("styles", {})
                                   .get("background-color"),
               "cancelBackground": (confirm.get("cancel") or {}).get("styles", {})
                                   .get("background-color"),
               "deleteFill": fill.get("delete"), "cancelFill": fill.get("cancel"),
               "strongerBackground": confirm.get("strongerBackground")},
              (None if (fill.get("delete") is None or fill.get("cancel") is None) else
               fill["delete"] > fill["cancel"]),
              "the destructive action must be the one that looks committed to it")

    editor = state.get("editor") or {}
    if editor:
        phases = editor.get("phases") or []
        if len(phases) < 3:
            probe("EDITOR.phases", None, "the editor's primary action was read with 0, 1 and "
                                           "2 fields filled",
                  {"phases": len(phases)}, None,
                  "fewer phases were captured than the flow has, so neither half is judged")
        else:
            probe("EDITOR.disabled-when-empty", None,
                  "the editor's primary action cannot be used with nothing filled in",
                  {"filled": phases[0].get("filled"), "disabled": phases[0].get("disabled"),
                   "label": phases[0].get("label")},
                  phases[0].get("disabled") is True,
                  "records the good behaviour so a rewrite cannot lose it silently")
            probe("EDITOR.enabled-when-full", None,
                  "the editor's primary action is usable with both fields filled in",
                  {"filled": phases[-1].get("filled"), "disabled": phases[-1].get("disabled"),
                   "label": phases[-1].get("label")},
                  phases[-1].get("disabled") is False,
                  "the other half of the same pair: one field alone must not enable it")

    scroll = state.get("scroll") or {}
    if scroll and scroll.get("userScrollable") is not None:
        probe("D4.page-scrolls", "D4",
              "when the page is taller than the window, the page scrolls",
              {"contentHeight": (scroll.get("document") or {}).get("scrollHeight"),
               "windowHeight": (scroll.get("document") or {}).get("clientHeight"),
               "hiddenPx": scroll.get("hiddenPx"), "hiddenShare": scroll.get("hiddenShare"),
               "overflowY": scroll.get("overflowY"),
               "effectiveOverflowY": (scroll.get("effectiveOverflowY") or {}).get("value"),
               "lastElementWhenScrolledToTheEnd":
                   ((scroll.get("afterScrollingToTheEnd") or {}).get("reached") or {})
                   .get("lastElement"),
               "verdict": scroll.get("verdict")},
              bool(scroll.get("userScrollable")),
              "the tool's own scroll action moves the page even with overflow hidden, so "
              "the scroller's computed overflow is what says whether a person can")

    hair = state.get("hairlines") or {}
    if hair.get("items"):
        thick = [i for i in hair["items"] if i.get("verdict") == "thicker"]
        probe("DPR.hairline-exact", "hairlines",
              "a 0.5 px border is drawn 0.5 CSS px thick",
              {"devicePixelsPerCss": hair.get("devicePixelsPerCss"),
               "borders": [{"selector": i.get("selector"), "declaredCss": i.get("declaredCss"),
                            "computedBorderTop": i.get("computedBorderTop"),
                            "deviceRows": i.get("deviceRows"),
                            "renderedCssThickness": i.get("renderedCssThickness"),
                            "verdict": i.get("verdict")} for i in hair["items"]]},
              not thick,
              "at 1x a half-pixel border is rounded up to a whole CSS pixel; the shipped "
              "panel is 2x, where it stays half - this is the probe that says which")
    return probes


# --------------------------------------------------------------------------
# the 2x renderer
#
# Everything above photographs the page in Safari at devicePixelRatio 1, which
# is not the screen the panel ships on. A 0.5 px border cannot be drawn at 1x:
# the engine rounds it up to a whole CSS pixel, so every hairline in every 1x
# PNG is twice as thick as the stylesheet asked for. WebDriver cannot set
# devicePixelRatio and this Mac has no Retina display, so the only honest way to
# see the shipped rendering is to ask WebKit itself: a WKWebView with pageZoom 2
# in a 760 pt view lays the page out at 380 CSS px, reports dpr 2, and draws a
# half-pixel border as one device pixel.
# --------------------------------------------------------------------------

def ensure_wk2x():
    """Compile the 2x renderer once, and again whenever its source changes."""
    source = WK2X_SOURCE
    tool = WK2X_TOOL
    if not os.path.exists(source):
        raise HarnessError("missing %s" % source)
    if os.path.exists(tool) and os.path.getmtime(tool) >= os.path.getmtime(source):
        return tool
    os.makedirs(os.path.dirname(tool), exist_ok=True)
    cache = os.path.join(os.path.dirname(tool), "mcache")
    os.makedirs(cache, exist_ok=True)
    log("  building the 2x renderer (%s -> %s)" % (os.path.basename(source), tool))
    out = subprocess.run(["xcrun", "swiftc", "-module-cache-path", cache, "-O",
                          "-o", tool, source],
                         capture_output=True, text=True)
    if out.returncode != 0 or not os.path.exists(tool):
        raise HarnessError("could not build %s:\n%s" % (source, out.stderr.strip()[:2000]))
    return tool


def run_wk2x(tool, job, outdir):
    """One job in, one JSON result out. Nothing is shared between states."""
    path = os.path.join(outdir, "job-%s.json" % re.sub(r"[^a-z0-9]+", "-", job["url"].split("p=")[-1]))
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(job, fh, sort_keys=True)
    try:
        out = subprocess.run([tool, path], capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired:
        raise HarnessError("the 2x renderer timed out on %s" % job["url"])
    text = (out.stdout or "").strip()
    if not text:
        raise HarnessError("the 2x renderer said nothing (stderr: %s)"
                           % (out.stderr or "").strip()[:400])
    try:
        result = json.loads(text.splitlines()[-1])
    except ValueError:
        raise HarnessError("the 2x renderer did not answer with JSON: %s" % text[:400])
    if not result.get("ok"):
        raise HarnessError("the 2x renderer failed: %s" % result.get("error"))
    return result


def steps_2x(st):
    """The same driving the Safari path does, as the page's own clicks.

    Everything reachable without a pointer: the wordmark, a button found by its
    label, and the freeze. What needs a real pointer or a real keystroke is not
    here and is said so in the record.
    """
    steps = []
    for act in st.get("actions", []):
        if "click" in act:
            steps.append({"js": "const e = document.querySelector(%s); if (!e) return 0;"
                                " e.click(); return 1" % json.dumps(act["click"]),
                          "waitMs": 200})
        if "clickText" in act:
            scope, text = act["clickText"]
            steps.append({"js": "const b = [...document.querySelectorAll(%s + ' button')]"
                                ".find(b => b.textContent.trim() === %s);"
                                " if (!b) return 0; b.click(); return 1"
                                % (json.dumps(scope), json.dumps(text)),
                          "waitMs": 250})
        if "freeze" in act:
            steps.append({"js": "window.__DZFREEZE_MS = %d;\n%s" % (int(act["freeze"]), JS_FREEZE),
                          "waitMs": 50})
        if "wait" in act:
            steps.append({"js": "return 1", "waitMs": int(act["wait"])})
    return steps


def capture_state_2x(fx, st, order, outdir, clamp, port, tool, scale):
    """One state at two device pixels per CSS pixel."""
    floor = clamp.get("floor")
    ceiling = clamp.get("ceiling")
    name = st["name"]
    fx.state = st["state"]
    window_height = 0
    if st.get("windowClamped"):
        window_height = float(ceiling if ceiling is not None else 0)
    png_path = os.path.abspath(os.path.join(outdir, name + ".png"))
    job = {
        "url": "http://127.0.0.1:%d/?s=%s&p=dpr2" % (port, urllib.parse.quote(name)),
        "cssWidth": VIEWPORT_WIDTH,
        "zoom": scale,
        "cssHeight": window_height,
        "waitBootJs": "return !!(window.__DZREK && window.__DZREK.height.length > 0)",
        "steps": steps_2x(st) + [{"js": JS_FIND_HAIRLINES, "waitMs": 0, "key": "hairlines"}],
        "collectJs": JS_COLLECT,
        "timedJs": JS_TIMED,
        "outPng": png_path,
        # on screen and fully transparent: WebKit stops running
        # requestAnimationFrame for a window that is off screen, and the page
        # reports its height from a frame callback.
        "winX": 60.0, "winY": 300.0, "winAlpha": 0.0,
    }
    result = run_wk2x(tool, job, outdir)
    collect = json.loads(result["collect"] or "{}")
    timed = json.loads(result["timed"] or "{}")
    png_w, png_h = png_size(png_path)
    height = int(collect.get("appHeightCeil") or result.get("contentHeight") or 0)
    png_kind = "window" if st.get("windowClamped") else "page"
    expected_h = (collect.get("innerHeight") or 0) * scale if png_kind == "window" else height * scale
    clamped = None if (floor is None or ceiling is None) else max(floor, min(ceiling, height))
    actions = ["load the fixture in a fresh document at %dx, then %d script step(s)"
               % (int(scale), len(job["steps"]))]
    for step in (result.get("steps") or []):
        actions.append("step %d: %s" % (step.get("step"), step.get("js", "").split("\n")[0][:80]))
    state = {
        "order": order,
        "note": st["note"],
        "stateChange": actions,
        "viewport": {"width": collect.get("innerWidth"), "height": collect.get("innerHeight")},
        "page": {
            "innerWidth": collect.get("innerWidth"),
            "innerHeight": collect.get("innerHeight"),
            "dpr": collect.get("dpr"),
            "colorScheme": collect.get("colorScheme"),
            "docScrollHeight": collect.get("docScrollHeight"),
            "activePanelId": collect.get("activePanelId"),
            "bodyClass": collect.get("bodyClass"),
            "actionLabels": collect.get("actionLabels"),
            "rowCount": collect.get("rowCount"),
        },
        "height": {
            "measuredAppHeight": height,
            "reportedToNative": (timed["height"][-1]["v"] if timed.get("height") else None),
            "nativeClampedHeight": clamped,
            "nativeClampDelta": None if clamped is None else clamped - height,
            "clamped": None if clamped is None else clamped != height,
            "nativeClamp": [floor, ceiling],
            "nativeClampApprox": clamp.get("approximate"),
        },
        "bridge": {
            "bridgeInstalled": timed.get("bridgeInstalled", False),
            "dzHeight": [e["v"] for e in timed.get("height") or []],
            "dzPermRect": [round_deep(e["v"]) for e in timed.get("perm") or []],
            "dzAboutIcon": [round_deep(e["v"]) for e in timed.get("about") or []],
        },
        "elements": collect.get("elements") or {},
        "animationsAtCapture": collect.get("animationsAtCapture") or [],
        "pageErrors": collect.get("pageErrors") or [],
        "png": os.path.basename(png_path),
        "pngSize": [png_w, png_h],
        "pngKind": png_kind,
        "pngExactHeight": png_h == expected_h and png_w == VIEWPORT_WIDTH * scale,
        "devicePixelsPerCss": scale,
        "notApplicable": ("pointer, keyboard and typing drives need a WebDriver; this renderer "
                          "has none, so hover/focus/active and the typed, editor and confirm "
                          "flows are measured in the 1x run only"),
    }
    found = None
    for step in (result.get("steps") or []):
        if step.get("key") == "hairlines" and step.get("result"):
            try:
                found = json.loads(step["result"])
            except (ValueError, TypeError):
                found = None
    hairlines = measure_hairlines_at(png_path, found, scale)
    if hairlines and hairlines.get("items"):
        state["hairlines"] = hairlines
    if st.get("windowClamped"):
        state["scroll"] = scroll_report_2x(collect, ceiling)
    state["probes"] = probes_for(state)
    anim = {
        "order": order,
        "stateChange": actions,
        "heightReporting": {
            "events": timed.get("height") or [],
            "values": [e["v"] for e in timed.get("height") or []],
            "measuredAppHeight": height,
            "nativeClampedHeight": clamped,
            "nativeModelDerived": native_height_model(clamped),
        },
        "bridgeEvents": {"dzPermRect": timed.get("perm") or [],
                         "dzAboutIcon": timed.get("about") or []},
        "animationsAtCapture": collect.get("animationsAtCapture") or [],
        "records": {},
        "screenshot": {"png": os.path.basename(png_path), "bytes": os.path.getsize(png_path),
                       "sha256": sha256_file(png_path), "size": [png_w, png_h]},
    }
    return state, anim


def scroll_report_2x(collect, ceiling):
    """The scroll facts a renderer can see without a driver: the geometry.

    Whether the scroller *permits* a scroll is a computed style, which the
    collector does not read for the document element; this renderer therefore
    reports the geometry only and says so.
    """
    doc = collect.get("docScrollHeight")
    view = collect.get("innerHeight")
    return {
        "window": {"width": collect.get("innerWidth"), "height": view},
        "document": {"scrollHeight": doc, "clientHeight": view},
        "moreThanAWindow": bool(doc and view and doc > view + 1),
        "hiddenPx": max(0, (doc or 0) - (view or 0)),
        "windowIsTheClamp": ceiling,
        "userScrollable": None,
        "note": "the 1x run decides whether a person can scroll (it reads the scroller's "
                "computed overflow); this renderer reports how much is below the fold",
    }


def type_field(drv, key, value, panel="#panel-main"):
    """Type a value into a field the way a person would.

    Real keystrokes through the WebDriver typing action into the node the page
    exposes; the fallback sets the value and fires the one event the page
    listens for, and says which one it used. The measurement afterwards is the
    page's own reaction either way, but a keystroke also goes through WebKit's
    own editing, which is a different claim.

    Which node: the input the page itself calls the Bitrate number, found by the
    row's label, and then its ordinal among the panel's number inputs - which is
    the only handle the accessibility tree gives.
    """
    found = read_field(drv, key)
    index = (found.get("number") or {}).get("indexAmongNumbers")
    uids = editable_uids(drv, panel)
    numbers = uids.get("counts", {}).get("numbers")
    if (index is not None and uids["agree"].get("numbers")
            and isinstance(numbers, int) and 0 <= index < numbers):
        try:
            type_into(drv, uids["numbers"][index]["uid"], value)
            time.sleep(0.15)
            got = read_field(drv, key)
            if (got.get("number") or {}).get("value") == value:
                return {"how": "page_interactions type: real keystrokes into the number input "
                               "of the %s row (found by %s)" % (key, found.get("foundBy")),
                        "index": index, "ok": True, "counts": uids.get("counts"),
                        "agreement": uids.get("agree")}
        except HarnessError:
            pass
    drv.ev("window.__DZKEY = %s; window.__DZSET_VALUE = %s; window.__DZPANEL = %s;\n%s"
           % (json.dumps(key), json.dumps(value), json.dumps(panel), JS_SET_FIELD))
    time.sleep(0.15)
    return {"how": "value + one input event (fallback: no typeable node for this field)",
            "ok": True, "counts": uids.get("counts"), "agreement": uids.get("agree"),
            "foundBy": found.get("foundBy")}


def apply_driving(drv, st, rec, kinds=("click", "clickText", "freeze", "wait",
                                       "typeField")):
    """The clicks and waits a state needs, applied to a fresh document.

    A drive that reloads the page has to put it back in the state the fixture
    asks for; there is no tab to click in the new panel - the fixture itself is
    the whole state, and the state's own actions are the clicks a person makes.
    """
    actions = []
    for act in st.get("actions", []):
        if "click" in act and "click" in kinds:
            drv.ev("document.querySelector(%s).click(); return 1" % json.dumps(act["click"]))
            actions.append("click %s" % act["click"])
        if "clickText" in act and "clickText" in kinds:
            scope, text = act["clickText"]
            drv.ev("const b = [...document.querySelectorAll(%s + ' button')]"
                   ".find(b => b.textContent.trim() === %s);"
                   " if (!b) return 0; b.click(); return 1"
                   % (json.dumps(scope), json.dumps(text)))
            actions.append("click the %r button inside %s" % (text, scope))
            frames(drv, 2)
            time.sleep(0.15)
        if "typeField" in act and "typeField" in kinds:
            key, value = act["typeField"]
            typed = type_field(drv, key, value)
            actions.append("type %r into the %s field: %s" % (value, key, typed.get("how")))
            rec.setdefault("typing", []).append(typed)
        if "freeze" in act and "freeze" in kinds:
            ms = int(act["freeze"])
            rec["freeze"] = drv.ev("window.__DZFREEZE_MS = %d;\n%s" % (ms, JS_FREEZE))
            actions.append("click #about, then pause every transition at currentTime = "
                           "%d ms and hold the page's own short timers" % ms)
        if "wait" in act and "wait" in kinds:
            time.sleep(act["wait"] / 1000.0)
            actions.append("wait %d ms" % act["wait"])
    return actions


def capture_state(drv, fx, st, order, outdir, state_dir, args, chrome, clamp, focus_facts=None):
    floor = clamp.get("floor")
    ceiling = clamp.get("ceiling")
    name = st["name"]
    fixture = st["state"]
    rec = {}
    fx.state = fixture

    url = lambda tag: "http://127.0.0.1:%d/?s=%s&p=%s" % (fx.port, urllib.parse.quote(name), tag)

    def load(tag):
        drv.call("navigate_to_url", url=url(tag))
        try:
            drv.call("wait_for_navigation", timeout_seconds=15)
        except HarnessError:
            pass
        wait_boot(drv)
        frames(drv, 2)

    # record passes: their own fresh document, so the capture load is pristine
    if st.get("record") == "aboutFlight":
        load("rec")
        wait_for(drv, "return !!document.querySelector('#about')", "the corner wordmark")
        rec["aboutFlight"] = drv.ev(JS_RECORD_FLIGHT)
        rec["aboutFlightRecordedAt"] = "a fresh document, the toggle run twice (in, then out)"
        landing = landing_report(rec["aboutFlight"])
        if landing:
            rec["aboutFlight"]["landing"] = landing

    load("main")
    wait_for(drv, "return !!document.querySelector('.app')", "the app element")

    actions = apply_driving(drv, st, rec)

    if st.get("ready"):
        wait_for(drv, "return (%s)" % st["ready"], st["ready"])

    # A live state change: the fixture changes under an open page and the page
    # updates itself the way the app tells it to (the native side calls
    # refresh(true)), so this is the path a person actually hits - not a reload.
    if st.get("then"):
        then = st["then"]
        fx.state = then["state"]
        drv.ev("return (%s)" % then.get("call", "refresh(true)"))
        frames(drv, 3)
        actions.append("fixture changes under the open page, then %s"
                       % then.get("call", "refresh(true)"))
        if then.get("ready"):
            wait_for(drv, "return (%s)" % then["ready"], then["ready"])
        time.sleep(0.15)

    time.sleep(st.get("settle_ms", 250) / 1000.0)

    # size the viewport to the content, then read the geometry at that size.
    # A window-clamped state is the one exception: there the window is the
    # popover's own bound and the page is deliberately taller than it, which is
    # the only way to photograph what a short window does to a long panel.
    first = drv.ev(JS_COLLECT)
    page_height = int(first["appHeightCeil"]) or 1
    if st.get("windowClamped"):
        cap = ceiling if ceiling is not None else page_height
        window_height = int(max(floor or 1, min(cap, page_height)))
        drv.call("set_viewport_size", width=VIEWPORT_WIDTH, height=window_height + chrome)
        time.sleep(0.18)
        collect = drv.ev(JS_COLLECT)
        timed = drv.ev(JS_TIMED)
        height = int(collect["appHeightCeil"]) or page_height
        actions.append("the window is held at the popover's own clamp (%d) while the page is "
                       "%d" % (window_height, height))
    else:
        height = page_height
        drv.call("set_viewport_size", width=VIEWPORT_WIDTH, height=height + chrome)
        time.sleep(0.18)
        collect = drv.ev(JS_COLLECT)
        timed = drv.ev(JS_TIMED)
        if int(collect["appHeightCeil"]) != height:
            # one more pass if resizing moved anything (it should not)
            height = int(collect["appHeightCeil"]) or 1
            drv.call("set_viewport_size", width=VIEWPORT_WIDTH, height=height + chrome)
            time.sleep(0.18)
            collect = drv.ev(JS_COLLECT)
            timed = drv.ev(JS_TIMED)
    collected_again = drv.ev(JS_COLLECT)
    for key in ("appHeightCeil", "innerWidth", "innerHeight"):
        if collected_again[key] != collect[key]:
            raise HarnessError("%s: page is not stable (%s moved between reads)"
                               % (name, key))

    png_path = os.path.join(outdir, name + ".png")
    raw = drv.call("screenshot")
    written = parse_screenshot_path(raw)
    shutil.copyfile(written, png_path)
    try:
        os.remove(written)
    except OSError:
        pass
    png_w, png_h = png_size(png_path)

    # What the PNG is: at 1x it is the page at one pixel per point, unless the
    # window was shorter than the page on purpose, in which case it is the
    # window - the thing a person is actually looking at.
    png_kind = "window" if st.get("windowClamped") else "page"
    expected_h = collect["innerHeight"] if png_kind == "window" else height

    # ---- the four cases the first sixteen states could not reach ----------
    # Measured after the PNG, so nothing here can move the picture, and in
    # fresh documents where a drive needs its own page: a press is destructive.
    extra = {}
    extra["hairlines"] = measure_hairlines(drv, png_path, 1)
    if st.get("windowClamped"):
        measure_scroll(drv, collect["innerHeight"], extra)
    if st.get("inputs") or st.get("typed") or st.get("editor") or st.get("confirm"):
        def fresh(tag, kinds=("click", "clickText", "wait")):
            """A fresh document, driven to the state the fixture asks for.

            Every drive gets its own document: a press runs the control's own
            handler, so a state cannot be measured twice in one page.
            """
            load(tag)
            apply_driving(drv, st, {}, kinds=kinds)
            if st.get("ready"):
                wait_for(drv, "return (%s)" % st["ready"], st["ready"])
            fit(drv, chrome)
            park_pointer(drv)

        if st.get("inputs"):
            drive_inputs(drv, st, fresh, fx, extra, focus_facts)
        if st.get("typed"):
            drive_typed(drv, st, fresh, fx, extra)
        if st.get("editor"):
            drive_editor(drv, st, fresh, extra)
        if st.get("confirm"):
            drive_confirm(drv, st, fresh, extra)
        park_pointer(drv)

    clamped = None if (floor is None or ceiling is None) else max(floor, min(ceiling, height))
    state = {
        "order": order,
        "note": st["note"],
        "stateChange": actions or ["load the fixture in a fresh document"],
        "viewport": {"width": collect["innerWidth"], "height": collect["innerHeight"]},
        "page": {
            "innerWidth": collect["innerWidth"],
            "innerHeight": collect["innerHeight"],
            "dpr": collect["dpr"],
            "colorScheme": collect["colorScheme"],
            "docScrollHeight": collect["docScrollHeight"],
            "activePanelId": collect["activePanelId"],
            "bodyClass": collect["bodyClass"],
            "actionLabels": collect["actionLabels"],
            "rowCount": collect["rowCount"],
        },
        "height": {
            "measuredAppHeight": height,
            "reportedToNative": (timed["height"][-1]["v"] if timed["height"] else None),
            "nativeClampedHeight": clamped,
            "nativeClampDelta": None if clamped is None else clamped - height,
            "clamped": None if clamped is None else clamped != height,
            "nativeClamp": [floor, ceiling],
            "nativeClampApprox": clamp.get("approximate"),
        },
        "bridge": {
            "bridgeInstalled": timed.get("bridgeInstalled", False),
            "dzHeight": [e["v"] for e in timed["height"]],
            "dzPermRect": [round_deep(e["v"]) for e in timed["perm"]],
            "dzAboutIcon": [round_deep(e["v"]) for e in timed["about"]],
        },
        "elements": collect["elements"],
        "animationsAtCapture": collect["animationsAtCapture"],
        "pageErrors": collect["pageErrors"],
        "png": os.path.basename(png_path),
        "pngSize": [png_w, png_h],
        "pngKind": png_kind,
        "pngExactHeight": png_h == expected_h and png_w == VIEWPORT_WIDTH,
    }
    # Only the states that measured something carry the block, so every state
    # that was already there serialises exactly as it did before.
    for key in ("inputs", "typed", "editor", "confirmDelete", "scroll", "hairlines"):
        value = extra.get(key)
        if not value:
            continue
        if key == "hairlines" and not value.get("items"):
            continue    # nothing was measured, so nothing is claimed
        state[key] = value
    state["probes"] = probes_for(state)
    anim = {
        "order": order,
        "stateChange": actions or ["load the fixture in a fresh document"],
        "heightReporting": {
            "events": timed["height"],
            "values": [e["v"] for e in timed["height"]],
            "measuredAppHeight": height,
            "nativeClampedHeight": clamped,
            "suppressed": "postHeight() drops a value within 1 point of the last one it sent",
            "nativeModelDerived": native_height_model(clamped),
        },
        "bridgeEvents": {
            "dzPermRect": timed["perm"],
            "dzAboutIcon": timed["about"],
        },
        "animationsAtCapture": collect["animationsAtCapture"],
        "records": rec,
        "screenshot": {"png": os.path.basename(png_path),
                       "bytes": os.path.getsize(png_path),
                       "sha256": sha256_file(png_path),
                       "size": [png_w, png_h]},
    }
    return state, anim


def landing_report(flight):
    """Where the wordmark actually stops, against the corner's own dz box.

    Derived, not observed in one shot: land() hides the inline row 10 ms after
    the 240 ms flight ends, so the last sampled frame of the flight is the
    closest look anyone gets at the resting position.
    """
    samples = [s for s in (flight.get("out", {}).get("samples") or [])
               if s.get("nameRect") and (s["nameRect"].get("w") or 0) > 0]
    if not samples:
        return None
    last = samples[-1]
    target = flight.get("cornerBoxAfter") or flight.get("cornerBoxBefore")
    if not target:
        return None
    return {
        "derived": True,
        "how": ("the last sampled position of #about-name while the close flight ran, "
                "against the corner's own dz text box"),
        "flyingBox": last["nameRect"],
        "transform": last.get("name"),
        "targetBox": target,
        "delta": {
            "x": round((last["nameRect"].get("x") or 0) - target["x"], 2),
            "y": round((last["nameRect"].get("y") or 0) - target["y"], 2),
            "w": round((last["nameRect"].get("w") or 0) - target["w"], 2),
            "h": round((last["nameRect"].get("h") or 0) - target["h"], 2),
        },
    }


def native_height_model(target):
    """What the popover would do with this height, from dz/MenuUI.swift:269.

    Derived, not observed: the native side needs a starting height (its
    remembered value), so the first captured state is taken as the start.
    """
    return {
        "derived": True,
        "source": "dz/MenuUI.swift:269 animate(to:) - 10 steps at 1/60 s, eased 1-(1-t)^3",
        "steps": 10,
        "target": target,
    }


def round_deep(value):
    if isinstance(value, float):
        return round(value, 2)
    if isinstance(value, dict):
        return {k: round_deep(v) for k, v in value.items()}
    if isinstance(value, list):
        return [round_deep(v) for v in value]
    return value


def parse_screenshot_path(raw):
    if isinstance(raw, dict):
        for key in ("path", "savedPath", "file"):
            if key in raw:
                return raw[key]
        raise HarnessError("screenshot: unexpected payload %r" % (raw,))
    marker = "Saved screenshot to '"
    if marker in raw:
        return raw.split(marker, 1)[1].split("'", 1)[0]
    raise HarnessError("screenshot: cannot find a path in %r" % raw)


def png_size(path):
    with open(path, "rb") as fh:
        head = fh.read(24)
    if head[:8] != b"\x89PNG\r\n\x1a\n":
        raise HarnessError("%s is not a PNG" % path)
    return (int.from_bytes(head[16:20], "big"), int.from_bytes(head[20:24], "big"))


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def instrument_fingerprint():
    """A hash of the instrument's own files.

    A verdict from a moving instrument is not a verdict: if one of these files
    changes while a run is in flight, the run is not the thing it claims to be.
    The run therefore records the fingerprint it started with and says so if it
    differs at the end, instead of quietly reporting a mixture.
    """
    skip = (".build", "out", "__pycache__", ".scratch")
    found = {}
    for root, dirs, names in os.walk(HERE):
        dirs[:] = [d for d in dirs if d not in skip and not d.startswith(".")]
        for name in sorted(names):
            if name.startswith(".") or not name.endswith((".py", ".js", ".sh", ".swift", ".md")):
                continue    # a scratch file is not part of the instrument
            path = os.path.join(root, name)
            found[os.path.relpath(path, HERE)] = sha256_file(path)
    return found


def take_lock():
    """One harness at a time.

    Each run reaps every Safari pid that appeared since it started, so two runs
    in parallel would kill each other's browser. The lock is advisory but the
    failure it prevents is silent and ugly.
    """
    os.makedirs(BUILD_DIR, exist_ok=True)
    path = os.path.join(BUILD_DIR, ".run.lock")
    handle = open(path, "w")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        raise HarnessError("another harness is running (%s is locked); wait for it" % path)
    handle.write(str(os.getpid()) + "\n")
    handle.flush()
    return handle


def screen_facts_2x(tool, fx, port, outdir):
    """The screen the popover opens on, read from inside WebKit.

    The height clamp is a native fact (dz/MenuUI.swift), and the 2x path has no
    Safari to ask, so the WKWebView is asked instead: it sees the same screen.
    """
    fx.state = FX.base()
    job = {"url": "http://127.0.0.1:%d/?s=screen&p=dpr2" % port,
           "cssWidth": VIEWPORT_WIDTH, "zoom": 2, "cssHeight": 0,
           "waitBootJs": "return !!document.querySelector('.app')",
           "steps": [{"js": "return JSON.stringify([screen.availHeight, screen.height])"}],
           "collectJs": "return '{}'", "timedJs": "return '{}'",
           "outPng": os.path.abspath(os.path.join(outdir, "screen-facts.png")),
           "winX": 60.0, "winY": 300.0, "winAlpha": 0.0}
    result = run_wk2x(tool, job, outdir)
    raw = ((result.get("steps") or [{}])[0]).get("result") or "[0, 0]"
    try:
        return json.loads(raw)
    except ValueError:
        return [0, 0]


def probe_line(probe):
    """One line a reader can act on, straight from the measurement."""
    o = probe.get("observed") or {}
    if "foundBy" in o and "rowLabel" in o:
        return "found the row by %s (label %r); slider %s, number %s" % (
            o.get("foundBy"), o.get("rowLabel"),
            "present" if (o.get("slider") or {}).get("present") else "missing",
            "present" if (o.get("number") or {}).get("present") else "missing")
    if "confirmingRows" in o:
        return "confirming rows: %s, buttons %s / %s" % (
            o.get("confirmingRows"), o.get("delete"), o.get("cancel"))
    if "phases" in o and len(o) == 1:
        return "captured %s phase(s)" % o.get("phases")
    if "restingBackground" in o:
        return "%s  rest %s -> hover %s  (pointer over it: %s)" % (
            o.get("control"), o.get("restingBackground"), o.get("hoveredBackground"),
            o.get("pointerOverIt"))
    if "sliderValue" in o and "wireMegabits" in o:
        return "slider shows %s, wire %s Mbps, posted %s" % (
            o.get("sliderValue"), o.get("wireMegabits"),
            json.dumps(o.get("postedBody"))[:90])
    if "sliderValue" in o:
        return "typed %s, slider shows %s, number shows %s" % (
            o.get("typed"), o.get("sliderValue"), o.get("numberValue"))
    if "sliderMax" in o:
        return "typed %s, slider max %s, number %s" % (o.get("typed"), o.get("sliderMax"),
                                                       o.get("numberValue"))
    if "deleteFill" in o:
        return "delete fill %s, cancel fill %s -> stronger: %s" % (
            o.get("deleteFill"), o.get("cancelFill"), o.get("strongerBackground"))
    if "hiddenPx" in o:
        return "%s px of page in a %s px window (%s hidden), overflow-y %s" % (
            o.get("contentHeight"), o.get("windowHeight"), o.get("hiddenPx"),
            json.dumps(o.get("overflowY")))
    if "borders" in o:
        parts = ["%s asks %s, draws %s px" % (b.get("selector"), b.get("declaredCss"),
                                                b.get("renderedCssThickness"))
                 for b in (o.get("borders") or [])[:3]]
        return "device px per css %s: %s" % (o.get("devicePixelsPerCss"), "; ".join(parts))
    if "filled" in o:
        return "%s field(s) -> disabled %s (%s)" % (o.get("filled"), o.get("disabled"),
                                                    o.get("label"))
    if "activeCaptured" in o:
        return "%s :active captured %s at %s" % (o.get("control"), o.get("activeCaptured"),
                                                 o.get("at"))
    return json.dumps(o)[:150]


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--mode", required=True, help="HEAD or work")
    ap.add_argument("--out", required=True, help="output directory")
    ap.add_argument("--only", default="", help="comma separated state names, for debugging")
    ap.add_argument("--dpr", default="1", choices=["1", "2"],
                    help="1: Safari, devicePixelRatio 1, the whole instrument.  2: the panel in a "
                         "WKWebView with pageZoom 2 - two device pixels per CSS pixel - so half "
                         "pixel borders can be measured as the shipped panel draws them")
    args = ap.parse_args(argv[1:])
    dpr = int(args.dpr)

    outdir = os.path.abspath(args.out)
    os.makedirs(outdir, exist_ok=True)
    state_dir = os.path.join(outdir, "src")

    served, meta = materialise(args.mode, outdir)
    log("dz ui harness: %s (%s, %d bytes, sha256 %s)"
        % (meta["mode"], (meta["commit"] or "no commit")[:12], meta["sourceBytes"],
           meta["sourceSha256"][:12]))
    if meta["workingTreeDirty"]:
        log("  working tree dz/index.html differs from HEAD")

    fingerprint = instrument_fingerprint()
    lock = take_lock()  # noqa: F841 - held until the process exits
    fx = FixtureServer(served)
    port = fx.start()
    drv = None
    tool = None
    handled = []

    try:
        if dpr == 2:
            tool = ensure_wk2x()
            chrome = 0
            max_inner = 0
            avail = screen_facts_2x(tool, fx, port, outdir)
            log("  the 2x renderer: WKWebView pageZoom 2, %d CSS px in a %d pt view, "
                "devicePixelRatio 2" % (VIEWPORT_WIDTH, VIEWPORT_WIDTH * dpr))
        else:
            drv = Safari()
            drv.call("create_tab", url="http://127.0.0.1:%d/" % port)
            # Safari's window is taller than the page viewport by a fixed amount;
            # measure it rather than assuming it.
            drv.call("set_viewport_size", width=VIEWPORT_WIDTH, height=700)
            time.sleep(0.4)
            inner = drv.ev("return innerHeight")
            chrome = 700 - int(inner)
            drv.call("set_viewport_size", width=VIEWPORT_WIDTH, height=3000)
            time.sleep(0.4)
            max_inner = int(drv.ev("return innerHeight"))
            log("  viewport %d wide, dpr %s, window chrome %d, tallest viewport Safari gives %d"
                % (VIEWPORT_WIDTH, drv.ev("return devicePixelRatio"), chrome, max_inner))
            # The pointer starts wherever the driver left it, so the first state
            # would otherwise depend on it. Park it once, before anything runs.
            park_pointer(drv)
            avail = drv.ev("return [screen.availHeight, screen.height]")
            # Once, before any state: whether this window can hold keyboard focus
            # decides what :focus and :focus-visible can report at all.
            focus_facts = focus_reachability(drv)
            log("  keyboard focus in this window: %s" % (
                "reachable" if focus_facts.get("reachable") else
                "not reachable (document.hasFocus() is false; see harness.focusReachability)"))
            park_pointer(drv)

        wanted = [s.strip() for s in args.only.split(",") if s.strip()]
        plan = FX.states()
        if wanted:
            plan = [s for s in plan if s["name"] in wanted]
            missing = [w for w in wanted if w not in [s["name"] for s in plan]]
            if missing:
                raise HarnessError("no such state: %s" % ", ".join(missing))

        states_out = {}
        anim_out = {}
        clamp = native_clamp(avail[0], meta.get("nativeRef"))
        if dpr != 1:
            focus_facts = {"reachable": None,
                           "why": "this renderer has no WebDriver, so no keyboard input is "
                                  "possible and the input states are shot at 1x"}
        log("  screen %sx%s, native height clamp %s..%s (%s)"
            % (avail[0], avail[1], clamp.get("floor"), clamp.get("ceiling"),
               clamp.get("source")))

        for order, st in enumerate(plan):
            started = time.time()
            if dpr == 2:
                if st.get("then"):
                    state = {"order": order, "note": st["note"],
                             "skipped": ("this state changes the fixture while the page is open; "
                                         "the 2x renderer runs one document at a time, so it is "
                                         "shot in the 1x run only")}
                    anim = {"order": order, "skipped": state["skipped"], "records": {}}
                else:
                    state, anim = capture_state_2x(fx, st, order, outdir, clamp, port, tool, dpr)
            else:
                state, anim = capture_state(drv, fx, st, order, outdir, state_dir, args,
                                            chrome, clamp, focus_facts)
            states_out[st["name"]] = state
            anim_out[st["name"]] = anim
            handled.append(st["name"])
            if state.get("skipped"):
                log("  %-24s skipped: %s" % (st["name"], state["skipped"]))
                continue
            log("  %-24s %4d px  %2d elements  %s  (%.1fs)"
                % (st["name"], state["height"]["measuredAppHeight"],
                   sum(1 for e in state["elements"].values() if e.get("present")),
                   "png %dx%d" % tuple(state["pngSize"]), time.time() - started))

        element_set = None
        for state in states_out.values():
            if state.get("skipped"):
                continue
            keys = list(state["elements"].keys())
            if element_set is None:
                element_set = keys
            elif keys != element_set:
                raise HarnessError("the element set changed between states")

        after = instrument_fingerprint()
        changed_files = sorted(k for k in set(fingerprint) | set(after)
                               if fingerprint.get(k) != after.get(k))
        if changed_files:
            log("  WARNING: the instrument changed while it was running (%s); this run is a "
                "mixture of two versions and its numbers should not be trusted"
                % ", ".join(changed_files))
        states_doc = {
            "schema": STATE_SCHEMA,
            "source": meta,
            "harness": {
                "name": "dz-ui-harness",
                "viewportWidth": VIEWPORT_WIDTH,
                "nativeFloor": clamp.get("floor"),
                "nativeCeiling": clamp.get("ceiling"),
                "nativeClampSource": clamp.get("source"),
                "nativeClampExpression": clamp.get("expression"),
                "nativeClampBudget": clamp.get("budget"),
                "nativeClampApprox": clamp.get("approximate"),
                "screenAvailHeight": avail[0],
                "webEngine": ("safaridriver --mcp (real WebKit, devicePixelRatio 1)" if dpr == 1
                              else "WKWebView pageZoom 2 (real WebKit, 2 device px per CSS px)"),
                "devicePixelsPerCss": dpr,
                "inputDriven": ("real pointer moves, real key presses, real keystrokes and a "
                                "button held down through page_interactions" if dpr == 1 else
                                "none: this renderer has no WebDriver, so the input states are "
                                "shot at 1x and not here"),
                "focusReachability": focus_facts,
                "instrumentFiles": len(fingerprint),
                "instrumentChangedDuringRun": changed_files,
                "note": "no clock, no paths, no timestamps: two runs of the same source serialise identically",
            },
            "elementSet": element_set,
            "stylesRead": ["display", "visibility", "opacity", "color", "background-color",
                           "font-family", "font-size", "font-weight", "letter-spacing",
                           "line-height", "padding-top", "padding-right", "padding-bottom",
                           "padding-left", "margin-top", "margin-bottom", "border-radius",
                           "transform", "transition-property", "transition-duration",
                           "transition-timing-function"],
            "stateOrder": [s["name"] for s in plan],
            "states": states_out,
        }
        with open(os.path.join(outdir, "states.json"), "w", encoding="utf-8") as fh:
            json.dump(states_doc, fh, indent=1, sort_keys=True, ensure_ascii=False)
            fh.write("\n")

        anim_doc = {
            "schema": ANIM_SCHEMA,
            "source": meta,
            "harness": {
                "name": "dz-ui-harness",
                "engine": "safaridriver --mcp (real WebKit)",
                "chromeOffsetPx": chrome,
                "maxInnerHeightPx": max_inner,
                "note": ("timings here are observed once and will not repeat byte for byte; "
                         "states.json is the repeatable half"),
            },
            "states": anim_out,
        }
        with open(os.path.join(outdir, "animations.json"), "w", encoding="utf-8") as fh:
            json.dump(anim_doc, fh, indent=1, sort_keys=True, ensure_ascii=False)
            fh.write("\n")

        with open(os.path.join(outdir, "meta.json"), "w", encoding="utf-8") as fh:
            json.dump(meta, fh, indent=1, sort_keys=True)
            fh.write("\n")

        shot = [(name, s) for name, s in states_out.items() if not s.get("skipped")]
        heights = [(s["height"]["measuredAppHeight"], name) for name, s in shot]
        tallest = max(heights) if heights else (0, "-")
        clipped = [name for name, s in shot if not s["pngExactHeight"]]
        log("wrote %s/states.json, animations.json, %d PNGs" % (outdir, len(shot)))
        log("  tallest %d px (%s), native clamp %s..%s, exact-height PNGs: %d/%d"
            % (tallest[0], tallest[1], clamp.get("floor"), clamp.get("ceiling"),
               len(shot) - len(clipped), len(shot)))
        for name, state in sorted(shot, key=lambda kv: kv[1]["order"]):
            if state["height"]["clamped"]:
                log("  note: %s is %d px and the popover would clamp it to %s"
                    % (name, state["height"]["measuredAppHeight"],
                       state["height"]["nativeClampedHeight"]))
        if clipped:
            log("  WARNING: PNG not exactly 380 x content height for: %s" % ", ".join(clipped))
        all_probes = [(name, p) for name, s in sorted(states_out.items(),
                                                      key=lambda kv: kv[1]["order"])
                      for p in (s.get("probes") or [])]
        failed = [p for _, p in all_probes if p["verdict"] == "FAIL"]
        unmeasured = [p for _, p in all_probes if p["verdict"] == "UNMEASURED"]
        log("probes: %d run in %d states, %d pass, %d FAIL, %d unmeasured"
            % (len(all_probes), len(set(n for n, _ in all_probes)),
               len(all_probes) - len(failed) - len(unmeasured), len(failed), len(unmeasured)))
        # One line per probe, with the states it fired in: the same border in
        # eight states is one finding, not eight.
        groups = []
        for name, p in all_probes:
            for group in groups:
                if group["id"] == p["id"] and group["verdict"] == p["verdict"]:
                    group["states"].append(name)
                    break
            else:
                groups.append({"id": p["id"], "verdict": p["verdict"], "states": [name],
                               "line": probe_line(p), "claim": p["claim"]})
        order = {"FAIL": 0, "UNMEASURED": 1, "PASS": 2}
        for group in sorted(groups, key=lambda g: (order.get(g["verdict"], 3), g["id"])):
            log("  %-4s %-28s %-1s %s"
                % (group["verdict"], group["id"],
                   ("(%d state%s)" % (len(group["states"]), "" if len(group["states"]) == 1 else "s"))
                   if len(group["states"]) > 1 else "",
                   group["line"]))
            if group["verdict"] in ("FAIL", "UNMEASURED"):
                log("       claim: %s" % group["claim"])
                if len(group["states"]) > 1:
                    log("       states: %s" % ", ".join(group["states"]))
        return 0
    finally:
        if drv is not None:
            drv.close()
        fx.stop()


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except HarnessError as err:
        sys.stderr.write("dz-ui-harness: %s\n" % err)
        sys.exit(1)
