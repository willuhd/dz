#!/bin/sh
# dz ui-verify: run the instruments that need no argument, one summary line each.
#
#   sh scripts/ui-verify/run.sh                # the page on disk (work)
#   sh scripts/ui-verify/run.sh --ref HEAD     # the pinned baseline (HEAD resolves to 5309ac1 here)
#   sh scripts/ui-verify/run.sh --ref 5309ac1  # any git ref (a page PATH drops lean)
#   sh scripts/ui-verify/run.sh --out DIR      # where logs, builds and run dirs land
#   sh scripts/ui-verify/run.sh --all          # also the 22-state shoot/compare pair and the render diff
#   sh scripts/ui-verify/run.sh --quiet        # the summary lines only
#
# What runs, and what is skipped:
#   probes    68 assertions in a real WKWebView     --ref
#   podtest   30 assertions in a real NSPopover     --ref
#   lean      leanness counts, baseline -> --ref    --ref
#   tokens    the two-page render diff              SKIPPED unless --all: it compares TWO pages
#   harness   the 22-state render harness + compare SKIPPED unless --all: it needs a destination
#
# The last two are skipped because they need a second argument, not because they
# are broken: the SKIP line carries the exact command, and --all runs them.
#
# Marks: PASS = the instrument judged and everything it gates is green.
#        FAIL = the instrument judged and something is red (a real verdict).
#        REFUSED = the instrument could not judge at all (exit 3, a usage error, a
#        crash). The baseline page is red by design - its 14 known-broken items and
#        9 board defects must fail there, and its pod test A4d fails - so
#        "run.sh --ref 5309ac1" prints FAIL for exactly those reasons.
#
# Exit code: 0 when every instrument that ran produced a verdict, 1 when one
# refused.
#
# Nothing here writes into the checkout: outputs go to .agents/tmp/verify, or
# UI_VERIFY_OUT, or --out.
set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../.." && pwd)
REF=work
ALL=0
QUIET=0
BASELINE=5309ac1

usage() {
  awk 'NR >= 3 && NR <= 28 && /^#/ { sub(/^# ?/, ""); print }' "$0" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --ref) [ $# -ge 2 ] || usage; REF=$2; shift 2 ;;
    --out) [ $# -ge 2 ] || usage; UI_VERIFY_OUT=$2; shift 2 ;;
    --all) ALL=1; shift ;;
    --quiet|-q) QUIET=1; shift ;;
    -h|--help|help) usage ;;
    *) printf 'run.sh: unknown argument %s\n' "$1" >&2; usage ;;
  esac
done

# run.sh gives HEAD one meaning for every instrument: the pinned baseline.
# (Standalone probes/podtest also map HEAD to 5309ac1; lean/harness/tokens use
# the current git HEAD, so resolve it here before handing the ref to them.)
case "$REF" in
  HEAD|head|Head) REF=$BASELINE ;;
esac

OUT_ROOT=${UI_VERIFY_OUT:-$ROOT/.agents/tmp/verify}
export UI_VERIFY_OUT="$OUT_ROOT"
export PYTHONDONTWRITEBYTECODE=1
LOGS="$OUT_ROOT/run"
mkdir -p "$LOGS" || exit 3

if [ "$QUIET" = 0 ]; then
  printf 'dz ui-verify   ref=%s   outputs=%s\n' "$REF" "$OUT_ROOT"
fi

# The page is generated. Say whether the one on disk matches dz/ui/* before any
# instrument reads it: a stale page is a perfectly valid page, so every "work"
# verdict would quietly be about the last build.
PAGE_REFUSED=0
if [ "$REF" = work ]; then
  CHECK=$(python3 "$ROOT/scripts/gen-index-html.py" --check 2>&1)
  RC=$?
  if [ "$RC" = 0 ]; then
    [ "$QUIET" = 0 ] && printf 'page      %s\n' "$(printf '%s' "$CHECK" | sed 's/^gen-index-html: //')"
  elif [ "$RC" = 2 ]; then
    printf 'page      REFUSED: the sources cannot be built (gen-index-html exit 2)\n'
    printf '          %s\n' "$(printf '%s' "$CHECK" | tail -2 | tr '\n' ' ')"
    PAGE_REFUSED=1
  else
    printf 'page      WARN stale, build it first: python3 scripts/gen-index-html.py\n'
    printf '          %s\n' "$(printf '%s' "$CHECK" | tail -2 | tr '\n' ' ')"
  fi
fi

REFUSED=0
RED=0
SUMMARY=""
if [ "$PAGE_REFUSED" = 1 ]; then
  SUMMARY=" page:REFUSED"
  REFUSED=1
fi
now() { date +%s; }

mark() {           # mark <label> <PASS|FAIL|REFUSED> <text>
  printf '%-9s %-7s %s\n' "$1" "$2" "$3"
  SUMMARY="$SUMMARY $1:$2"
}

judged() {         # judged <label> <exit-code> <red-on-exit-1: yes|no> <text>
  case "$2" in
    0) mark "$1" PASS "$4" ;;
    1) if [ "$3" = yes ]; then mark "$1" FAIL "$4"; RED=$((RED + 1))
       else mark "$1" REFUSED "$4"; REFUSED=$((REFUSED + 1)); fi ;;
    *) mark "$1" REFUSED "$4"; REFUSED=$((REFUSED + 1)) ;;
  esac
}

