#!/usr/bin/env python3
"""dz ui probes: the gate that turns 'nothing was lost' into a verdict.

    sh scripts/ui-verify/probes/probes.sh HEAD
    sh scripts/ui-verify/probes/probes.sh work
    sh scripts/ui-verify/probes/probes.sh dz/index.html
    sh scripts/ui-verify/probes/probes.sh 5309ac1

"work" is the generated dz/index.html: build it first (scripts/gen-index-html.py,
which scripts/build-ui.sh runs and re-checks) or this scores a stale page.

One real WebKit (WKWebView), the page under test served over a fixture server
that answers /api/state, and a staged driver so a probe can assert on the native
bridge at a chosen instant. Prints one line per probe:

    PASS <id>
    FAIL <id> <one-line reason>

then 'N pass, M fail'.

Three classes of probe:
  K  the 14 items in known-broken.md. MUST FAIL on HEAD, MUST PASS after a fix.
  I  invariants (the A/B/C/D/E tables). MUST PASS on HEAD and after.
  B  board-decided defects outside the 14 (D3/D4/D7/D8). Already broken on HEAD
     by decision; not counted as K.

Determinism: fixtures hold no clock, every number printed is rounded, every
assertion is a comparison rather than a sampled timeline, and the volatile
things (animation frames) are frozen with document.getAnimations() before they
are read. Two runs on the same ref print the same lines.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.parse
import http.server

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
# Outputs never land in the checkout: the compiled probe, its module cache and the
# stage dumps go to the scratch output root. probes.sh exports the same variable.
OUT_ROOT = os.environ.get("UI_VERIFY_OUT") or os.path.join(ROOT, ".agents", "tmp", "verify")
PROBE = os.path.join(OUT_ROOT, "probes", "probe")     # built by probes.sh
OUT = os.path.join(OUT_ROOT, "probes", "out")         # the stage payloads
PAGE_BLOB = "dz/index.html"
BASELINE = "5309ac1"          # the board's "before"; ref HEAD means this commit
HARNESS = os.path.abspath(os.path.join(HERE, "..", "harness"))

# --------------------------------------------------------------------------
# fixtures: h0's set, reused rather than reinvented
# --------------------------------------------------------------------------
sys.path.insert(0, HARNESS)
try:
    import fixtures as FX
    FIXTURE_SOURCE = os.path.join(HARNESS, "fixtures.py")
except Exception as exc:                                    # pragma: no cover
    FX = None
    FIXTURE_SOURCE = None
    FIXTURE_IMPORT_ERROR = "%s: %s" % (type(exc).__name__, exc)


def fx(name, **over):
    """One h0 fixture by name, optionally with fields replaced."""
    for st in FX.states():
        if st["name"] == name:
            state = json.loads(json.dumps(st["state"]))
            state.update(over)
            return state
    raise SystemExit("ui-probes: no fixture named %r in %s" % (name, FIXTURE_SOURCE))


def copy(state):
    return json.loads(json.dumps(state))


def pick(spec):
    """A fixture from a name, or a name plus overrides, a literal dict, or a builder."""
    if callable(spec):
        return spec()
    if isinstance(spec, str):
        return fx(spec)
    if isinstance(spec, dict) and "fixture" in spec:
        return fx(spec["fixture"], **spec.get("over", {}))
    return copy(spec)


# --------------------------------------------------------------------------
# the page under test
# --------------------------------------------------------------------------
def resolve(ref):
    """(html text, meta). HEAD/5309ac1 = the pinned baseline page."""
    if ref.lower() == "work":
        path = os.path.join(ROOT, PAGE_BLOB)
        if not os.path.exists(path):
            raise SystemExit("ui-probes: no %s in the working tree" % PAGE_BLOB)
        with open(path, "rb") as fh:
            raw = fh.read()
        return raw.decode("utf-8"), {"ref": "work", "what": "the working-tree %s" % PAGE_BLOB,
                                     "commit": git("rev-parse", "HEAD").strip()}
    if ref.upper() == "HEAD":
        ref = BASELINE
    if os.path.exists(ref) and os.path.isfile(ref):
        with open(ref, "rb") as fh:
            raw = fh.read()
        return raw.decode("utf-8"), {"ref": ref, "what": "a file on disk",
                                     "commit": git("rev-parse", "HEAD").strip()}
    show = subprocess.run(["git", "-C", ROOT, "show", "%s:%s" % (ref, PAGE_BLOB)],
                          capture_output=True)
    if show.returncode != 0:
        raise SystemExit("ui-probes: git show %s:%s failed" % (ref, PAGE_BLOB))
    commit = git("rev-parse", ref).strip()
    return show.stdout.decode("utf-8"), {"ref": ref, "what": "git show %s:%s" % (ref, PAGE_BLOB),
                                        "commit": commit}


def git(*args):
    return subprocess.run(["git", "-C", ROOT] + list(args),
                          capture_output=True, text=True).stdout


# --------------------------------------------------------------------------
# fixture server
# --------------------------------------------------------------------------
class Fixture:
    def __init__(self, html):
        self.html = html.encode("utf-8")
        self.state = {}
        self.queue = []            # fixtures handed out by POST /api/promote
        self.hang = False
        self.fail_settings = False
        self.requests = []

    def promote(self):
        if self.queue:
            self.state = self.queue.pop(0)
            return True
        return False


def make_handler(fx):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _send(self, body, ctype="application/json", status=200):
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            try:
                self.wfile.write(body)
            except Exception:
                pass

        def do_GET(self):
            path = urllib.parse.urlsplit(self.path).path
            fx.requests.append(("GET", path))
            if path in ("/", "/index.html"):
                self._send(fx.html, "text/html; charset=utf-8")
            elif path == "/api/state":
                if fx.hang:
                    # A real request that never answers: the page's own 4 s
                    # deadline is the thing under test, so this must stay open.
                    for _ in range(240):
                        if not fx.hang:
                            break
                        time.sleep(0.1)
                self._send(json.dumps(fx.state).encode("utf-8"))
            else:
                self._send(b'{"ok":true}')

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = {}
            if length:
                try:
                    body = json.loads(self.rfile.read(length) or b"{}")
                except ValueError:
                    body = {}
            path = urllib.parse.urlsplit(self.path).path
            fx.requests.append(("POST", path))
            st = fx.state
            if path == "/api/promote":
                self._send(b'{"ok":true,"promoted":%s}'
                           % (b"true" if fx.promote() else b"false"))
                return
            if path == "/api/hang":
                fx.hang = True
            elif path == "/api/unhang":
                fx.hang = False
            elif path == "/api/fail-settings":
                fx.fail_settings = True
            elif path == "/api/unfail-settings":
                fx.fail_settings = False
            elif path == "/api/settings" and fx.fail_settings:
                # A server that refuses the change: fetch().ok is false, which is
                # the branch the page reports as Failed.
                self._send(b'{"ok":false,"error":"refused"}', status=500)
                return
            elif path == "/api/settings":
                sess = st.setdefault("session", {})
                cur = sess.get("settings") or {}
                cur.update(body)
                sess["settings"] = cur
            elif path == "/api/hosts":
                hosts = st.setdefault("hosts", [])
                act = body.get("action")
                if act == "delete":
                    st["hosts"] = [h for h in hosts if h.get("id") != body.get("id")]
                elif act == "update":
                    for h in hosts:
                        if h.get("id") == body.get("id"):
                            h.update(body)
                elif act == "add":
                    hosts.append({"id": "new-host", "alias": body.get("alias"),
                                  "address": body.get("address")})
            elif path == "/api/foreground":
                fg = st.setdefault("foreground", {})
                if body.get("action") == "approve":
                    st["foreground"] = {"mode": "active", "agent": fg.get("agent"),
                                        "app": "This Mac", "approval": "ask",
                                        "requiresHuman": True, "timeoutMs": 120000}
                elif body.get("action") == "stop":
                    st["foreground"] = {"mode": "idle", "app": "This Mac", "approval": "ask",
                                        "requiresHuman": True, "timeoutMs": 120000}
            self._send(b'{"ok":true}')

        def log_message(self, *a):
            pass

    return Handler


class QuietServer(http.server.ThreadingHTTPServer):
    """A fixture server that does not shout when the page abandons a request.

    The hang case aborts /api/state at 4 s on purpose; the socket then resets
    while the handler is reading, and stock ThreadingHTTPServer prints a
    traceback for it. Real errors still print.
    """
    daemon_threads = True

    def handle_error(self, request, client_address):
        error = sys.exc_info()[1]
        if isinstance(error, (ConnectionResetError, BrokenPipeError)):
            return
        super().handle_error(request, client_address)


class Server:
    def __init__(self, html):
        self.fx = Fixture(html)
        handler = make_handler(self.fx)
        self.httpd = QuietServer(("127.0.0.1", 0), handler)
        self.httpd.daemon_threads = True
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *a):
        self.fx.hang = False
        self.httpd.shutdown()
        self.httpd.server_close()


# --------------------------------------------------------------------------
# running one case
# --------------------------------------------------------------------------
def run_case(html, case):
    """One fresh document, one WKWebView, the case's stages in order."""
    stages = case["stages"]
    payload = []
    for item in stages:
        js, wait = (item, 0) if isinstance(item, str) else item
        payload.append({"js": js, "waitMs": int(wait)})
    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, "stages-%s.json" % case["name"])
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(payload, fh)

    with Server(html) as server:
        server.fx.state = pick(case["fixture"])
        server.fx.queue = [pick(q) for q in case.get("queue", [])]
        width, height = case.get("size", (380, 700))
        started = time.time()
        proc = subprocess.run([PROBE, str(server.port), str(width), str(height), path],
                              capture_output=True, text=True, timeout=180)
        elapsed = time.time() - started

    st, logs, timeout = {}, {}, False
    for line in proc.stdout.splitlines():
        if "\t" not in line:
            continue
        tag, body = line.split("\t", 1)
        if tag.startswith("STAGE"):
            try:
                st[int(tag[5:])] = json.loads(body)
            except ValueError:
                st[int(tag[5:])] = {"__raw": body}
        elif tag.startswith("LOG"):
            try:
                logs[int(tag[3:])] = json.loads(body)
            except ValueError:
                logs[int(tag[3:])] = []
        elif tag == "TIMEOUT":
            timeout = True
    return {"stages": st, "logs": logs, "timeout": timeout, "elapsed": elapsed,
            "stdout": proc.stdout, "stderr": proc.stderr[-2000:]}


