#!/usr/bin/env python3
"""renderdiff - what two pages render differently, per state, per element, per property.

    sh scripts/ui-verify/tokens/renderdiff.sh <refA> <refB>
    sh scripts/ui-verify/tokens/renderdiff.sh <refA> <refB> --expect expect-u1.tsv
    sh scripts/ui-verify/tokens/renderdiff.sh 5309ac1 5309ac1 --states 02,04

"work" is the generated dz/index.html: build it first (scripts/build-ui.sh runs
scripts/gen-index-html.py and re-checks it). It refuses a page it cannot render as
one document, and a
generated page whose comment says "<style>" counts as one, so say so if it does.

Refs are what shoot.sh takes: a git ref (5309ac1, HEAD), "work" for
dz/index.html, or a path to any page.

It is the same instrument as shoot.sh and diffcheck.sh, not a second one: h0's
harness (one safaridriver session, real WebKit), h0's fixture states, h0's bridge
stub. Both pages are rendered through every state in the same 380x900 frame, and
every element in document order is read for the properties in render-props.tsv.
Only the values that differ are printed:

    state <TAB> element <TAB> property <TAB> A <TAB> B <TAB> delta

element is a markup path - tag.class[n] segments, from the nearest id ancestor -
so the same element has the same name on both pages while its markup path is
unchanged. delta is B - A where both values are numbers or px, "-" otherwise.

It then counts the differing rows by state and by element, and writes the same
thing as diff.json. The verdict says which of three things it found:

    (a) IDENTICAL   zero differing rows.
    (b) EXPECTED    every differing row is listed in the expectations file the
                    caller supplied, and every listed expectation fired.
    (c) UNEXPECTED  a differing row that is not listed (c1), or a listed change
                    that did not happen (c2, kind PARTIAL). No expectations file
                    means every row is by definition unlisted - that is (c1).

exit 0 = (a) or (b), 1 = (c), 2 = usage, 3 = a page cannot be rendered at all.
"""
import argparse
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
HARNESS_DIR = os.path.join(REPO, "scripts", "ui-verify", "harness")
# Outputs are scratch, never source: diff.json/diff.tsv land in the output root.
OUT_ROOT = os.environ.get("UI_VERIFY_OUT") or os.path.join(REPO, ".agents", "tmp", "verify")
sys.path.insert(0, HARNESS_DIR)
import harness as H      # the existing instrument: one Safari, one fixture server
import fixtures as FX

SCHEMA = "dz-ui-tokens/renderdiff/1"
DEFAULT_PROPS = os.path.join(HERE, "render-props.tsv")
BLOB = "dz/index.html"
VIEWPORT = (380, 900)          # the panel's width; one fixed frame for both pages
BRIDGE = "#bridge"
RECT_PROPS = ("rect.x", "rect.y", "rect.w", "rect.h")
TREE_PROP = "element"
TREE_GROUP = "E0-tree"
TEXT_PROP = "text"


class Bad(Exception):
    """A page (or an argument) that cannot be compared. Not a diff - a refusal."""


def say(line=""):
    print(line, flush=True)


# ---------------------------------------------------------------- sources
def git(*args):
    return subprocess.run(["git", "-C", REPO] + list(args), capture_output=True)


def read_source(ref):
    """ref -> (html text, meta). The same three shapes shoot.sh accepts."""
    low = ref.lower()
    path = ref if os.path.isabs(ref) else os.path.join(REPO, ref)
    looks_like_file = ref.startswith("/") or low.endswith(".html") or os.sep in ref
    if low == "work":
        p = os.path.join(REPO, BLOB)
        if not os.path.isfile(p):
            raise Bad("no %s in the working tree" % BLOB)
        raw = open(p, "rb").read()
        label, origin = "work", BLOB
    elif low == "head":
        out = git("show", "HEAD:%s" % BLOB)
        if out.returncode:
            raise Bad("git show HEAD:%s failed" % BLOB)
        raw, label, origin = out.stdout, "HEAD", "git show HEAD:%s" % BLOB
    elif looks_like_file or os.path.isfile(path):
        if not os.path.isfile(path):
            raise Bad("no page at %s" % path)
        raw = open(path, "rb").read()
        try:
            rel = os.path.relpath(path, REPO)
        except ValueError:
            rel = path
        label, origin = "file:" + rel, rel
    else:
        out = git("show", "%s:%s" % (ref, BLOB))
        if out.returncode:
            err = out.stderr.decode("utf-8", "replace").strip()
            raise Bad("git show %s:%s failed: %s" % (ref, BLOB, err))
        raw, label, origin = out.stdout, ref, "git show %s:%s" % (ref, BLOB)
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as err:
        raise Bad("%s is not UTF-8: %s" % (origin, err))
    return text, {
        "ref": ref, "label": label, "origin": origin, "bytes": len(raw),
        "sha256": hashlib.sha256(raw).hexdigest(),
    }


