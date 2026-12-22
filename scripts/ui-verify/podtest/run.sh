#!/bin/sh
# dz pod test: the shipped container, asserted.
#
#   sh scripts/ui-verify/podtest/run.sh HEAD     # the pinned baseline: git show 5309ac1:dz/index.html
#   sh scripts/ui-verify/podtest/run.sh work     # the working-tree dz/index.html
#   sh scripts/ui-verify/podtest/run.sh <path>   # any HTML file
#   sh scripts/ui-verify/podtest/run.sh <ref>    # any git ref (git show <ref>:dz/index.html)
#
# "work" is the generated dz/index.html: build it first - "sh scripts/build-ui.sh",
# which dz's own Xcode target runs as a "Generate dz/index.html" phase before the
# bundle is assembled - or this asserts the last build instead of the sources.
#
# The compiled host and every run directory are output, so they go to the scratch
# output root - .agents/tmp/verify/podtest by default, override with UI_VERIFY_OUT
# - and nothing lands in the checkout.
#
# Builds a host around the REAL dz/MenuUI.swift and runs it: a real NSPopover,
# a real WKWebView, the real page over HTTP with fixture state, a real window to
# anchor to. Prints PASS/FAIL per assertion and a summary; exits 0 only when
# every assertion passes.
#
# The native code is always the current tree: only the PAGE is swapped by <ref>.
# That is the question the writers need answered - does this page behave inside
# the container we ship - and it is why HEAD's page can fail here while the
# container around it is fine.
#
# Blind by construction: the glass, the arrow, the real menubar item, hover
# without a pointer, the feel of the animation, device pixel ratio, drag and
# drop, the clipboard and typing. See README.md.
set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../../.." && pwd)
OUT_ROOT=${UI_VERIFY_OUT:-$ROOT/.agents/tmp/verify}
export UI_VERIFY_OUT="$OUT_ROOT"
export PYTHONDONTWRITEBYTECODE=1
BUILD_DIR="$OUT_ROOT/podtest/build"
RUNS="$OUT_ROOT/podtest/runs"
REF=${1:-work}
BASELINE=5309ac1

short() { printf "%s" "$1" | cut -c1-"$2"; }
die() { printf "ERROR %s\n" "$*" >&2; exit 3; }

# ---- resolve the page
case "$REF" in
  HEAD) PAGE_BYTES=$(git -C "$ROOT" show "$BASELINE:dz/index.html") || die "git show failed"
        PAGE_LABEL="HEAD = $BASELINE:dz/index.html" ;;
  work) [ -f "$ROOT/dz/index.html" ] || die "no dz/index.html"
        PAGE_BYTES=$(cat "$ROOT/dz/index.html")
        PAGE_LABEL="work = dz/index.html" ;;
  *)    if [ -f "$REF" ]; then
            PAGE_BYTES=$(cat "$REF")
            PAGE_LABEL="file = $REF"
        elif git -C "$ROOT" rev-parse --verify --quiet "$REF^{commit}" >/dev/null 2>&1; then
            PAGE_BYTES=$(git -C "$ROOT" show "$REF:dz/index.html") || die "git show failed"
            PAGE_LABEL="ref = $REF:dz/index.html"
        else
            die "not a file, a git ref, HEAD or work: $REF"
        fi ;;
esac
[ -n "$PAGE_BYTES" ] || die "the page is empty"

STAMP=$(date +%Y%m%d-%H%M%S)
SLUG=$(printf '%s' "$REF" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-40)
RUN="$RUNS/$STAMP-$SLUG"
mkdir -p "$RUN" "$BUILD_DIR/mc" || exit 3
printf "%s\n" "$PAGE_BYTES" > "$RUN/page.html"
VERDICT="$RUN/verdict.txt"
: > "$VERDICT"

verdict() { printf "%s\n" "$1"; printf "%s\n" "$1" >> "$VERDICT"; }

