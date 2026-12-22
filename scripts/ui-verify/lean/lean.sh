#!/bin/sh
# ===========================================================================
# dz UI leanness (a1b) -- one table per ref, so "much leaner" is a number.
#
#   sh scripts/ui-verify/lean/lean.sh HEAD            measure the "before" ref
#   sh scripts/ui-verify/lean/lean.sh work            measure the page on disk
#   sh scripts/ui-verify/lean/lean.sh compare         HEAD vs work, delta per row
#   sh scripts/ui-verify/lean/lean.sh compare A B     any two refs, delta = B - A
#   sh scripts/ui-verify/lean/lean.sh list TAG [REF]  dump the set behind a row;
#                                                  TAG is px, classes, built,
#                                                  dead, colours, css-bodies,
#                                                  js-shapes, js-px, font-size,
#                                                  gap or border-radius
#
# The counting lives in lean.py, next to this file; this script only decides
# what a ref is and hands it over.
#
# REFS
#   HEAD or any git revision  ->  git show <rev>:dz/<file>
#   work                      ->  dz/index.html from the working tree - a GENERATED
#                                 file, so run sh scripts/build-ui.sh first (it
#                                 runs scripts/gen-index-html.py) or this measures
#                                 the last build.
#                                 MenuUI.swift and AppDelegate.swift always come
#                                 from the working tree. To measure some other
#                                 page as "work", point UI_CANDIDATE at it.
#   The output carries no timestamp, no absolute path and no temporary name: the
#   same tree measured twice prints the same bytes.
#   The temporary copies this script makes go to the scratch output root
#   (.agents/tmp/verify/lean, override with UI_VERIFY_OUT), not into the checkout.
#
# METHOD -- every row is a count of something you can go and look at.  Nothing
# is estimated, sampled, weighted or rolled into an index.  "distinct" = how
# many different values, "occurrences" = how many times they appear.
#
#   lines        index.html / MenuUI.swift / AppDelegate.swift: lines of text,
#                which is what wc -l says (all three end with a newline).
#   css rules    leaf declaration blocks "selector{...}" inside <style> (all
#                <style> blocks are concatenated, as are all <script> blocks, so
#                a rewrite that splits the CSS in two is still measured whole).  An
#                at-rule wrapper (@supports{...}) is not a rule itself; the
#                blocks nested inside it are counted.
#   css classes  distinct class names in CSS selector text (".name"), once each.
#   built by js  of those, the ones <script> also puts into the DOM: the name
#                appears there as a whole string literal (el()/button() class
#                arguments, .className=, classList.add/toggle, class="...").
#   never built  defined minus built minus the classes in the page's own markup:
#                CSS that no code can reach.
#   px           every Npx / -Npx / .Npx that is a declaration value (custom
#                properties included), so ".5px" and "-3px" are real values.
#                The "a1 selector" row repeats the count with the narrower
#                pattern a1 and a4 used -- integer part required, so ".5px" and
#                ".2px" vanish (7 occurrences of the hairline width).  It is
#                kept so their 31/133 and 30/132 stay comparable with this
#                table; a4 additionally dropped the negative, one value less.
#   font-size    the value of every font-size declaration.  The font shorthand
#                row is the size slot of every "font:" declaration ("inherit"
#                counts as its own value).  gap / border-radius: that property
#                only.  Values are taken as written, whitespace collapsed.
#   colour       hex (#rgb/#rrggbb) and rgb()/rgba()/hsl()/hsla() written inline
#                in a declaration value -- not var(--token), and not a system
#                colour (CanvasText, Canvas, -webkit-focus-ring-color).  Colour
#                keywords (transparent, currentColor, white, ...) are their own
#                row: a keyword is not the same sin as a hex code.
#   js decls     bindings <script> introduces: "function NAME(" plus
#                "const|let|var NAME", at any depth.  "distinct names" counts a
#                name once however many functions declare it; "bindings (raw)"
#                counts every declaration site; loop headers -- for (const x of
#                ...) / for (let i = ...) -- are left out of the distinct count,
#                because they name an iteration, not the program.
#   comments     whole-line comments only, in the syntax of the region they sit
#                in (CSS block comments, JS //, Swift //).  A trailing comment
#                after code is not counted and a blank line never is.
#   duplicated idioms -- three counts, one method for every ref:
#     (1) css identical rule bodies: each leaf rule body normalised (whitespace
#         collapsed, trailing semicolon dropped) and grouped; the number of
#         groups with 2 or more members, and the excess members (members minus
#         one per group).
#     (2) css property:value pairs: each declaration normalised to its
#         (property, value) pair and grouped; pairs appearing 2 or more times,
#         and the excess occurrences.
#     (3) js line shapes: each non-blank, non-comment script line rewritten to
#         a shape (string literal -> "S", number -> N, identifier -> I,
#         whitespace collapsed) and grouped; groups with 2 or more members, and
#         the excess lines.  A shape with no identifier and no literal ("}",
#         ");") is punctuation, not an idiom, and is not counted.
#   delta        B - A, printed with an explicit sign; 0 means identical.
#
# WHAT THIS REPRODUCES FROM a1 @5309ac1
#   1038 index.html lines .... reproduced
#   109 css rules ............. reproduced (leaf declaration blocks)
#   156 js declarations ....... reproduced ("decls distinct names")
#   31 px values / 133 ........ reproduced by the "px (a1 selector)" rows
#   64 css classes ............ NOT reproduced: the file has 65 distinct class
#                               names.  "lean.sh list classes" prints all 65
#                               and none is a duplicate, a pseudo-element or a
#                               keyword.  The nearest readings that would drop
#                               one are 62 (only classes the page builds), 63
#                               (drop the one-letter .k/.v) and 56 (a selector
#                               regex that misses compound selectors such as
#                               body.about) -- none of them is 64.  So 64 was
#                               a miscount by one, not a different definition.
# ===========================================================================
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../.." && pwd)
out_root=${UI_VERIFY_OUT:-$root/.agents/tmp/verify}
export PYTHONDONTWRITEBYTECODE=1
engine=$here/lean.py

