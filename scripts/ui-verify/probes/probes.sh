#!/bin/sh
# dz ui probes: the gate that turns "nothing was lost" into a verdict.
#
#   sh scripts/ui-verify/probes/probes.sh HEAD     # the pinned baseline, git show 5309ac1:dz/index.html
#   sh scripts/ui-verify/probes/probes.sh work     # the working-tree dz/index.html
#   sh scripts/ui-verify/probes/probes.sh <path>   # any HTML file
#   sh scripts/ui-verify/probes/probes.sh <ref>    # any git ref (git show <ref>:dz/index.html)
#
# Prints one line per probe (PASS <id> / FAIL <id> <reason>), then "N pass, M fail",
# then how many of the 14 known-broken items (known-broken.md) failed.
# Extras: --only K1,A3 (pick probes), --dump <cases> (raw measurements, no verdicts).
#
# "work" is dz/index.html as it sits on disk, and that file is GENERATED from
# dz/ui/panel.html + dz/ui/ui.css + dz/ui/ui.js by scripts/gen-index-html.py, which
# scripts/build-ui.sh runs (the Xcode "Generate dz/index.html" phase runs that, and
# nothing else does). Run it before judging the working tree, or this gate scores the
# last build, not the sources; "python3 scripts/gen-index-html.py --check" says
# whether the page on disk is stale.
#
# Nothing here writes into the checkout: the compiled probe, its module cache and
# the stage dumps land in the scratch output root, normally .agents/tmp/verify
# (override with UI_VERIFY_OUT).
set -e
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../../.." && pwd)
OUT_ROOT=${UI_VERIFY_OUT:-$ROOT/.agents/tmp/verify}
export UI_VERIFY_OUT="$OUT_ROOT"
export PYTHONDONTWRITEBYTECODE=1   # importing cases.py/checks.py must not litter the tree
BUILD="$OUT_ROOT/probes"

if [ ! -x "$BUILD/probe" ] || [ "$DIR/probe.swift" -nt "$BUILD/probe" ]; then
    echo "ui-probes: building the WKWebView instrument" >&2
    mkdir -p "$BUILD/tmp" "$BUILD/mc"
    ( cd "$DIR" && TMPDIR="$BUILD/tmp" swiftc -O -module-cache-path "$BUILD/mc" -o "$BUILD/probe" probe.swift )
fi

exec python3 "$DIR/probes.py" "$@"
