#!/bin/sh
# dz: regenerate dz/index.html from the three sources, then refuse a stale page.
#
# The page ships as ONE document but is written as three sources; this is the command
# that folds them back together. It is what the Xcode target's "Generate dz/index.html"
# shell-script phase runs, and the only thing that keeps the bundle from shipping the
# last build instead of the sources.
#
#   sh scripts/build-ui.sh                      # generate, then verify
#   sh scripts/build-ui.sh --check              # verify only, writes nothing
#   python3 scripts/gen-index-html.py --check   # verify only, writes nothing
#
# Freshness is decided by the generator, not by mtime: --check compares the bytes on
# disk with the bytes the three sources describe, so "nothing to do" below means the
# page on disk IS the page the sources describe.
#
# The generator's exit codes are the three answers this script exists to separate:
# 0 = the page on disk is what the sources build; 1 = the page is stale; 2 = the
# sources cannot be built at all. With --check the generator's own code is returned
# (nothing is written); otherwise both failures print why and exit 1 here, because
# a build that stops has to say which of the two happened.
set -u
CHECK=0
for arg in "$@"; do
    case "$arg" in
        --check) CHECK=1 ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0 ;;
        *)
            echo "build-ui: unknown option: $arg" >&2
            exit 2 ;;
    esac
done
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PYTHONDONTWRITEBYTECODE=1
export PYTHONDONTWRITEBYTECODE
GEN="$ROOT/scripts/gen-index-html.py"
PAGE="$ROOT/dz/index.html"
PY=${PYTHON:-python3}

if ! command -v "$PY" >/dev/null 2>&1; then
    echo "build-ui: no '$PY' on PATH; install python3 or run with PYTHON=<interpreter>" >&2
    exit 1
fi
if [ ! -f "$GEN" ]; then
    echo "build-ui: missing the generator: $GEN" >&2
    exit 1
fi
if [ "$CHECK" = 1 ]; then
    exec "$PY" "$GEN" --check
fi
if [ ! -f "$PAGE" ]; then
    echo "build-ui: $PAGE does not exist: it is a generated, committed file; restore it or run" >&2
    echo "build-ui:   python3 scripts/gen-index-html.py" >&2
    exit 1
fi

"$PY" "$GEN" --check --quiet
RC=$?
case "$RC" in
0)  echo "build-ui: dz/index.html matches dz/ui/panel.html + ui.css + ui.js; nothing to do"
    exit 0 ;;
1)  ;;                                   # stale: generate below
2)  echo "build-ui: the SOURCES are refused (the reason is above), so dz/index.html" >&2
    echo "build-ui: cannot be rebuilt: fix dz/ui/* first" >&2
    exit 1 ;;
*)  echo "build-ui: the generator failed unexpectedly (exit $RC); nothing was rebuilt" >&2
    exit 1 ;;
esac

echo "build-ui: dz/index.html is stale, generating it from dz/ui/*"
if ! "$PY" "$GEN"; then
    echo "build-ui: dz/index.html was NOT written (the generator said why, above)." >&2
    echo "build-ui: run this script by hand outside the build and then build again:" >&2
    echo "build-ui:   sh scripts/build-ui.sh" >&2
    exit 1
fi
"$PY" "$GEN" --check --quiet
RC=$?
if [ "$RC" != 0 ]; then
    echo "build-ui: dz/index.html was just written and --check still fails (exit $RC);" >&2
    echo "build-ui: that is a generator bug, not a stale page" >&2
    exit 1
fi
echo "build-ui: dz/index.html regenerated and verified"