# ---- probes: N pass, M fail (and the known-broken tally)
started=$(now)
"$DIR/probes/probes.sh" "$REF" > "$LOGS/probes.log" 2>&1
code=$?
counts=$(grep -E '^[0-9]+ pass, [0-9]+ fail' "$LOGS/probes.log" | tail -1)
classes=$(grep -E '^known-broken' "$LOGS/probes.log" | tail -1)
fails=$(printf '%s' "$counts" | sed -n 's/.* \([0-9][0-9]*\) fail$/\1/p')
MESSAGE=$(printf '%s   %s   %ss   log: %s' "${counts:-no verdict}" "${classes:-}" \
  "$(( $(now) - started ))" "$LOGS/probes.log")
if [ "$code" != 0 ]; then
  mark probes REFUSED "$MESSAGE"; REFUSED=$((REFUSED + 1))
elif [ "${fails:-0}" = 0 ]; then
  mark probes PASS "$MESSAGE"
else
  mark probes FAIL "$MESSAGE"; RED=$((RED + 1))
fi

# ---- podtest: 30 assertions inside the shipped container
started=$(now)
"$DIR/podtest/run.sh" "$REF" > "$LOGS/podtest.log" 2>&1
code=$?
summary=$(grep -E '^SUMMARY ' "$LOGS/podtest.log" | tail -1 | sed 's/^SUMMARY //')
judged podtest "$code" yes \
  "$(printf '%s   %ss   log: %s' "${summary:-no verdict}" "$(( $(now) - started ))" "$LOGS/podtest.log")"

# ---- lean: counts, no verdict of its own. It reads git refs and dz/index.html,
# not an arbitrary page, so a path ref gets no table.
if [ -f "$REF" ]; then
  mark lean SKIP "counts a tree, not a page: sh scripts/ui-verify/lean/lean.sh compare $BASELINE work"
else
  started=$(now)
  "$DIR/lean/lean.sh" compare "$BASELINE" "$REF" > "$LOGS/lean.log" 2>&1
  code=$?
  LEAN=$(awk '
    /^index\.html lines/ { printf "index.html %s -> %s (%s)", $3, $4, $5; n++ }
    /^css: rules/         { printf "%srules %s -> %s (%s)", (n ? ", " : ""), $3, $4, $5; n++ }
    /^px: occurrences/    { printf "%spx %s -> %s (%s)", (n ? ", " : ""), $3, $4, $5; n++ }
  ' "$LOGS/lean.log" 2>/dev/null)
  judged lean "$code" no     "$(printf '%s   %ss   log: %s' "${LEAN:-no table}" "$(( $(now) - started ))" "$LOGS/lean.log")"
fi

# ---- the two that need a second argument
if [ "$ALL" = 1 ]; then
  # harness: shoot the baseline and the ref, then compare the two runs
  started=$(now)
  {
    sh "$DIR/harness/shoot.sh" "$BASELINE" "$OUT_ROOT/harness/$BASELINE" &&
    sh "$DIR/harness/shoot.sh" "$REF" "$OUT_ROOT/harness/$REF" &&
    sh "$DIR/harness/compare.sh" "$OUT_ROOT/harness/$BASELINE" "$OUT_ROOT/harness/$REF"
  } > "$LOGS/harness.log" 2>&1
  code=$?
  states=$(grep -E '^probes: ' "$LOGS/harness.log" | tail -1)
  moved=$(grep -E 'field\(s\) changed|no differences' "$LOGS/harness.log" | tail -1)
  judged harness "$code" no \
    "$(printf 'shoot %s + %s: %s; %s vs %s: %s   %ss   log: %s' \
      "$BASELINE" "$REF" "${states:-no states}" "$BASELINE" "$REF" "${moved:-no compare}" \
      "$(( $(now) - started ))" "$LOGS/harness.log")"

  # tokens: the baseline against the ref, as the table of rows that differ
  started=$(now)
  "$DIR/tokens/renderdiff.sh" "$BASELINE" "$REF" --out "$OUT_ROOT/tokens/run" > "$LOGS/tokens.log" 2>&1
  code=$?
  verdict=$(grep -E '^verdict:' "$LOGS/tokens.log" | tail -1 | sed 's/^verdict: //')
  [ -n "$verdict" ] || verdict=$(grep -E '^  REFUSED' "$LOGS/tokens.log" | tail -1 | sed 's/^ *//')
  judged tokens "$code" yes \
    "$(printf '%s   %ss   log: %s' "${verdict:-no verdict}" "$(( $(now) - started ))" "$LOGS/tokens.log")"
else
  mark tokens SKIP "needs two pages: sh scripts/ui-verify/tokens/renderdiff.sh $BASELINE $REF"
  mark harness SKIP "needs a destination: sh scripts/ui-verify/harness/shoot.sh $REF $OUT_ROOT/harness/$REF"
fi

printf 'summary   %s   (%s refused, %s red)\n' \
  "$(printf '%s' "$SUMMARY" | sed 's/^ //; s/ /, /g')" "$REFUSED" "$RED"
[ "$REFUSED" = 0 ] && exit 0
exit 1
