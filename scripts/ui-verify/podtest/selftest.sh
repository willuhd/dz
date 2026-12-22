#!/bin/sh
# Does the gate actually fail? Three mutated pages, three expected verdicts.
#
#   sh scripts/ui-verify/podtest/selftest.sh HEAD          # mutate the baseline page
#   sh scripts/ui-verify/podtest/selftest.sh <path|ref>
#
# The mutated pages and their logs are output: they go to the scratch output root
# (.agents/tmp/verify/podtest/selftest by default, override with UI_VERIFY_OUT).
#
# A gate nobody has seen go red is a belief, not an instrument. Each control
# changes exactly one thing about the page and names the assertions that have
# to notice:
#
#   lie      the page reports its height + 40: the container follows the lie, so
#            the panel is no longer at the page's own measured height
#            -> A1d.* and A2.* must FAIL
#   syntax   one script with a parse error:
#            -> A1b must FAIL (console SyntaxError); the page still renders
#   nopost   postHeight() does nothing: nothing ever moves the panel off the
#            cold-open size
#            -> A1c and A2.cold-open must FAIL
#
# Prints PASS/FAIL per expectation, then a summary; exits non-zero if any
# control fails to fail.
set -u
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../../.." && pwd)
OUT_ROOT=${UI_VERIFY_OUT:-$ROOT/.agents/tmp/verify}
export UI_VERIFY_OUT="$OUT_ROOT"
export PYTHONDONTWRITEBYTECODE=1
REF=HEAD
[ $# -ge 1 ] && REF=$1
OUT="$OUT_ROOT/podtest/selftest"
mkdir -p "$OUT"
: > "$OUT/verdict.txt"

say() { printf "%s\n" "$*"; }
verdict() { printf "%s\n" "$1"; printf "%s\n" "$1" >> "$OUT/verdict.txt"; }

case "$REF" in
  HEAD) git -C "$ROOT" show 5309ac1:dz/index.html > "$OUT/base.html" || exit 3 ;;
  *)    if [ -f "$REF" ]; then cp "$REF" "$OUT/base.html"; else git -C "$ROOT" show "$REF:dz/index.html" > "$OUT/base.html" || exit 3; fi ;;
esac

python3 - "$OUT/base.html" "$OUT" <<'PY' || exit 3
import sys
src = open(sys.argv[1]).read()
out = sys.argv[2]

def inject(html, js):
    i = html.rfind("</body>")
    return html[:i] + "<script>" + js + "</script>\n" + html[i:]

cases = {
    "lie": inject(src, "window.contentHeight = function(){"
                       " var a = document.querySelector('.app');"
                       " return Math.ceil(a ? a.getBoundingClientRect().height : 0) + 40; };"),
    "syntax": inject(src, "var = ;"),
    "nopost": inject(src, "window.postHeight = function(){};"),
}
for name, html in cases.items():
    open(out + "/" + name + ".html", "w").write(html)
print("selftest: wrote", ", ".join(sorted(cases)))
PY

check_case() {
  NAME=$1
  PATTERN=$2
  RUNLOG="$OUT/$NAME.log"
  sh "$DIR/run.sh" "$OUT/$NAME.html" > "$RUNLOG" 2>&1
  CODE=$?
  FAILED=$(grep -c "^FAIL $PATTERN" "$RUNLOG" 2>/dev/null || true)
  [ -n "$FAILED" ] || FAILED=0
  if [ "$FAILED" -ge 1 ] && [ "$CODE" = 1 ]; then
    verdict "PASS selftest/$NAME  $PATTERN went red  |  $FAILED FAIL line(s) matching, run exit $CODE"
  else
    verdict "FAIL selftest/$NAME  $PATTERN should have gone red  |  $FAILED FAIL line(s) matching, run exit $CODE"
  fi
}

check_case lie     "A2\."
check_case lie     "A1d\."
check_case syntax  "A1b"
check_case nopost  "A2.cold-open"

PASSES=$(grep -c "^PASS " "$OUT/verdict.txt" 2>/dev/null || true)
[ -n "$PASSES" ] || PASSES=0
FAILS=$(grep -c "^FAIL " "$OUT/verdict.txt" 2>/dev/null || true)
[ -n "$FAILS" ] || FAILS=0
printf "SUMMARY %s controls pass, %s fail, %s checks  (base: %s)\n" "$PASSES" "$FAILS" "$((PASSES + FAILS))" "$REF"
[ "$FAILS" = 0 ] && exit 0
exit 1
