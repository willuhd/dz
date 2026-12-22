#!/bin/sh
# Compare two harness runs by numbers: geometry, styles, text, and pixels.
#
#   sh scripts/ui-verify/harness/compare.sh .agents/tmp/verify/harness/before \
#                                        .agents/tmp/verify/harness/after
#
# Prints only what moved, per state and per named element, and writes
# <after>/compare.json with the same information.
set -eu
if [ "$#" -ne 2 ]; then
  echo "usage: sh scripts/ui-verify/harness/compare.sh <before-dir> <after-dir>" >&2
  exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
exec python3 "$here/compare.py" "$1" "$2"
