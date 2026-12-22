#!/bin/sh
# Render the dz panel page in a real WebKit and record what it looks like.
#
#   sh scripts/ui-verify/harness/shoot.sh <ref|path> <out> [--dpr 1|2] [--only a,b]
#
#   sh scripts/ui-verify/harness/shoot.sh HEAD  .agents/tmp/verify/harness/before
#   sh scripts/ui-verify/harness/shoot.sh work  .agents/tmp/verify/harness/after
#   sh scripts/ui-verify/harness/shoot.sh 5309ac1 out/baseline-2x --dpr 2
#   sh scripts/ui-verify/harness/shoot.sh 5309ac1 out/one --only 17-inputs-remote
#
# HEAD  renders git show HEAD:dz/index.html (the page as committed).
# work  renders dz/index.html from the working tree - a GENERATED file, so run
#       sh scripts/build-ui.sh first (it runs scripts/gen-index-html.py) or this
#       shoots the last build rather than the sources.
# otherwise the first argument is a git ref (5309ac1) or a path to a page, so a
# writer's candidate can be shot without touching dz/**.
#
# <out> is where the PNGs and JSON land. A relative path is resolved against the
# repository root (not the caller's current directory), so the same command
# writes to the same place from anywhere; keep it under .agents/tmp/... or pass
# an absolute path - this instrument writes nothing into the tree it measures.
#
# --dpr 2 renders the page at two device pixels per CSS pixel in a WKWebView
# with pageZoom 2, the only way to see a 0.5 px border as a one pixel line here:
# Safari cannot set devicePixelRatio and this Mac has no Retina screen. It
# measures geometry, pixels and hairlines; the input states (hover, focus,
# press, typing) belong to the --dpr 1 run, the only one with a WebDriver.
#
# One run writes one PNG per state, plus states.json (geometry, computed styles,
# the input states, the typed/editor/confirm flows, the scroll facts, the
# hairline rasterisation and the probe verdicts) and animations.json (height
# reporting and the wordmark flight).
set -eu

if [ "$#" -lt 2 ]; then
  echo "usage: sh scripts/ui-verify/harness/shoot.sh <HEAD|work|git-ref|path.html> <outdir> [--dpr 1|2] [--only a,b]" >&2
  exit 2
fi

case "$1" in
  --help|-h) sed -n '2,30p' "$0"; exit 0 ;;
esac

mode=$1
out=$2
shift 2
extra=$*

if [ -z "$mode" ]; then
  echo "shoot.sh: empty source" >&2
  exit 2
fi

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)

case "$mode" in
  HEAD|head|Head) mode=HEAD ;;
  work|WORK|Work) mode=work ;;
  *) ;;
esac

# Relative outputs are anchored to the repository root explicitly, never to
# the caller's cwd, so run.sh and a person's shell agree on where they land.
case "$out" in
  /*) ;;
  *) out="$repo/$out" ;;
esac

# shellcheck disable=SC2086
PYTHONDONTWRITEBYTECODE=1 exec python3 "$here/harness.py" --mode "$mode" --out "$out" $extra
