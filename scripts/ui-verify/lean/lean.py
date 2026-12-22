#!/usr/bin/env python3
# dz UI leanness -- the engine.  The method is documented in lean.sh's header;
# this file only counts.  Nothing here is estimated, sampled or weighted.

import os
import re
import sys
from collections import Counter

# CSS named colours + the two keywords that behave like one.  System colours
# (CanvasText, Canvas, -webkit-focus-ring-color) are deliberately absent: a
# semantic colour is the opposite of a raw literal.
NAMED = set("""
aliceblue antiquewhite aqua aquamarine azure beige bisque black blanchedalmond
blue blueviolet brown burlywood cadetblue chartreuse chocolate coral
cornflowerblue cornsilk crimson cyan darkblue darkcyan darkgoldenrod darkgray
darkgreen darkgrey darkkhaki darkmagenta darkolivegreen darkorange darkorchid
darkred darksalmon darkseagreen darkslateblue darkslategray darkslategrey
darkturquoise darkviolet deeppink deepskyblue dimgray dimgrey dodgerblue
firebrick floralwhite forestgreen fuchsia gainsboro ghostwhite gold goldenrod
gray green greenyellow grey honeydew hotpink indianred indigo ivory khaki
lavender lavenderblush lawngreen lemonchiffon lightblue lightcoral lightcyan
lightgoldenrodyellow lightgray lightgreen lightgrey lightpink lightsalmon
lightseagreen lightskyblue lightslategray lightslategrey lightsteelblue
lightyellow lime limegreen linen magenta maroon mediumaquamarine mediumblue
mediumorchid mediumpurple mediumseagreen mediumslateblue mediumspringgreen
mediumturquoise mediumvioletred midnightblue mintcream mistyrose moccasin
navajowhite navy oldlace olive olivedrab orange orangered orchid palegoldenrod
palegreen paleturquoise palevioletred papayawhip peachpuff peru pink plum
powderblue purple rebeccapurple red rosybrown royalblue saddlebrown salmon
sandybrown seagreen seashell sienna silver skyblue slateblue slategray
slategrey snow springgreen steelblue tan teal thistle tomato turquoise violet
wheat white whitesmoke yellow yellowgreen transparent currentcolor
""".split())

PX_ANY = re.compile(r"(?<![\w.])(-?(?:\d+(?:\.\d+)?|\.\d+))px(?![\w-])", re.I)
PX_A1 = re.compile(r"(?<![\d.])-?\d+(?:\.\d+)?px")
LIT = re.compile(r"'((?:[^'\\\n]|\\.)*)'|\"((?:[^\"\\\n]|\\.)*)\"")
HEX = re.compile(r"#[0-9a-fA-F]{3,8}(?![0-9a-fA-F])")
CFN = re.compile(r"\b(?:rgba?|hsla?)\([^)]*\)")
TOKEN = re.compile(r"-?[A-Za-z][\w-]*")


def die(msg):
    sys.stderr.write("lean.py: %s\n" % msg)
    sys.exit(2)


def read(path):
    try:
        with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
            return f.read()
    except OSError:
        die("cannot read %s" % os.path.basename(path))


def ws(s):
    return re.sub(r"\s+", " ", s).strip()


def nlines(text):
    return len(text.splitlines())


# ---------------------------------------------------------------- page parts
def split_page(html):
    """Every <style> block and every <script> block, in page order.  A rewrite
    that splits the CSS in two is still measured whole."""
    ms = re.findall(r"<style[^>]*>(.*?)</style>", html, re.S)
    mj = re.findall(r"<script[^>]*>(.*?)</script>", html, re.S)
    if not ms:
        die("index.html has no <style> block")
    if not mj:
        die("index.html has no <script> block")
    return "".join(ms), "".join(mj)


def leaf_blocks(css):
    nc = re.sub(r"/\*.*?\*/", "", css, flags=re.S)
    return re.findall(r"([^{}]*)\{([^{}]*)\}", nc)


def declarations(blocks):
    out = []
    for sel, body in blocks:
        for part in body.split(";"):
            part = part.strip()
            if not part or ":" not in part:
                continue
            prop, val = part.split(":", 1)
            out.append((sel.strip(), prop.strip(), ws(val)))
    return out


def literals(js):
    out = []
    for m in LIT.finditer(js):
        out.append(m.group(1) if m.group(1) is not None else m.group(2))
    return out


# --------------------------------------------------------------- comment lines
def comment_lines(text):
    """Whole-line comments only.  Handles // lines and /* */ blocks; a blank
    line is never a comment line, and code after a comment is not one either."""
    n = 0
    in_block = False
    for raw in text.split("\n"):
        s = raw.strip()
        if in_block:
            if s == "":
                continue
            if "*/" in raw:
                in_block = False
                if raw.split("*/", 1)[1].strip() == "":
                    n += 1
                continue
            n += 1
            continue
        if s == "":
            continue
        if s.startswith("/*"):
            if "*/" in s:
                if s.split("*/", 1)[1].strip() == "":
                    n += 1
            else:
                n += 1
                in_block = True
            continue
        if s.startswith("//"):
            n += 1
    return n