def main(argv):
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("ref")
    ap.add_argument("--only", default="", help="comma separated probe ids")
    ap.add_argument("--dump", default="", help="comma separated case names: print raw stages, no verdicts")
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--json-out", default="")
    args = ap.parse_args(argv[1:])

    before = fingerprint()
    if FX is None:
        print("BLOCKED fixtures: h0's %s cannot be imported (%s)" % (FIXTURE_SOURCE, FIXTURE_IMPORT_ERROR))
        return 1
    if not os.path.exists(PROBE):
        print("BLOCKED instrument: %s is not built (run sh scripts/ui-verify/probes/probes.sh)" % PROBE)
        return 1

    html, meta = resolve(args.ref)
    wanted = [c.strip() for c in args.dump.split(",") if c.strip()]
    cases = CASES if not wanted else [c for c in CASES if c["name"] in wanted]
    missing = [w for w in wanted if w not in [c["name"] for c in CASES]]
    if missing:
        print("BLOCKED case: no such case %s" % ", ".join(missing))
        return 1

    print("instrument %s" % " ".join("%s=%s" % (k, v) for k, v in sorted(before.items())))
    print("ref %s: %s" % (meta["ref"], meta["what"]))
    print("  commit %s, %d bytes, sha256 %s"
          % ((meta["commit"] or "none")[:12], len(html.encode("utf-8")),
             hashlib.sha256(html.encode("utf-8")).hexdigest()[:16]))
    print("  engine WKWebView (real WebKit), 380pt wide, %d cases, fixtures from %s (%s)"
          % (len(cases), os.path.relpath(FIXTURE_SOURCE, ROOT) if FIXTURE_SOURCE else "?",
             hashlib.sha256(open(FIXTURE_SOURCE, "rb").read()).hexdigest()[:8]
             if FIXTURE_SOURCE and os.path.exists(FIXTURE_SOURCE) else "?"))
    print("")

    env = {}
    for case in cases:
        result = run_case(html, case)
        env[case["name"]] = result
        if wanted:
            print("== %s (%.1fs%s)" % (case["name"], result["elapsed"],
                                       ", TIMEOUT" if result["timeout"] else ""))
            for i in sorted(result["stages"]):
                print("-- stage %d: %s" % (i, json.dumps(result["stages"][i], indent=1)))
            for i in sorted(result["logs"]):
                print("-- log %d: %s" % (i, json.dumps(result["logs"][i])))
            if result["stderr"].strip():
                print("-- stderr: %s" % result["stderr"].strip()[:800])
    if wanted:
        return 0

    if args.repeat > 1:
        first = verdicts(env, args.only, quiet=True)
        for n in range(args.repeat - 1):
            env2 = {}
            for case in CASES:
                env2[case["name"]] = run_case(html, case)
            second = verdicts(env2, args.only, quiet=True)
            if first != second:
                print("NON-DETERMINISTIC between run 1 and run %d" % (n + 2))
                for a, b in zip(first, second):
                    if a != b:
                        print("  run1 %s\n  run2 %s" % (a, b))
                return 2
        env = env2 if args.repeat > 1 else env

    verdicts(env, args.only, quiet=False)
    after = fingerprint()
    if after != before:
        moved = sorted(k for k in set(before) | set(after) if before.get(k) != after.get(k))
        print("INSTRUMENT CHANGED MID-RUN (%s): this verdict is void, rerun when the gate is "
              "quiescent" % ", ".join(moved))
        return 3
    print("instrument stable for the whole run (%d files hashed before and after)" % len(before))
    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as fh:
            json.dump({k: {"stages": v["stages"], "logs": v["logs"]} for k, v in env.items()},
                      fh, indent=1, sort_keys=True)
    return 0