EXTERNAL = re.compile(r'<(?:link|script|img|iframe|source)\b[^>]*?\b(?:href|src)\s*=\s*"([^"]*)"',
                      re.I)


def structural_check(text, label, meta):
    """Can this page be rendered as one document? A problem here is a refusal, not
    a diff - a page the browser cannot parse has nothing to compare."""
    problems = []
    if text.lower().count("<html") != 1:
        problems.append("%d <html> tags" % text.lower().count("<html"))
    if text.count("</head>") != 1:
        problems.append("%d </head> markers" % text.count("</head>"))
    if text.lower().count("<body") != 1:
        problems.append("%d <body> tags" % text.lower().count("<body"))
    opens, closes = text.count("<style>"), text.count("</style>")
    if opens == 1 and closes == 1:
        css = text[text.index("<style>") + 7:text.index("</style>")]
        if css.count("{") != css.count("}"):
            problems.append("style block braces %d { / %d }"
                            % (css.count("{"), css.count("}")))
    elif opens != closes:
        problems.append("unbalanced <style> markers (%d/%d)" % (opens, closes))
    blind = [h[:60] for h in EXTERNAL.findall(text)
             if h.startswith(("http:", "https:", "//", "data:"))]
    meta["externalResources"] = blind
    if problems:
        raise Bad("%s cannot be rendered as one document: %s"
                  % (label, "; ".join(problems)))


# ---------------------------------------------------------------- the sweep
MATRIX = re.compile(r"^matrix(3d)?\(([^)]*)\)$")


def norm_matrix(value):
    m = MATRIX.match(value or "")
    if not m:
        return value
    parts = []
    for piece in m.group(2).split(","):
        try:
            parts.append("%.4f" % round(float(piece), 4))
        except ValueError:
            parts.append(piece.strip())
    return ("matrix3d(" if m.group(1) else "matrix(") + ", ".join(parts) + ")"


def sweep_js(style_props):
    return """return JSON.stringify((function(){
  var PROPS = %s;
  var num = function(v){ return Math.round(v*100)/100; };
  function sig(el){
    var c = '';
    if (typeof el.className === 'string' && el.className.trim()) {
      c = '.' + el.className.trim().split(/\\s+/).join('.');
    }
    return el.tagName.toLowerCase() + c;
  }
  function loc(el){
    var segs = [], node = el;
    while (node && node.nodeType === 1) {
      if (node.id) { segs.unshift('#' + node.id); break; }
      var s = sig(node), p = node.parentNode, k = 0, n = 0;
      if (p && p.children) {
        for (var i = 0; i < p.children.length; i++) {
          if (sig(p.children[i]) === s) { n++; if (p.children[i] === node) k = n; }
        }
      }
      if (n > 1) s += '[' + k + ']';
      segs.unshift(s);
      node = node.parentNode;
    }
    return segs.join('/');
  }
  function ownText(el){
    var t = '';
    for (var i = 0; i < el.childNodes.length; i++) {
      if (el.childNodes[i].nodeType === 3) t += el.childNodes[i].nodeValue;
    }
    return t.replace(/\\s+/g, ' ').trim().slice(0, 80);
  }
  var out = [];
  var all = document.querySelectorAll('*');
  for (var j = 0; j < all.length; j++) {
    var el = all[j], cs = getComputedStyle(el), r = el.getBoundingClientRect(), v = {};
    for (var k = 0; k < PROPS.length; k++) v[PROPS[k]] = cs.getPropertyValue(PROPS[k]);
    out.push({ i: j, tag: el.tagName, loc: loc(el), sig: sig(el),
               rendered: (r.width > 0 || r.height > 0),
               rect: [num(r.left), num(r.top), num(r.width), num(r.height)],
               text: ownText(el), style: v });
  }
  var R = window.__DZREK || {};
  var last = function(list){ return (list && list.length) ? list[list.length-1].v : null; };
  return {
    elements: out,
    bridge: { dzHeight: last(R.height), dzPermRect: last(R.perm),
              dzAboutIcon: last(R.about), installed: !!R.bridgeInstalled,
              count: ((R.height||[]).length + (R.perm||[]).length + (R.about||[]).length),
              errors: (R.errors || []).slice(0, 8),
              unhandled: (R.unhandled || []).slice(0, 8) },
    bodyClass: document.body ? document.body.className : '',
    docScrollHeight: document.documentElement.scrollHeight,
    innerWidth: innerWidth, innerHeight: innerHeight
  };
})());""" % json.dumps(list(style_props))


def r2(value):
    if isinstance(value, bool):
        return value
    if isinstance(value, float):
        return round(value, 2)
    if isinstance(value, dict):
        return {k: r2(v) for k, v in value.items()}
    if isinstance(value, list):
        return [r2(v) for v in value]
    return value