# ------------------------------------------------------------- js line shapes
def shape(line):
    s = re.sub(r"'((?:[^'\\\n]|\\.)*)'", '"S"', line)
    s = re.sub(r"\"((?:[^\"\\\n]|\\.)*)\"", '"S"', s)
    s = re.sub(r"\b\d+(?:\.\d+)?\b", "N", s)
    s = re.sub(r"[A-Za-z_$][\w$\-]*", "I", s)
    return ws(s)


# ------------------------------------------------------------------- measure
def measure(d):
    html = read(os.path.join(d, "index.html"))
    menu = read(os.path.join(d, "MenuUI.swift"))
    appd = read(os.path.join(d, "AppDelegate.swift"))
    css, js = split_page(html)
    blocks = leaf_blocks(css)
    decls = declarations(blocks)
    values = [v for (_s, _p, v) in decls]

    # classes
    css_cls = set()
    for sel, _body in blocks:
        for m in re.finditer(r"\.([A-Za-z_][\w-]*)", sel):
            css_cls.add(m.group(1))
    built = set()
    for lit in literals(js):
        for tok in lit.split():
            if tok in css_cls:
                built.add(tok)
    html_cls = set()
    for m in re.finditer(r'class="([^"]*)"', html):
        for tok in m.group(1).split():
            html_cls.add(tok)
    dead = css_cls - built - html_cls

    # px
    px_all = [m.group(0).lower() for v in values for m in PX_ANY.finditer(v)]
    px_a1 = [m.group(0) for v in values for m in PX_A1.finditer(v)]
    js_px = [m.group(0).lower() for lit in literals(js) for m in PX_ANY.finditer(lit)]

    # property values
    def pv(prop):
        return [v for (_s, p, v) in decls if p == prop]

    def d_o(items):
        return len(set(items)), len(items)

    fs = pv("font-size")
    gap = pv("gap")
    rad = pv("border-radius")
    fonts = []
    for v in pv("font"):
        m = re.search(r"(?<![\w.])(\d+(?:\.\d+)?(?:px|pt|em|rem))(?:\s*/\s*[\d.]+)?", v)
        fonts.append(m.group(1) if m else v)

    # colour literals
    hexes = [h.lower() for v in values for h in HEX.findall(v)]
    cfns = [ws(c) for v in values for c in CFN.findall(v)]
    kws = [t.lower() for v in values for t in TOKEN.findall(v) if t.lower() in NAMED]

    # js declarations
    js_no_loop = re.sub(r"for\s*\([^)]*\)", " ", js)
    fn_names = re.findall(r"\bfunction\s+([A-Za-z_$][\w$]*)\s*\(", js)
    var_nonloop = re.findall(r"\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)", js_no_loop)
    var_all = re.findall(r"\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)", js)
    js_distinct = len(set(var_nonloop) | set(fn_names))
    js_raw = len(var_all) + len(fn_names)

    # duplicated idioms
    bodies = Counter(norm_body(b) for (_s, b) in blocks if norm_body(b))
    body_groups = [k for k, c in bodies.items() if c >= 2]
    body_excess = sum(c - 1 for c in bodies.values() if c >= 2)
    pairs = Counter((p, v) for (_s, p, v) in decls)
    pair_groups = [k for k, c in pairs.items() if c >= 2]
    pair_excess = sum(c - 1 for c in pairs.values() if c >= 2)
    shapes = Counter()
    for line in js.split("\n"):
        s = line.strip()
        if not s or s.startswith("//"):
            continue
        sh = shape(line)
        if "I" not in sh and "S" not in sh:
            continue
        shapes[sh] += 1
    shape_groups = [k for k, c in shapes.items() if c >= 2]
    shape_excess = sum(c - 1 for c in shapes.values() if c >= 2)

    rows = [
        ("index.html lines", nlines(html)),
        ("MenuUI.swift lines", nlines(menu)),
        ("AppDelegate.swift lines", nlines(appd)),
        ("css: rules", len(blocks)),
        ("css: classes defined", len(css_cls)),
        ("css: classes built by js", len(built)),
        ("css: classes defined but never built", len(dead)),
        ("px: distinct values", len(set(px_all))),
        ("px: occurrences", len(px_all)),
        ("px (a1 selector): distinct values", len(set(px_a1))),
        ("px (a1 selector): occurrences", len(px_a1)),
        ("px in js string literals: distinct", len(set(js_px))),
        ("px in js string literals: occurrences", len(js_px)),
        ("font-size: distinct values", d_o(fs)[0]),
        ("font-size: occurrences", d_o(fs)[1]),
        ("font shorthand size: distinct", d_o(fonts)[0]),
        ("font shorthand size: occurrences", d_o(fonts)[1]),
        ("gap: distinct values", d_o(gap)[0]),
        ("gap: occurrences", d_o(gap)[1]),
        ("border-radius: distinct values", d_o(rad)[0]),
        ("border-radius: occurrences", d_o(rad)[1]),
        ("colour literals hex/rgb/hsl: distinct", len(set(hexes) | set(cfns))),
        ("colour literals hex/rgb/hsl: occurrences", len(hexes) + len(cfns)),
        ("colour keywords: distinct", len(set(kws))),
        ("colour keywords: occurrences", len(kws)),
        ("js: decls distinct names", js_distinct),
        ("js: decls bindings (raw)", js_raw),
        ("js: function declarations", len(fn_names)),
        ("js: variable declarations", len(var_all)),
        ("index.html comment lines", comment_lines(css) + comment_lines(js)),
        ("MenuUI.swift comment lines", comment_lines(menu)),
        ("AppDelegate.swift comment lines", comment_lines(appd)),
        ("comment lines total", comment_lines(css) + comment_lines(js)
            + comment_lines(menu) + comment_lines(appd)),
        ("dup: identical css rule bodies (groups)", len(body_groups)),
        ("dup: identical css rule bodies (excess)", body_excess),
        ("dup: repeated property:value pairs", len(pair_groups)),
        ("dup: excess occurrences of those pairs", pair_excess),
        ("dup: repeated js line shapes (groups)", len(shape_groups)),
        ("dup: excess js lines", shape_excess),
    ]
    sets = {
        "px": sorted(set(px_all), key=lambda s: (len(s), s)),
        "classes": sorted(css_cls),
        "built": sorted(built),
        "dead": sorted(dead),
        "colours": sorted(set(hexes) | set(cfns)),
        "css-bodies": ["%dx  %s" % (c, k) for k, c in bodies.most_common() if c >= 2],
        "js-shapes": ["%dx  %s" % (c, k) for k, c in shapes.most_common() if c >= 2],
        "js-px": sorted(set(js_px)),
        "font-size": sorted(set(fs)),
        "gap": sorted(set(gap)),
        "border-radius": sorted(set(rad)),
    }
    return rows, sets