# ---- build targets, recorded before anything is judged. dz/ has two writers;
# a file that moves under a run makes the verdict meaningless, so both hashes
# are re-checked at the end (A6f).
PAGE_SHA=$(shasum -a 256 "$RUN/page.html" | awk '{print $1}')
MENU_SHA=$(shasum -a 256 "$ROOT/dz/MenuUI.swift" | awk '{print $1}')
APPDELEGATE_SHA=$(shasum -a 256 "$ROOT/dz/AppDelegate.swift" | awk '{print $1}')
MENU_MTIME=$(stat -f "%Sm" -t "%H:%M:%S" "$ROOT/dz/MenuUI.swift")
GIT_HEAD=$(git -C "$ROOT" rev-parse --short HEAD)
printf "pod-test  page: %s\n" "$PAGE_LABEL"
printf "pod-test  built against dz/MenuUI.swift   sha256 %s (mtime %s)\n" "$(short "$MENU_SHA" 24)" "$MENU_MTIME"
printf "pod-test  built against dz/AppDelegate.swift sha256 %s\n" "$(short "$APPDELEGATE_SHA" 24)"
printf "pod-test  git HEAD %s, page sha256 %s (%s bytes)\n" "$GIT_HEAD" "$PAGE_SHA" "$(wc -c < "$RUN/page.html" | tr -d " ")"
printf "pod-test  run dir: %s\n" "$RUN"

# ---- build the host if it is missing or older than its sources
NEED=0
for SRC in "$ROOT/dz/MenuUI.swift" "$ROOT/dz/Log.swift" "$DIR/MCPServerShim.swift" "$DIR/PodHost.swift" "$DIR/main.swift"; do
  [ "$SRC" -nt "$BUILD_DIR/PodHost" ] && NEED=1
done
if [ ! -x "$BUILD_DIR/PodHost" ] || [ "$NEED" = 1 ]; then
  printf "pod-test  building the host\n"
  xcrun swiftc -O -module-cache-path "$BUILD_DIR/mc" -o "$BUILD_DIR/PodHost" \
      "$ROOT/dz/MenuUI.swift" "$ROOT/dz/Log.swift" \
      "$DIR/MCPServerShim.swift" "$DIR/PodHost.swift" "$DIR/main.swift" \
      > "$RUN/build.log" 2>&1 || { cat "$RUN/build.log" >&2; die "the host did not compile against the current dz/ sources"; }
fi
printf "pod-test  host sha256 %s\n" "$(short "$(shasum -a 256 "$BUILD_DIR/PodHost" | awk '{print $1}')" 24)"

# ---- fixtures
python3 "$DIR/fixtures.py" "$RUN/states" > "$RUN/fixtures.log" 2>&1 || die "fixtures.py failed"
rm -f "$RUN/state.json" "$RUN/server.log" "$RUN/server.out" "$RUN/host.out" "$RUN/host.err"

# ---- the fixture server, on a port of its own (the real dz may hold 3060)
python3 "$DIR/serve.py" "$RUN/page.html" "$RUN" > "$RUN/server.out" 2>&1 &
SERVER_PID=$!
PORT=""
i=0
while [ "$i" -lt 100 ]; do
  PORT=$(awk '/^LISTENING /{print $2; exit}' "$RUN/server.out" 2>/dev/null)
  [ -n "$PORT" ] && break
  sleep 0.1; i=$((i+1))
done
[ -n "$PORT" ] || { kill "$SERVER_PID" 2>/dev/null; die "the fixture server did not start"; }
printf "pod-test  fixture server on 127.0.0.1:%s (pid %s)\n" "$PORT" "$SERVER_PID"

WEBKIT_BEFORE=$(pgrep -f com.apple.WebKit.WebContent | wc -l | tr -d ' ')

# ---- run the host, with a backstop in case it wedges
DZ_POD_PORT=$PORT "$BUILD_DIR/PodHost" "$RUN/states" "$RUN" > "$RUN/host.out" 2> "$RUN/host.err" &
HOST_PID=$!
(
  i=0
  while kill -0 "$HOST_PID" 2>/dev/null; do
    i=$((i+1))
    if [ "$i" -gt 150 ]; then
      kill -9 "$HOST_PID" 2>/dev/null
      printf "%s\n" "FAIL A6b  the host finishes on its own  |  still running after 150s, killed" >> "$RUN/host.out"
      break
    fi
    sleep 1
  done
) &
DOG_PID=$!
wait "$HOST_PID"
HOST_CODE=$?
wait "$DOG_PID" 2>/dev/null
cat "$RUN/host.out" >> "$VERDICT"
cat "$RUN/host.out"
if [ -s "$RUN/host.err" ]; then
  printf "pod-test  the app's own log while it ran (clog -> stderr):\n"
  sed 's/^/  /' "$RUN/host.err"