def verdicts(env, only, quiet=False):
    wanted = [c.strip() for c in only.split(",") if c.strip()]
    lines, passed, failed = [], 0, 0
    for probe in PROBES:
        if wanted and probe["id"] not in wanted:
            continue
        try:
            ok, reason = probe["check"](env)
        except CHECKS_MODULE.Missing as exc:
            ok, reason = False, "no measurement: %s" % exc
        except Exception as exc:                       # a bug in a check, not in the page
            ok, reason = False, "probe could not measure: %s: %s" % (type(exc).__name__, exc)
        reason = " ".join(str(reason or "").split())
        if ok:
            passed += 1
            line = "PASS %s" % probe["id"]
        else:
            failed += 1
            line = "FAIL %s %s" % (probe["id"], reason)
        lines.append(line)
        if not quiet:
            print(line, flush=True)
    if not quiet:
        print("%d pass, %d fail" % (passed, failed))
        if not wanted:
            groups = {"K": [], "I": [], "B": []}
            for probe in PROBES:
                groups[probe.get("cls", "I")].append(probe["id"])
            red = [l.split()[1] for l in lines if l.startswith("FAIL")]
            def tally(key):
                ids = groups[key]
                return "%d/%d fail" % (len([i for i in ids if i in red]), len(ids)) if key != "I"                     else "%d/%d pass" % (len([i for i in ids if i not in red]), len(ids))
            print("known-broken (K, must all fail on HEAD): %s   invariants (I, must all pass): %s   "
                  "board defects (B, fail until fixed): %s"
                  % (tally("K"), tally("I"), tally("B")))
    return lines


# --------------------------------------------------------------------------
# quiescence: a verdict from an instrument that is being edited is not a verdict
# --------------------------------------------------------------------------
GATE_FILES = ["probes.py", "cases.py", "checks.py", "probe.swift"]
# The built driver is an artefact, so it lives in the output root rather than
# beside the source - but it is still part of what judges, so it is still hashed.
GATE_BINARY = ("probe", PROBE)


def fingerprint():
    out = {}
    pairs = [(name, os.path.join(HERE, name)) for name in GATE_FILES]
    pairs.append(GATE_BINARY)
    for name, path in pairs:
        if os.path.exists(path):
            with open(path, "rb") as fh:
                out[name] = hashlib.sha256(fh.read()).hexdigest()[:10]
    return out


# the case table and the probe table live beside this file
import cases as CASES_MODULE          # noqa: E402
import checks as CHECKS_MODULE        # noqa: E402
CASES = CASES_MODULE.CASES
PROBES = CHECKS_MODULE.PROBES

if __name__ == "__main__":
    sys.exit(main(sys.argv))
