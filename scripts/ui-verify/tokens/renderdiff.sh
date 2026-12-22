#!/bin/sh
# Per state, per element, per invariant property: what two pages render differently.
#
#   sh scripts/ui-verify/tokens/renderdiff.sh <refA> <refB>
#   sh scripts/ui-verify/tokens/renderdiff.sh 5309ac1 5309ac1
#        -> verdict (a) IDENTICAL, zero rows
#   sh scripts/ui-verify/tokens/renderdiff.sh 5309ac1 somedir/u1-only.html \
#        --expect scripts/ui-verify/tokens/expect-u1.tsv
#        -> verdict (b) EXPECTED: exactly the rows the file lists, nothing else
#   sh scripts/ui-verify/tokens/renderdiff.sh 5309ac1 work
#        -> verdict (c) UNEXPECTED: whatever nobody listed
#
# "work" is the generated dz/index.html: build it first (sh scripts/build-ui.sh runs
# scripts/gen-index-html.py and re-checks), or this renders the last build.
#
# Refs are what shoot.sh takes: a git ref, "work" for dz/index.html, or a path.
# It renders both pages in the same real WebKit through every fixture state, so
# it is h0's harness used twice, not a second browser stack. Any argument it does
# not recognise goes straight through to renderdiff.py:
#
#   --expect FILE     the intended changes (expect-u1.tsv shows the format)
#   --props FILE      the property list (default: render-props.tsv)
#   --states 02,04    only the fixture states whose name starts with these
#   --match pos       pair elements by document position instead of markup path
#   --out DIR         where diff.json and diff.tsv land (default: the scratch
#                     output root, .agents/tmp/verify/tokens/... - never the tree)
#   --max-rows N      cap the printed table (the verdict and diff.json are whole)
#
# Output: one TAB-separated row per differing value,
#   state <TAB> element <TAB> property <TAB> A <TAB> B <TAB> delta
# then the counts by state and by element, then the verdict:
#   (a) identical, (b) differs only in listed rows, (c) something else.
# exit 0 = (a) or (b), 1 = (c), 2 = usage, 3 = a page cannot be rendered.
set -eu
if [ "$#" -lt 2 ]; then
  echo "usage: sh renderdiff.sh <refA> <refB> [--expect FILE] [--props FILE]" >&2
  echo "                      [--states 02,04] [--match key|pos] [--out DIR]" >&2
  echo "                      [--max-rows N]" >&2
  exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
# PYTHONDONTWRITEBYTECODE: importing h0's harness must not leave __pycache__ in
# another unit's directory.
PYTHONDONTWRITEBYTECODE=1 exec python3 "$here/renderdiff.py" "$@"