def bridge_text(value):
    """The channel's settled value: what the page last told the native side.

    "Settled", not "any": the page posts these from several call sites and some of
    them fire during load (an icon's rect is 0x0 until its image decodes) or in
    answer to the resize this instrument performs. So the capture waits for
    quiescence - images decoded, the bridge record unchanged for a few reads - and
    then compares the last value. Without that, two renders of the SAME document
    disagreed here: measured, twice, before this line was written.
    """
    if value is None:
        return "-"
    if isinstance(value, list):
        return " | ".join(sorted({json.dumps(r2(v), sort_keys=True, separators=(",", ":"))
                                  for v in value}))
    if isinstance(value, dict):
        return json.dumps(r2(value), sort_keys=True, separators=(",", ":"))
    if isinstance(value, float):
        return "%g" % round(value, 2)
    return str(value)


QUIESCE = """var R = window.__DZREK || {};
var n = (R.height || []).length + (R.perm || []).length + (R.about || []).length;
var s = window.__DZQUIET || { n: -1, still: 0 };
s.still = (s.n === n) ? s.still + 1 : 0;
s.n = n; window.__DZQUIET = s; return s.still;"""

IMAGES_DECODED = """return Array.prototype.every.call(document.images, function (i) {
  return i.complete && (i.naturalWidth > 0 || !i.currentSrc);
});"""


def wait_quiet(drv, timeout=2.0, need=3):
    """The page has stopped talking: N consecutive reads with no new bridge
    message. Cheap (one round trip each) and it is what makes "the last value"
    mean "the settled value"."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if drv.ev(QUIESCE) >= need:
                return True
        except H.HarnessError:
            return False
        time.sleep(0.02)
    return False


def wait_images(drv, timeout=1.5):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if drv.ev(IMAGES_DECODED):
                return True
        except H.HarnessError:
            return False
        time.sleep(0.02)
    return False


def nav(drv, port):
    drv.call("navigate_to_url", url="http://127.0.0.1:%d/" % port)
    try:
        drv.call("wait_for_navigation", timeout_seconds=20)
    except H.HarnessError:
        pass
    deadline = time.time() + 20
    while time.time() < deadline:
        try:
            if drv.ev("return document.readyState") == "complete":
                return
        except H.HarnessError:
            pass
        time.sleep(0.05)
    raise H.HarnessError("page never finished loading: 127.0.0.1:%d" % port)


def drive(drv, fx, port, st, sweep, session):
    """Load the fixture in a fresh document, drive the page the way h0 does, then
    read every element. Returns (sweep, notes)."""
    notes = []
    fx.state = st["state"]
    # The frame is set BEFORE the measured load, not after: a page measures itself
    # while it loads, and 5309ac1 posts dzPermRect from the perm card's rect at that
    # moment. Loading into whatever window the previous state left behind makes that
    # value depend on state order - a phantom difference the first run of this
    # instrument reported on an identical pair, so it is fixed here.
    # safaridriver cannot size a window that has no tab yet, so the very first load
    # of the session exists only to create one; it is discarded.
    if not session.get("primed"):
        nav(drv, port)
        drv.call("set_viewport_size", width=VIEWPORT[0], height=VIEWPORT[1])
        session["primed"] = True
    drv.call("set_viewport_size", width=VIEWPORT[0], height=VIEWPORT[1])
    nav(drv, port)
    if not wait_images(drv):
        notes.append("an image never decoded; captured anyway")
    if st.get("tab"):
        sel = '.tabs [data-tab="%s"]' % st["tab"]
        drv.ev("document.querySelector(%s).click(); return 1" % json.dumps(sel))
        H.frames(drv, 2)
        time.sleep(0.1)
        notes.append("click " + sel)
    known = ("click", "freeze", "wait")
    for act in st.get("actions", []):
        for key in act:
            if key not in known:
                notes.append("IGNORED action %r (this instrument does not drive it, so "
                             "both pages are compared before it)" % key)
        if "click" in act:
            drv.ev("document.querySelector(%s).click(); return 1" % json.dumps(act["click"]))
            notes.append("click %s" % act["click"])
        if "freeze" in act:
            ms = int(act["freeze"])
            drv.ev("window.__DZFREEZE_MS = %d;\n%s" % (ms, H.JS_FREEZE))
            notes.append("freeze every transition at %d ms" % ms)
        if "wait" in act:
            time.sleep(act["wait"] / 1000.0)
            notes.append("wait %d ms" % act["wait"])
    if st.get("ready"):
        try:
            H.wait_for(drv, "return (%s)" % st["ready"], st["name"], timeout=8)
        except H.HarnessError:
            notes.append("DID NOT SETTLE on the state's own ready expression (read anyway)")
    if st.get("then"):
        then = st["then"]
        fx.state = then["state"]
        try:
            drv.ev("return (%s)" % then.get("call", "refresh(true)"))
            H.frames(drv, 3)
            if then.get("ready"):
                H.wait_for(drv, "return (%s)" % then["ready"], then["ready"], timeout=8)
            time.sleep(0.15)
            notes.append("fixture changed under the open page, then %s"
                         % then.get("call", "refresh(true)"))
        except H.HarnessError:
            notes.append("DID NOT SETTLE after the live fixture change")
    for key in ("inputs", "editor", "confirm", "typed"):
        if st.get(key):
            notes.append("STATE %s: h0 describes %s here; this instrument renders the "
                         "state before that interaction" % (key, key))
    drv.call("set_viewport_size", width=VIEWPORT[0], height=VIEWPORT[1])
    time.sleep(st.get("settle_ms", 250) / 1000.0)
    if not wait_quiet(drv, timeout=2.0 if st.get("then") else 0.7):
        notes.append("the page was still posting bridge messages at capture")
    return drv.ev(sweep), notes


# ---------------------------------------------------------------- properties
def load_props(path):
    style_props, element_props, bridge_props = [], [], []
    group_of, prop_index, group_order = {}, {}, []
    for raw in open(path, encoding="utf-8"):
        line = raw.rstrip("\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) == 2:
            grp, sel, prop = "checks", parts[0], parts[1]
        elif len(parts) >= 3:
            grp, sel, prop = parts[0].strip(), parts[1].strip(), parts[2].strip()
        else:
            raise Bad("render-props: bad row %r" % line)
        if grp not in group_order:
            group_order.append(grp)
        group_of[prop] = grp
        if prop not in prop_index:
            prop_index[prop] = len(prop_index)
        if sel == BRIDGE:
            bridge_props.append(prop)
        elif prop == TEXT_PROP:
            element_props.append(prop)
        else:
            style_props.append(prop)
    if not style_props:
        raise Bad("render-props: no computed properties in %s" % path)
    for prop in RECT_PROPS:
        prop_index[prop] = len(prop_index)
        group_of[prop] = "E6-geom"
    prop_index[TREE_PROP] = -1
    group_of[TREE_PROP] = TREE_GROUP
    if TREE_GROUP not in group_order:
        group_order.insert(0, TREE_GROUP)
    return {
        "style": style_props, "element": element_props, "bridge": bridge_props,
        "group": group_of, "index": prop_index, "groups": group_order,
        "count": len(style_props) + len(element_props) + len(RECT_PROPS),
    }


# ---------------------------------------------------------------- expectations
EXPLAIN = """expectations file format (TSV, '#' comments and blank lines ignored):

    state <TAB> element <TAB> property <TAB> A <TAB> B [<TAB> note]