def norm_body(body):
    b = ws(body)
    while b.endswith(";"):
        b = b[:-1]
    return b.strip()


# --------------------------------------------------------------------- output
def page_tag(d):
    try:
        with open(os.path.join(d, "page"), "r") as f:
            return f.read().strip()
    except OSError:
        return "?"


def show_one(label, d):
    rows, _sets = measure(d)
    w = max(len(name) for name, _v in rows)
    out = []
    out.append("dz UI leanness   ref=%s  page=%s" % (label, page_tag(d)))
    out.append("-" * w + "  " + "-" * 6)
    for name, val in rows:
        out.append("%-*s  %6d" % (w, name, val))
    sys.stdout.write("\n".join(out) + "\n")


def show_cmp(la, da, lb, db):
    ra, _ = measure(da)
    rb, _ = measure(db)
    if [n for n, _v in ra] != [n for n, _v in rb]:
        die("row sets differ between the two refs")
    w = max(len(name) for name, _v in ra)
    out = []
    out.append("dz UI leanness   %s -> %s   (delta = %s - %s)" % (la, lb, lb, la))
    out.append("ref=%s page=%s      ref=%s page=%s"
               % (la, page_tag(da), lb, page_tag(db)))
    out.append("-" * w + "  " + "-" * 6 + "  " + "-" * 6 + "  " + "-" * 6)
    for (name, a), (_n, b) in zip(ra, rb):
        d = b - a
        sign = "0" if d == 0 else ("+%d" % d if d > 0 else "%d" % d)
        out.append("%-*s  %6d  %6d  %6s" % (w, name, a, b, sign))
    sys.stdout.write("\n".join(out) + "\n")


def show_list(tag, label, d):
    _rows, sets = measure(d)
    if tag not in sets:
        die("unknown list tag %r; try one of: %s" % (tag, " ".join(sorted(sets))))
    items = sets[tag]
    sys.stdout.write("%s (%d)   ref=%s\n" % (tag, len(items), label))
    for it in items:
        sys.stdout.write("  %s\n" % it)


def main(argv):
    if len(argv) >= 3 and argv[0] == "one":
        show_one(argv[1], argv[2])
    elif len(argv) >= 5 and argv[0] == "compare":
        show_cmp(argv[1], argv[2], argv[3], argv[4])
    elif len(argv) >= 4 and argv[0] == "list":
        show_list(argv[1], argv[2], argv[3])
    else:
        die("usage: lean.py one LABEL DIR | compare LA DA LB DB | list TAG LABEL DIR")


main(sys.argv[1:])