fi

# ---- what the process table says afterwards
kill "$SERVER_PID" 2>/dev/null
i=0
while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i+1)); done

FAILS=$(grep -c "^FAIL " "$VERDICT" 2>/dev/null || true)
[ -n "$FAILS" ] || FAILS=0
EXPECTED_CODE=1
[ "$FAILS" = 0 ] && EXPECTED_CODE=0
if [ "$HOST_CODE" = "$EXPECTED_CODE" ]; then
  verdict "$(printf "PASS A6b  the host finishes with the status its verdicts imply  |  exit %s, %s FAIL line(s), expected %s" "$HOST_CODE" "$FAILS" "$EXPECTED_CODE")"
else
  verdict "$(printf "FAIL A6b  the host finishes with the status its verdicts imply  |  exit %s, %s FAIL line(s), expected %s" "$HOST_CODE" "$FAILS" "$EXPECTED_CODE")"
fi

if kill -0 "$SERVER_PID" 2>/dev/null; then
  verdict "$(printf "FAIL A6c  the fixture server is gone  |  pid %s still running" "$SERVER_PID")"
  kill -9 "$SERVER_PID" 2>/dev/null
else
  verdict "$(printf "PASS A6c  the fixture server is gone  |  pid %s reaped" "$SERVER_PID")"
fi

LEFTOVER=$(pgrep -f "$RUN" | tr "\n" " ")
if [ -z "$LEFTOVER" ]; then
  verdict "PASS A6d  nothing from this run is still running  |  no process mentions the run dir"
else
  verdict "$(printf "FAIL A6d  nothing from this run is still running  |  pids: %s" "$LEFTOVER")"
fi

sleep 1
WEBKIT_AFTER=$(pgrep -f com.apple.WebKit.WebContent | wc -l | tr -d ' ')
if [ "$WEBKIT_AFTER" -le "$WEBKIT_BEFORE" ]; then
  verdict "$(printf "PASS A6e  no WebKit web content process outlives the host  |  before %s, after %s" "$WEBKIT_BEFORE" "$WEBKIT_AFTER")"
else
  verdict "$(printf "FAIL A6e  no WebKit web content process outlives the host  |  before %s, after %s" "$WEBKIT_BEFORE" "$WEBKIT_AFTER")"
fi

PAGE_SHA_NOW=$(shasum -a 256 "$RUN/page.html" | awk '{print $1}')
MENU_SHA_NOW=$(shasum -a 256 "$ROOT/dz/MenuUI.swift" | awk '{print $1}')
if [ "$PAGE_SHA_NOW" = "$PAGE_SHA" ] && [ "$MENU_SHA_NOW" = "$MENU_SHA" ]; then
  verdict "$(printf "PASS A6f  page and container quiescent for the whole run  |  page %s, MenuUI.swift %s" "$(short "$PAGE_SHA_NOW" 12)" "$(short "$MENU_SHA_NOW" 12)")"
else
  verdict "$(printf "FAIL A6f  page and container quiescent for the whole run  |  page %s -> %s, MenuUI.swift %s -> %s" "$(short "$PAGE_SHA" 12)" "$(short "$PAGE_SHA_NOW" 12)" "$(short "$MENU_SHA" 12)" "$(short "$MENU_SHA_NOW" 12)")"
fi

# ---- summary over both halves
PASSES=$(grep -c "^PASS " "$VERDICT" 2>/dev/null || true)
[ -n "$PASSES" ] || PASSES=0
FAILS=$(grep -c "^FAIL " "$VERDICT" 2>/dev/null || true)
[ -n "$FAILS" ] || FAILS=0
printf "SUMMARY %s pass, %s fail, %s checks  (page: %s)\n" "$PASSES" "$FAILS" "$((PASSES + FAILS))" "$PAGE_LABEL"
[ "$FAILS" = 0 ] && exit 0
exit 1