Each field is an fnmatch glob ('*' spans '/' too) matched against the row as
printed. A and B may be left as '*' to accept any value, and the two characters
"" mean the empty string (a row can legitimately carry one: an element's own text
goes empty when the text moves into a child). Everything else is a glob, so a
value that really is two quote characters cannot be expressed. The note is echoed
on every row the line claims, so a reviewer sees which decision owns the row. The
first line that matches claims the row; a row nothing claims is (c1), and a line
that claims no row at all is reported unmet (c2)."""


def pattern(field):
    """A field of exactly "" means the empty string; empty or * means any value.

    The token exists because a row can carry an empty value: an element's own text
    is empty once the text moves into a child element, so "B is anything" would be
    a weaker claim than the decision makes. Everything else is an fnmatch glob.
    """
    value = field.strip()
    if value == '""':
        return ""
    return value or "*"


def load_expectations(path):
    rows = []
    if not path:
        return rows
    if not os.path.isfile(path):
        raise Bad("no expectations file at %s" % path)
    for n, raw in enumerate(open(path, encoding="utf-8"), 1):
        line = raw.rstrip("\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            raise Bad("%s:%d needs at least state, element, property\n%s"
                      % (path, n, EXPLAIN))
        while len(parts) < 6:
            parts.append("*")
        rows.append({"line": n, "state": parts[0].strip(), "element": parts[1].strip(),
                     "property": parts[2].strip(), "a": pattern(parts[3]),
                     "b": pattern(parts[4]), "note": parts[5].strip(),
                     "fired": 0})
    return rows


def sanitise(value):
    return str(value).replace("\t", " ").replace("\n", " ")


def claims(exp, row):
    return (fnmatch.fnmatchcase(row["state"], exp["state"])
            and fnmatch.fnmatchcase(row["element"], exp["element"])
            and fnmatch.fnmatchcase(row["property"], exp["property"])
            and fnmatch.fnmatchcase(sanitise(row["a"]), exp["a"])
            and fnmatch.fnmatchcase(sanitise(row["b"]), exp["b"]))


# ---------------------------------------------------------------- diffing
NUM = re.compile(r"^(-?\d+(?:\.\d+)?)(px)?$")


def delta_of(a, b):
    ma, mb = NUM.match(str(a)), NUM.match(str(b))
    if not ma or not mb or (ma.group(2) or "") != (mb.group(2) or ""):
        return "-"
    d = round(float(mb.group(1)) - float(ma.group(1)), 4)
    return ("%+d" % int(d)) if d == int(d) else ("%+g" % d)


def compare(sweep_a, sweep_b, props, match):
    """-> rows, tree rows, element pairs not compared, values compared, element pairs."""
    rows = []
    a_el, b_el = sweep_a["elements"], sweep_b["elements"]
    pairs, only_a, only_b = [], [], []
    if match == "pos":
        for i in range(min(len(a_el), len(b_el))):
            pairs.append((a_el[i], b_el[i]))
        only_a = a_el[len(b_el):]
        only_b = b_el[len(a_el):]
    else:
        by_loc = {}
        for el in b_el:
            by_loc.setdefault(el["loc"], []).append(el)
        for el in a_el:
            bucket = by_loc.get(el["loc"])
            if bucket:
                pairs.append((el, bucket.pop(0)))
            else:
                only_a.append(el)
        for bucket in by_loc.values():
            only_b.extend(bucket)

    hidden = tree = 0
    for el in only_a:
        if not el["rendered"]:
            hidden += 1
            continue
        tree += 1
        rows.append({"element": el["loc"], "property": TREE_PROP, "a": el["loc"],
                     "b": "-", "delta": "-", "sig": el["sig"], "group": TREE_GROUP,
                     "order": el["i"]})
    for el in only_b:
        if not el["rendered"]:
            hidden += 1
            continue
        tree += 1
        rows.append({"element": el["loc"], "property": TREE_PROP, "a": "-",
                     "b": el["loc"], "delta": "-", "sig": el["sig"],
                     "group": TREE_GROUP, "order": 10 ** 7 + el["i"]})

    values = 0
    for ea, eb in pairs:
        if not ea["rendered"] and not eb["rendered"]:
            hidden += 1
            continue
        for prop in props["style"]:
            va, vb = ea["style"].get(prop, ""), eb["style"].get(prop, "")
            if prop == "transform":
                va, vb = norm_matrix(va), norm_matrix(vb)
            values += 1
            if va != vb:
                rows.append({"element": ea["loc"], "property": prop, "a": va, "b": vb,
                             "delta": delta_of(va, vb), "sig": ea["sig"],
                             "group": props["group"].get(prop, "?"), "order": ea["i"]})
        for prop in props["element"]:
            values += 1
            va, vb = ea[prop], eb[prop]
            if va != vb:
                rows.append({"element": ea["loc"], "property": prop, "a": va, "b": vb,
                             "delta": delta_of(va, vb), "sig": ea["sig"],
                             "group": props["group"].get(prop, "?"), "order": ea["i"]})
        for k, prop in enumerate(RECT_PROPS):
            values += 1
            va, vb = ea["rect"][k], eb["rect"][k]
            if va != vb:
                rows.append({"element": ea["loc"], "property": prop, "a": va, "b": vb,
                             "delta": delta_of(va, vb), "sig": ea["sig"],
                             "group": "E6-geom", "order": ea["i"]})
    for prop in props["bridge"]:
        values += 1
        va = bridge_text(sweep_a["bridge"].get(prop))
        vb = bridge_text(sweep_b["bridge"].get(prop))
        if va != vb:
            rows.append({"element": BRIDGE, "property": prop, "a": va, "b": vb,
                         "delta": delta_of(va, vb), "sig": BRIDGE,
                         "group": props["group"].get(prop, "?"), "order": -1})
    return rows, tree, hidden, values, len(pairs)


# ---------------------------------------------------------------- main
def rank(mapping, order=None):
    items = list(mapping.items())
    if order:
        items.sort(key=lambda kv: (order.index(kv[0]) if kv[0] in order else 999,
                                   -kv[1], kv[0]))
    else:
        items.sort(key=lambda kv: (-kv[1], kv[0]))
    return items


def main(argv):
    ap = argparse.ArgumentParser(
        prog="renderdiff.sh",
        description="per state, per element, per invariant property: what two pages "
                    "render differently.")
    ap.add_argument("a", help="the reference page: a git ref, work, or a path")
    ap.add_argument("b", help="the page to compare against it")
    ap.add_argument("--expect", default="", help="expectations file: the intended changes")
    ap.add_argument("--props", default=DEFAULT_PROPS,
                    help="property list (default: render-props.tsv)")
    ap.add_argument("--out", default="",
                    help="output directory (default work/renderdiff/<A>--vs--<B>)")
    ap.add_argument("--states", default="", help="comma separated state name prefixes")
    ap.add_argument("--match", choices=("key", "pos"), default="key",
                    help="element identity: markup path (default) or document position")
    ap.add_argument("--max-rows", type=int, default=0,
                    help="cap the printed table (never the verdict or diff.json)")
    args = ap.parse_args(argv)

    try:
        props = load_props(args.props)
        expectations = load_expectations(args.expect)
        src_a, meta_a = read_source(args.a)
        src_b, meta_b = read_source(args.b)
        structural_check(src_a, "A (%s)" % meta_a["label"], meta_a)
        structural_check(src_b, "B (%s)" % meta_b["label"], meta_b)
    except Bad as err:
        say("dz renderdiff")
        say("  REFUSED: %s" % err)
        return 3

    def bootstrap(text):
        return text.replace("</head>", "<script>" + H.JS_INJECT + "</script></head>", 1)

    html_a, html_b = bootstrap(src_a), bootstrap(src_b)
    meta_a["servedBytes"] = len(html_a.encode("utf-8"))
    meta_b["servedBytes"] = len(html_b.encode("utf-8"))

    states = list(FX.states())
    if args.states:
        keep = [k for k in args.states.split(",") if k]
        states = [s for s in states if any(s["name"].startswith(k) for k in keep)]
    if not states:
        say("dz renderdiff")
        say("  REFUSED: --states %r selects no fixture state" % args.states)
        return 2

    sweep = sweep_js(props["style"])
    lock = None
    try:
        lock = H.take_lock()
    except H.HarnessError as err:
        say("dz renderdiff")
        say("  REFUSED: %s" % err)
        return 3
    fxa = H.FixtureServer(html_a.encode("utf-8"))
    fxb = H.FixtureServer(html_b.encode("utf-8"))
    captured = {"A": {}, "B": {}}
    session = {"primed": False}
    notes, skipped, page_errors = {}, [], {}
    try:
        port_a, port_b = fxa.start(), fxb.start()
        try:
            drv = H.Safari()
        except Exception as err:
            say("dz renderdiff")
            say("  REFUSED: no browser: %s" % err)
            return 3
        try:
            for st in states:
                name = st["name"]
                for tag, fx, port in (("A", fxa, port_a), ("B", fxb, port_b)):
                    try:
                        got, why = drive(drv, fx, port, st, sweep, session)
                    except H.HarnessError as err:
                        skipped.append({"state": name, "page": tag, "why": str(err)[:300]})
                        captured[tag][name] = None
                        continue
                    captured[tag][name] = got
                    notes[name] = why
                    bad = got["bridge"]["errors"] or got["bridge"]["unhandled"]
                    if bad:
                        entry = page_errors.setdefault(tag, {}).setdefault(name, {})
                        entry["errors"] = got["bridge"]["errors"]
                        entry["unhandled"] = got["bridge"]["unhandled"]
                if captured["A"].get(name) is None or captured["B"].get(name) is None:
                    captured["A"][name] = captured["B"][name] = None
        finally:
            drv.close()
    finally:
        fxa.stop()
        fxb.stop()
        if lock is not None:
            lock.close()

    compared = [st["name"] for st in states
                if captured["A"].get(st["name"]) and captured["B"].get(st["name"])]
    if not compared:
        say("dz renderdiff")
        say("  REFUSED: no fixture state rendered on both pages")
        for s in skipped:
            say("    skipped %s [%s]: %s" % (s["state"], s["page"], s["why"]))
        return 3

    all_rows, tree_rows, hidden, values, pairs = [], 0, 0, 0, 0
    for name in compared:
        rows, tree, hid, val, prs = compare(captured["A"][name], captured["B"][name],
                                            props, args.match)
        tree_rows += tree
        hidden += hid
        values += val
        pairs += prs
        for row in rows:
            row["state"] = name
            all_rows.append(row)
    state_order = {st["name"]: i for i, st in enumerate(states)}
    all_rows.sort(key=lambda r: (state_order[r["state"]], r["order"],
                                 props["index"].get(r["property"], 999)))

    for row in all_rows:
        row["fired"] = None
        for exp in expectations:
            if claims(exp, row):
                exp["fired"] += 1
                row["fired"] = exp
                break
    unmet = [e for e in expectations if e["fired"] == 0]
    unexpected = [r for r in all_rows if r["fired"] is None]

    by_state, by_element, by_path, by_prop, by_group = {}, {}, {}, {}, {}
    for row in all_rows:
        for bucket, key in ((by_state, row["state"]), (by_element, row["sig"]),
                            (by_path, row["element"]), (by_prop, row["property"]),
                            (by_group, row["group"])):
            bucket[key] = bucket.get(key, 0) + 1

    # ---------------------------------------------------------------- report
    say("dz renderdiff")
    say("  A        : %s  (%s, %d bytes, sha256 %s)"
        % (meta_a["label"], meta_a["origin"], meta_a["bytes"], meta_a["sha256"][:12]))
    say("  B        : %s  (%s, %d bytes, sha256 %s)"
        % (meta_b["label"], meta_b["origin"], meta_b["bytes"], meta_b["sha256"][:12]))
    say("  engine   : safaridriver --mcp (real WebKit) - h0's harness, one session, "
        "one fixture server per page")
    say("  frame    : %d x %d CSS px, both pages, every state" % VIEWPORT)
    say("  states   : %d of %d compared%s"
        % (len(compared), len(states),
           "" if not skipped else "; SKIPPED: " + ", ".join(
               "%s[%s]" % (s["state"], s["page"]) for s in skipped)))
    say("  props    : %d per element (%d groups: %s) + %s + %s, identity: %s"
        % (props["count"], len(props["groups"]), " ".join(props["groups"]),
           TEXT_PROP, "+".join(props["bridge"]),
           "markup path" if args.match == "key" else "document position"))
    say("  compared : %d states, %d element pairs (%d with a box on at least one page), "
        "%d values each + %d bridge events = %d values"
        % (len(compared), pairs, pairs - hidden, props["count"],
           len(props["bridge"]) * len(compared), values))
    say("  not compared: %d of those pairs had no box on either page (a render diff "
        "has nothing to say about them)" % hidden)
    interactive = [st["name"] for st in states
                   if any(st.get(k) for k in ("inputs", "editor", "confirm", "typed"))]
    if interactive:
        say("  not driven : %s describe a hover, press or keystroke in the fixture; this "
            "instrument compares the state before that interaction (see --match, and "
            "h0's own output, for the interaction itself)" % ", ".join(interactive))
    for name in compared:
        for why in notes.get(name, []):
            if "DID NOT SETTLE" in why:
                say("  UNSETTLED: %s: %s" % (name, why))
    for tag in ("A", "B"):
        for name, err in sorted((page_errors.get(tag) or {}).items()):
            say("  PAGE ERROR in %s on %s: %s" % (tag, name, json.dumps(err)[:300]))
    for tag, meta in (("A", meta_a), ("B", meta_b)):
        if meta.get("externalResources"):
            say("  BLIND    : %s loads %d external resource(s) the fixture server "
                "answers 404 for: %s" % (tag, len(meta["externalResources"]),
                                         ", ".join(meta["externalResources"][:4])))
    say()

    shown = all_rows
    if args.max_rows and len(all_rows) > args.max_rows:
        shown = all_rows[:args.max_rows]
    say("state\telement\tproperty\tA\tB\tdelta")
    for row in shown:
        say("\t".join(sanitise(x) for x in
                      (row["state"], row["element"], row["property"],
                       row["a"], row["b"], row["delta"])))
    if len(shown) < len(all_rows):
        say("... %d more rows, all of them in diff.json and diff.tsv"
            % (len(all_rows) - len(shown)))
    say()
    say("differing rows: %d" % len(all_rows))
    if all_rows:
        say("  by state")
        for key, count in rank(by_state, [s["name"] for s in states]):
            say("    %-30s %6d" % (key, count))
        say("  by element")
        for key, count in rank(by_element):
            say("    %-30s %6d" % (key, count))
        say("  by property")
        for key, count in rank(by_prop, list(props["index"])):
            say("    %-30s %6d" % (key, count))
        say("  by group")
        for key, count in rank(by_group, props["groups"]):
            say("    %-30s %6d" % (key, count))
        if tree_rows:
            say("  %d of those rows are element identity: a markup path present on "
                "one page only, counted once, not once per property" % tree_rows)
    say()

    if args.expect:
        say("expectations: %s (%d line(s); %d of %d rows claimed; %d unmet; %d unlisted)"
            % (args.expect, len(expectations), len(all_rows) - len(unexpected),
               len(all_rows), len(unmet), len(unexpected)))
        for exp in expectations:
            say("  line %-3d %-4s %-34s %-24s %s -> %s  [%d row(s)]%s"
                % (exp["line"], "OK" if exp["fired"] else "MISS", exp["element"][:34],
                   exp["property"][:24], exp["a"], exp["b"], exp["fired"],
                   ("  # " + exp["note"]) if exp["note"] else ""))
    else:
        say("expectations: none supplied, so every differing row is by definition "
            "unlisted")
    say()

    if not all_rows:
        verdict = {"code": "a", "kind": "IDENTICAL",
                   "text": "A and B render the same: 0 differing rows across %d "
                           "states, %d elements, %d values."
                           % (len(compared), pairs, values)}
    elif not unexpected and not unmet:
        verdict = {"code": "b", "kind": "EXPECTED",
                   "text": "%d differing rows, every one of them listed in %s, and "
                           "every listed change happened." % (len(all_rows), args.expect)}
    elif not unexpected:
        verdict = {"code": "c", "kind": "PARTIAL",
                   "text": "%d differing rows, all listed, but %d listed change(s) "
                           "did not happen (unmet expectations)."
                           % (len(all_rows), len(unmet))}
    else:
        verdict = {"code": "c", "kind": "UNEXPECTED",
                   "text": "%d differing row(s) are not listed in any expectations "
                           "file%s." % (len(unexpected),
                                        "" if args.expect else " (none was supplied)")}
    say("verdict: (%s) %s - %s" % (verdict["code"], verdict["kind"], verdict["text"]))
    if unexpected and args.expect:
        say("  unlisted rows, first 10:")
        for row in unexpected[:10]:
            say("    %s\t%s\t%s\t%s -> %s"
                % (row["state"], row["element"], row["property"], row["a"], row["b"]))
        if len(unexpected) > 10:
            say("    ... and %d more" % (len(unexpected) - 10))
    if unmet:
        say("  unmet expectation(s), first 10:")
        for exp in unmet[:10]:
            say("    line %d: %s %s %s -> %s"
                % (exp["line"], exp["state"], exp["element"], exp["property"], exp["b"]))
        if len(unmet) > 10:
            say("    ... and %d more" % (len(unmet) - 10))

    def slug(meta):
        return re.sub(r"[^A-Za-z0-9._-]+", "_", meta["label"])[:60]

    out = args.out or os.path.join(OUT_ROOT, "tokens",
                                   "%s--vs--%s" % (slug(meta_a), slug(meta_b)))
    if not os.path.isabs(out):
        out = os.path.join(REPO, out)
    os.makedirs(out, exist_ok=True)
    doc = {
        "schema": SCHEMA,
        "a": meta_a, "b": meta_b,
        "engine": {"browser": "safaridriver --mcp (real WebKit)",
                   "harness": os.path.relpath(HARNESS_DIR, REPO),
                   "viewport": list(VIEWPORT), "match": args.match,
                   "props": os.path.relpath(os.path.abspath(args.props), REPO)},
        "states": {"requested": [st["name"] for st in states], "compared": compared,
                   "skipped": skipped, "stateChange": notes,
                   "pageErrors": page_errors},
        "coverage": {"elementPairs": pairs, "valuesPerElement": props["count"],
                     "values": values, "elementsNotCompared": hidden,
                     "treeRows": tree_rows,
                     "properties": {"style": props["style"], "element": props["element"],
                                    "bridge": props["bridge"], "rect": list(RECT_PROPS)}},
        "summary": {"rows": len(all_rows), "byState": by_state, "byElement": by_element,
                    "byElementPath": by_path, "byProperty": by_prop, "byGroup": by_group},
        "rows": [{"state": r["state"], "element": r["element"], "property": r["property"],
                  "a": r["a"], "b": r["b"], "delta": r["delta"],
                  "group": r["group"], "signature": r["sig"],
                  "expectedLine": (r["fired"] or {}).get("line"),
                  "expectedNote": ((r["fired"] or {}).get("note") or None)}
                 for r in all_rows],
        "expectations": {"file": args.expect or None, "lines": len(expectations),
                         "claimed": len(all_rows) - len(unexpected),
                         "unlisted": len(unexpected),
                         "unmet": [{"line": e["line"], "state": e["state"],
                                    "element": e["element"], "property": e["property"],
                                    "a": e["a"], "b": e["b"], "note": e["note"]}
                                   for e in unmet],
                         "all": [{"line": e["line"], "state": e["state"],
                                  "element": e["element"], "property": e["property"],
                                  "a": e["a"], "b": e["b"], "note": e["note"],
                                  "fired": e["fired"]} for e in expectations]},
        "verdict": dict(verdict, rows=len(all_rows), unlisted=len(unexpected),
                        unmet=len(unmet)),
        "blind": [
            "hover, focus, focus-visible and active: no fixture state drives a real "
            "pointer or keyboard focus, so rules that apply only there are never "
            "computed and never compared",
            "typing: .editor inputs are rendered empty and are never typed into, so "
            "D3's own path (a value larger than a slider max) is not measured",
            "scroll: the frame is fixed at %dx%d, so content taller than that is "
            "measured where it is clipped, not where it is scrolled to" % VIEWPORT,
            "the native window: the panel's real height clamp, the glass behind it "
            "and the display's dpr are AppKit facts a browser cannot see",
            "pixels: this compares computed values and laid-out boxes, not images; "
            "anti-aliasing, image content and sub-pixel rounding inside the same "
            "computed value are invisible",
            "elements with no box on either page are not compared, and identity is "
            "the markup path, so a renamed class reads as one element gone and one "
            "new one (use --match pos to see property deltas across that)",
            "a page that loads external CSS or JS: the fixture server answers 404, "
            "so the page is measured as it renders without them (reported as BLIND)",
            "timing: two pages are compared in the same state at the same nominal "
            "moment, but this is not a frame-by-frame animation proof; states 13 and "
            "14 freeze transitions at a fixed ms to make that comparable at all",
        ],
    }
    path = os.path.join(out, "diff.json")
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, indent=1)
        fh.write("\n")
    tsv = os.path.join(out, "diff.tsv")
    with open(tsv, "w", encoding="utf-8") as fh:
        fh.write("state\telement\tproperty\tA\tB\tdelta\n")
        for r in all_rows:
            fh.write("\t".join(sanitise(x) for x in
                               (r["state"], r["element"], r["property"],
                                r["a"], r["b"], r["delta"])) + "\n")
    say("diff.json: %s" % path)
    say("diff.tsv : %s" % tsv)
    return 0 if verdict["code"] in ("a", "b") else 1


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Bad as err:
        print("renderdiff: %s" % err, file=sys.stderr)
        sys.exit(3)
