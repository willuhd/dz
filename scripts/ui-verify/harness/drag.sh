#!/bin/sh
# One slow drag of one Settings slider, move by move.
#
#   sh scripts/ui-verify/harness/drag.sh <HEAD|work|git-ref|path.html> [options]
#
#   sh scripts/ui-verify/harness/drag.sh HEAD
#   sh scripts/ui-verify/harness/drag.sh work --row "Frame rate" --trigger push
#   sh scripts/ui-verify/harness/drag.sh HEAD --trigger refresh --expect held
#
# HEAD renders git show 5309ac1:dz/index.html (the pinned baseline is irrelevant
# here: HEAD is the page as committed), work renders dz/index.html from the
# working tree - run "sh scripts/build-ui.sh" first - and anything else is a git
# ref or a path, so a before/after pair is two runs of this same command.
#
# The page is driven by scripts/ui-verify/harness/tools/dragdrive.swift: a real WKWebView fed real NSEvents
# with the button held down, reading the page after every move. Output is the
# table (and <out>/drag-*.json) - this instrument reports, it does not gate,
# unless --expect held|lost asks it to.
#
# <out> is $UI_VERIFY_OUT/harness-drag, default .agents/tmp/verify/harness-drag.
# Nothing here writes to the tree it measures.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
exec env PYTHONDONTWRITEBYTECODE=1 python3 "$here/drag.py" "$@"