if [ ! -f "$engine" ]; then
  printf 'lean.sh: engine missing next to this script: %s\n' "$engine" >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  printf 'lean.sh: python3 not found on PATH\n' >&2
  exit 2
fi

usage() {
  awk 'NR >= 3 && NR <= 11 && /^#/ { sub(/^# ?/, ""); print }' "$0" >&2
  exit 2
}

[ $# -ge 1 ] || usage

tmp="$out_root/lean/.run.$$"
mkdir -p "$tmp"

cleanup() {
  case $tmp in
    "$out_root"/lean/.run.*) rm -rf "$tmp" ;;
  esac
}
trap cleanup EXIT INT HUP TERM

# extract REF DIR -- put the three files in DIR and a one-word page-source tag
extract() {
  _ref=$1
  _dir=$2
  mkdir -p "$_dir"
  if [ "$_ref" = work ]; then
    if [ -n "${UI_CANDIDATE:-}" ] && [ -f "${UI_CANDIDATE}" ]; then
      cp "${UI_CANDIDATE}" "$_dir/index.html"
      printf candidate > "$_dir/page"
    else
      cp "$root/dz/index.html" "$_dir/index.html"
      printf worktree > "$_dir/page"
    fi
    cp "$root/dz/MenuUI.swift" "$_dir/MenuUI.swift"
    cp "$root/dz/AppDelegate.swift" "$_dir/AppDelegate.swift"
  else
    for _f in index.html MenuUI.swift AppDelegate.swift; do
      if ! git -C "$root" show "$_ref:dz/$_f" > "$_dir/$_f" 2>/dev/null; then
        printf 'lean.sh: ref %s has no dz/%s\n' "$_ref" "$_f" >&2
        exit 2
      fi
    done
    printf git > "$_dir/page"
  fi
}

case $1 in
  compare)
    a=HEAD
    b=work
    if [ $# -ge 2 ]; then a=$2; fi
    if [ $# -ge 3 ]; then b=$3; fi
    extract "$a" "$tmp/a"
    extract "$b" "$tmp/b"
    python3 "$engine" compare "$a" "$tmp/a" "$b" "$tmp/b"
    ;;
  list)
    [ $# -ge 2 ] || usage
    tag=$2
    r=HEAD
    if [ $# -ge 3 ]; then r=$3; fi
    extract "$r" "$tmp/a"
    python3 "$engine" list "$tag" "$r" "$tmp/a"
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    r=$1
    extract "$r" "$tmp/a"
    python3 "$engine" one "$r" "$tmp/a"
    ;;
esac
