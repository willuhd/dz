#!/usr/bin/env python3
"""Build dz/index.html from dz/ui/panel.html + dz/ui/ui.css + dz/ui/ui.js.

The panel ships as ONE page document, and that is not an accident: the app serves
one document (MCPServer answers "/" and MenuUI loads index.html out of the bundle),
and every instrument that judges the page - the probe gate, the pod test, the render
harness - loads exactly one document too. So the three sources are the thing a
person reads and diffs, and this script inlines them back into the single file that
is actually served.

Who runs it, exactly - the previous version of this comment said "build.sh runs it",
and there is no build.sh in this repository, which is how the page shipped stale:

  * scripts/build-ui.sh generates and then re-checks. That is the command a person runs.
  * The Xcode target "dz" has a "Generate dz/index.html" shell-script phase that runs
    scripts/build-ui.sh before its Resources phase, so a build regenerates the page
    before the bundle is assembled. Nothing else in this repo is run by CI: if that
    phase is removed, nothing else regenerates the page, and the app keeps serving
    whatever bytes are committed here.
  * --check writes nothing and exits 1 when dz/index.html is not what the three
    sources describe, and 2 when the sources cannot be built at all. That is the
    gate: a stale page is a completely valid page, so the only way to catch one is
    to compare bytes.

How the inlining works: dz/ui/panel.html carries the tags a browser would fetch -

    <link rel="stylesheet" href="ui.css">
    <script src="ui.js"></script>

- and each is replaced, literally and once, by

    <style>\n<contents of ui.css></style>
    <script>\n<contents of ui.js></script>

so every byte outside those two tags is copied through untouched. The source also
glues the neighbouring tags exactly where the generated document glues them
(</style></head><body>, </script></body></html>), which keeps the substitution a
single literal and the output exactly as long as the sources.

The generated page's first line is a comment saying it is generated and from what:
that comment REPLACES the source's own one-line banner. Exactly one line, because
everything else is copied through - so the banner has to be one complete comment on
line 1 and the doctype has to be line 2. A two-line banner leaves its tail in front
of <!DOCTYPE html>, and then the doctype is ignored: WebKit reports compatMode
BackCompat with document.doctype null and paints the tail as the panel's first text.
That shipped once with this script green, so check_banner() now refuses it.

The page also loads NOTHING but itself, and that is checked here rather than hoped
for. The page document is the only resource: no second fetch, no @import, no url()
pointing at a file, because a bundle that ships index.html alone would silently serve
a panel with no stylesheet. So this script refuses an @import or an external url() in
the stylesheet (including a <style> block written in the markup), and refuses any
src/href/srcset/poster/background in the markup - outside the two tags it consumes -
that is not a data: URI or a #fragment. What it does not look at is JavaScript:
ui.js calls fetch() on the local daemon's /api/ endpoints, which is the app talking
to itself, not the page loading a resource.

Refuses rather than writing a damaged page: a missing, unreadable, non-UTF-8 or
empty input, a source that no longer carries exactly one of the two tags, a banner
that is not exactly one line, a doctype that is not line 2, a stylesheet/script that
would close its own block early, or anything that would make the page fetch a second
file. On refusal the output file is left exactly as it was.

Exit codes, because a caller has to tell three things apart: 0 the page on disk is
what the sources build (or the write succeeded), 1 STALE - the sources are fine and
the page on disk is not them, 2 REFUSED - the sources could not be turned into a page
at all. Neither 1 nor 2 writes anything when --check is given.

Idempotent: the output is a function of the three inputs and nothing else.

    sh scripts/build-ui.sh                       # generate, then verify
    python3 scripts/gen-index-html.py            # write dz/index.html
    python3 scripts/gen-index-html.py --check    # 0 fresh, 1 stale, 2 refused
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UI_DIR = os.path.join(ROOT, "dz", "ui")
OUT = os.path.join(ROOT, "dz", "index.html")

# The markup source is panel.html, not index.html: the target adds all of dz/ by
# folder synchronization, so every file under dz/ becomes a bundle resource, and a
# second resource named index.html is the same leaf name
# Bundle.main.path(forResource: "index", ofType: "html") resolves for the shipped
# page. Two resources with one leaf name is an ambiguous copy at best and the wrong
# document at worst.
MARKUP = "panel.html"
STYLESHEET = "ui.css"
SCRIPTFILE = "ui.js"

LINK = '<link rel="stylesheet" href="ui.css">'
SCRIPT = '<script src="ui.js"></script>'
STYLE_OPEN = "<style>\n"
SCRIPT_OPEN = "<script>\n"
NOTICE = ("<!-- GENERATED PAGE - do not edit. dz/index.html is built by scripts/gen-index-html.py from "
          "dz/ui/panel.html + dz/ui/ui.css + dz/ui/ui.js; edit those three and run sh scripts/build-ui.sh. -->")


class Refused(Exception):
    """A refusal: say why, write nothing."""


def read_text(path, what):
    if not os.path.isfile(path):
        raise Refused("%s: no such file (%s)" % (what, path))
    with open(path, "rb") as fh:
        raw = fh.read()
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        raise Refused("%s: not UTF-8 (%s)" % (what, e))
    if not text.strip():
        raise Refused("%s is empty (%s)" % (what, path))
    return text


def snippet(text, at, limit=88):
    """The line around an offset, for a refusal message."""
    start = text.rfind("\n", 0, at) + 1
    end = text.find("\n", at)
    line = text[start:end if end >= 0 else len(text)].strip()
    return line if len(line) <= limit else line[:limit] + "..."


def line_of(text, at):
    return text.count("\n", 0, at) + 1


def one_line_banner(first):
    """None when 'first' is exactly one complete HTML comment, else the reason."""
    if first.endswith("\r"):
        return "it ends with a carriage return, so the file uses CRLF line endings"
    if not first.startswith("<!--"):
        return "it does not start with '<!--'"
    if not first.endswith("-->"):
        return "it does not end with '-->', so the comment is not the whole line"
    body = first[len("<!--"):-len("-->")]
    for seq in ("<!--", "-->", "--!>"):
        if seq in body:
            return "it carries %s inside the comment" % repr(seq)
    return None


def closer_note(lines):
    """Where the banner really ends, when it opens on line 1 but does not close there."""
    if not (lines and lines[0].startswith("<!--")):
        return ""
    for i, line in enumerate(lines[:12]):
        if "-->" in line:
            if i == 0:
                return ""
            return (" Its first '-->' is on line %d, so the banner is %d lines long."
                    % (i + 1, i + 1))
    return " It never closes at all."


def check_banner(markup):
    """Line 1 must be one complete comment and line 2 the doctype.

    Everything but line 1 is copied through verbatim, so a banner that is not one
    line leaves its remainder in front of <!DOCTYPE html>. The HTML parser then
    ignores the doctype - WebKit reports compatMode BackCompat and
    document.doctype === null - and paints the remainder as the panel's first
    visible line of text. Both were measured with a two-line banner and this script
    green, which is why the rule is explicit instead of "starts with <!--".
    """
    lines = markup.split("\n")
    first = lines[0] if lines else ""
    why = one_line_banner(first)
    if why is not None:
        raise Refused(
            "dz/ui/%s line 1 must be the banner as exactly one comment line, and %s.%s "
            "The generator replaces that one line, so anything else is copied through in "
            "front of <!DOCTYPE html>: the doctype is then ignored (WebKit: compatMode "
            "BackCompat, document.doctype null) and the remainder is painted as the "
            "panel's first text. Make the banner one line."
            % (MARKUP, why, closer_note(lines)))
    second = lines[1] if len(lines) > 1 else ""
    if second.strip() != "<!DOCTYPE html>":
        raise Refused(
            "dz/ui/%s line 2 must be exactly '<!DOCTYPE html>', found %r. Line 1 is the "
            "banner and the generator replaces it; any other line before the doctype is a "
            "defect, because WebKit ignores a doctype that does not come first."
            % (MARKUP, second[:60]))


def check_stylesheet(text, where):
    """Refuse anything in a stylesheet that would make the page load a second file."""
    for m in re.finditer(r"@import\b", text, re.I):
        raise Refused(
            "%s loads a second stylesheet: @import at line %d (%r). The page ships as one "
            "document and fetches nothing, so a stylesheet it needs is inlined here; an "
            "import is refused, never followed, and never inlined from a path."
            % (where, line_of(text, m.start()), snippet(text, m.start())))
    for m in re.finditer(r"""url\(\s*(["']?)([^"'()]*?)\1\s*\)""", text, re.I):
        target = m.group(2).strip()
        if not local_reference(target):
            raise Refused(
                "%s fetches a file: url(%s) at line %d (%r). The page loads no subresource, "
                "so a url() may only be a data: URI or a #fragment."
                % (where, target, line_of(text, m.start()), snippet(text, m.start())))


TAG = re.compile(r"""<([a-zA-Z][-a-zA-Z0-9]*)((?:[^<>"']|"[^"]*"|'[^']*')*)>""", re.S)
ATTR = re.compile(r"""\b([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>]+))""")
FETCH_ATTRS = ("src", "href", "srcset", "poster", "background", "xlink:href", "data")


def local_reference(value):
    """True when a reference cannot make the browser open a second document."""
    v = value.strip().lower()
    return v == "" or v.startswith("#") or v.startswith("data:")


def check_markup(markup):
    """Refuse a markup reference that would load a file the bundle does not ship."""
    for tag in TAG.finditer(markup):
        name = tag.group(1).lower()
        for attr in ATTR.finditer(tag.group(2)):
            attr_name = attr.group(1).lower()
            if attr_name not in FETCH_ATTRS:
                continue
            value = (attr.group(2) or attr.group(3) or attr.group(4) or "").strip()
            if attr_name == "srcset":
                candidates = [p.strip().split()[0] if p.strip() else "" for p in value.split(",")]
                bad = [c for c in candidates if not local_reference(c)]
            else:
                bad = [] if local_reference(value) else [value]
            if bad:
                raise Refused(
                    "dz/ui/%s fetches %r: <%s %s=%r> at line %d. The page loads no "
                    "subresource, so a src/href/srcset/poster/background may only be a "
                    "data: URI or a #fragment."
                    % (MARKUP, bad[0], name, attr_name, value,
                       line_of(markup, tag.start())))


def build(ui_dir):
    """Return the page the three sources describe, or raise Refused."""
    markup = read_text(os.path.join(ui_dir, MARKUP), "dz/ui/" + MARKUP)
    css = read_text(os.path.join(ui_dir, STYLESHEET), "dz/ui/" + STYLESHEET)
    js = read_text(os.path.join(ui_dir, SCRIPTFILE), "dz/ui/" + SCRIPTFILE)

    for tag, what in ((LINK, "dz/ui/" + MARKUP), (SCRIPT, "dz/ui/" + MARKUP)):
        n = markup.count(tag)
        if n != 1:
            raise Refused("%s carries %d of %r, expected exactly 1" % (what, n, tag))
    if "<!DOCTYPE html>" not in markup:
        raise Refused("dz/ui/%s has no <!DOCTYPE html>: it is not a page" % MARKUP)
    if "</style" in css.lower():
        raise Refused("dz/ui/%s contains a </style sequence, which would close the inlined block early"
                      % STYLESHEET)
    if "</script" in js.lower():
        raise Refused("dz/ui/%s contains a </script sequence, which would close the inlined block early"
                      % SCRIPTFILE)

    check_banner(markup)
    check_stylesheet(css, "dz/ui/" + STYLESHEET)
    for style in re.finditer(r"<style[^>]*>(.*?)</style>", markup, re.S | re.I):
        check_stylesheet(style.group(1), "dz/ui/%s <style> block" % MARKUP)
    # The two tags above are the two the page would fetch, and they are consumed
    # here; every reference left in the markup must be local.
    check_markup(markup.replace(LINK, "").replace(SCRIPT, ""))

    page = markup.replace(LINK, STYLE_OPEN + css + "</style>", 1)
    page = page.replace(SCRIPT, SCRIPT_OPEN + js + "</script>", 1)

    first, newline, rest = page.partition("\n")
    if not first.startswith("<!--"):
        raise Refused("dz/ui/%s line 1 is not a banner this script can replace" % MARKUP)
    page = NOTICE + newline + rest

    if LINK in page or SCRIPT in page:
        raise Refused("a tag survived the substitution: the page would still fetch a file")
    if not page.startswith(NOTICE + "\n<!DOCTYPE html>\n"):
        raise Refused("the page does not open with its notice and then <!DOCTYPE html>: "
                      "the doctype would be ignored and the browser would run in quirks mode")
    if "\n" in NOTICE:
        raise Refused("the notice must be one line")
    if not page.rstrip().endswith("</html>"):
        raise Refused("the page does not end with </html>: it is truncated")
    return page


def summary(ui_dir, page):
    bits = []
    for name in (MARKUP, STYLESHEET, SCRIPTFILE):
        path = os.path.join(ui_dir, name)
        with open(path, "rb") as fh:
            n = fh.read().count(b"\n")
        bits.append("%s %d lines" % (name, n))
    return "%s -> dz/index.html %d lines, %d bytes" % (
        " + ".join(bits), page.count("\n"), len(page.encode("utf-8")))


def first_difference(have, want):
    """The 1-based line where two byte strings stop agreeing."""
    a = have.split(b"\n")
    b = want.split(b"\n")
    for i in range(min(len(a), len(b))):
        if a[i] != b[i]:
            return str(i + 1)
    return str(min(len(a), len(b)) + 1) if len(a) != len(b) else "none"


def main(argv):
    ap = argparse.ArgumentParser(add_help=True, description="Inline dz/ui/* into dz/index.html.")
    ap.add_argument("--ui-dir", default=UI_DIR,
                    help="directory holding %s, %s, %s" % (MARKUP, STYLESHEET, SCRIPTFILE))
    ap.add_argument("--out", default=OUT, help="the page to write (default: dz/index.html)")
    ap.add_argument("--check", action="store_true", help="write nothing; exit 1 if --out is out of date")
    ap.add_argument("--quiet", action="store_true", help="print nothing on success")
    args = ap.parse_args(argv)

    try:
        page = build(args.ui_dir)
    except Refused as e:
        sys.stderr.write("gen-index-html: REFUSED: %s\n" % e)
        if not args.check:
            sys.stderr.write("gen-index-html: %s was not written\n" % args.out)
        return 2   # not 1: 1 means "the sources are fine, the page is not"

    data = page.encode("utf-8")
    rel = os.path.relpath(args.out, ROOT)

    if args.check:
        try:
            with open(args.out, "rb") as fh:
                have = fh.read()
        except OSError as e:
            sys.stderr.write("gen-index-html: STALE: cannot read %s (%s)\n" % (args.out, e))
            sys.stderr.write("gen-index-html:   fix: python3 scripts/gen-index-html.py\n")
            return 1
        if have != data:
            sys.stderr.write("gen-index-html: STALE: %s is not the page the three sources build\n" % rel)
            sys.stderr.write(
                "gen-index-html:   on disk %d lines, %d bytes | sources build %d lines, %d bytes"
                " | first difference at line %s\n"
                % (have.count(b"\n"), len(have), data.count(b"\n"), len(data),
                   first_difference(have, data)))
            sys.stderr.write("gen-index-html:   fix: python3 scripts/gen-index-html.py"
                             "   (or: sh scripts/build-ui.sh, which generates and re-checks)\n")
            return 1
        if not args.quiet:
            sys.stdout.write("gen-index-html: %s is up to date (%s)\n" % (rel, summary(args.ui_dir, page)))
        return 0

    # write through a fixed neighbour and rename, so a half-written page is
    # impossible and the Xcode shell phase can declare the temp path as an output
    tmp = args.out + ".tmp"
    try:
        with open(tmp, "wb") as fh:
            fh.write(data)
        os.replace(tmp, args.out)
    except OSError as e:
        if os.path.exists(tmp):
            os.unlink(tmp)
        sys.stderr.write("gen-index-html: cannot write %s (%s)\n" % (args.out, e))
        return 1

    if not args.quiet:
        sys.stdout.write("gen-index-html: %s\n" % summary(args.ui_dir, page))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
