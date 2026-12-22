# h1 — pod test: the shipped container, asserted

Every UI check before this one rendered `dz/index.html` in Safari. Safari shares WebKit
but not the container: not the NSPopover, not PopoverVC's clamp, not the popover window,
not the way the page is sized by the view that displays it. This runs the page in the
thing that actually ships.

    sh scripts/ui-verify/podtest/run.sh HEAD     # git show 5309ac1:dz/index.html
    sh scripts/ui-verify/podtest/run.sh work     # the working-tree dz/index.html
    sh scripts/ui-verify/podtest/run.sh <path>   # any HTML file
    sh scripts/ui-verify/podtest/run.sh <ref>    # any git ref (git show <ref>:dz/index.html)

Exits 0 only when every assertion passes. Prints `PASS`/`FAIL` per assertion, a `NOTE` line
per state with the measured numbers, and one `SUMMARY`.

    sh scripts/ui-verify/podtest/selftest.sh [HEAD|path|ref]   # does the gate actually fail?

## What is real, and what is not

Real, compiled from the tree at run time:

- `dz/MenuUI.swift` as it stands — `PopoverVC`, `TopAnchoredView`, `AppDragView`, `AppIconView`
- a real `NSPopover` wired the way `dz/AppDelegate.swift:31-54` wires it: `contentViewController`,
  `.transient`, `animates`, `_ = popVC.view` (the view is built now) — and nothing else.
  The host writes `popover.contentSize` nowhere, so the only thing that can size the panel
  is `PopoverVC.applyHeight` setting `preferredContentSize`; if AppKit did not follow that,
  every height assertion below would fail.
- a real `NSWindow` — the popover has to anchor to something, and a real window is the only
  way to get a real screen, a real popover window and a visible web view
- the real page, over HTTP, from a fixture server that answers `/` and `/api/state` and nothing
  else; the page's own `fetch('/api/state')` is what draws it
- the real state pushes: the host writes a fixture and calls `popVC.refresh(force:false)`, which is
  the call `AppDelegate` makes on every state change (`MCPServer.onStateChange`)
- the real clamp, and the real animation — since round 2 there is no timer in the
  container: `popover.animates` is the animation, and the assertions read the panel while
  AppKit moves it. The real overlays placed by `dzPermRect` / `dzAboutIcon`

Not real, deliberately:

- **no menubar**: a status item needs a person to click it, so the popover anchors to a
  borderless, click-through, 30x30 window at the top-right corner of the screen instead.
  Everything below the anchor is the shipped code.
- **MCPServer is a 19-line shim** (`MCPServerShim.swift`) providing exactly two values
  `PopoverVC` asks it for: `port` (the URL the page is loaded from) and `uiToken`
  (the string injected into the page). The fixture server replaces the rest of it.
- **one extra load**: the host installs a document-start script (console capture + the
  message tee) after `loadView()` has already started its load, and reloads so that script
  applies. The superseded navigation comes back as `NSURLErrorCancelled` (-999) and is
  counted as superseded, not as a failure. `A1a` says so in its detail line.
- the remembered panel height is cleared before `PopoverVC` is created, so every run starts at
  the same cold-open size (320pt) instead of whatever the last run left in UserDefaults.

The popover is on screen for ~20 seconds while the test runs. It does not activate the app
(`NSApp.isActive` is reported false at teardown, and the policy is `.accessory` like dz).

## The assertions

| id | what it means | how it is measured |
|---|---|---|
| A1a | the web view loads the page: no `didFail` | the app's own failure channel — `clog()` -> `NSLog` -> stderr, tapped in-process; plus the web view's URL and a live document |
| A1b | no console `SyntaxError`, and the page's own script ran | a document-start hook records `window.onerror`, unhandled rejections and `console.error`, read from the page |
| A1c | the page reports a height and the panel takes it | `preferredContentSize` within 1pt of the page's own `.app` measure, from the cold-open 320pt |
| A2.cold-open | the panel follows the page from the cold-open size | `contentSize`, `preferredContentSize` and the controller's own view all within 1pt, and still there 4 samples later |
| A1d.<state> | the panel sits at the page's own measured height | converged, and (when the tee caught the payload) the posted number equals the `.app` measurement |
| A2.<state> | `contentSize`/`preferredContentSize` converge on the page height (within 1pt) | three fixture pushes: 209pt, 499pt, 135pt — plus the one that clamps |
| A3a | the clamp puts the panel at the ceiling, not at the page height | a 2347pt page with a 870pt ceiling: `contentSize`, `preferredContentSize` and the controller's view all at the ceiling, and the page far above it |
| A3b | the popover window itself is at the ceiling | the popover's own window `contentView` height, not just the controller's property |
| A4a | the page is clipped by the window at the ceiling | page height vs `window.innerHeight` vs the web view's bounds. The view tree here (macOS 26.5) is a `WKWebView` over a single `WKFlippedView`: WebKit exposes no `NSScrollView` to read, so A4a reports that and the page's own numbers are the witness |
| A4b | `documentElement`/`body` `scrollHeight` exceeds `clientHeight` | measured in the page, inside the WKWebView |
| A4c | setting `scrollTop` scrolls the page | `scrollTop` took the value asked for and the page's `.app` top moved by that many points: paint moved, not just a field |
| A4d | **a person can scroll the page (D4)** | the box that actually holds the overflow (html here) must have computed `overflow-y: auto|scroll` — the difference between "programmatically scrollable" and "scrollable" |
| A5a | `dzPermRect` reaches the window and lands on the page's slot | the native `AppDragView` frame equals the permission icon's own `getBoundingClientRect` |
| A5b | the permission overlay is visible, in-panel, above the page | frame bounds, `isHidden`, and subview order against the web view |
| A5c | the panel is at the page's own height in the overlay state | as A1c, for the permission-card state |
| A5d | `dzAboutIcon` reaches the window and lands on the page's slot | the native `AppIconView` frame equals the About icon slot's rect (About opened with the page's own `toggleAbout()`) |
| A5e | the About overlay is visible, in-panel, above the page | as A5b |
| A5f | every bridge was exercised and its native effect landed | dzHeight moved the panel, dzPermRect built the drag view, dzAboutIcon built the icon view |
| A6a | no navigation failure and the page is alive at teardown | the stderr tap again, plus `document.readyState` |
| A6b | the host finishes with the status its verdicts imply | run.sh: exit 0 iff no FAIL line, else 1 |
| A6c | the fixture server is gone | run.sh: the pid is reaped |
| A6d | nothing from this run is still running | run.sh: `pgrep -f <run dir>` is empty |
| A6e | no WebKit web content process outlives the host | run.sh: count before vs after |
| A6f | page and container quiescent for the whole run | run.sh: page and `MenuUI.swift` sha256 unchanged across the run |

## HEAD (5309ac1) result, measured on this Mac (1920x1080, visibleFrame 966, ceiling 870)

30 checks, **29 pass, 1 fail** — the failure is the page's missing D4, and nothing else:

    PASS A1c  measured .app 104pt -> target 104pt; contentSize 104.0, preferredContentSize 104.0,
              controllerView 104.0, windowContent 104.0, windowFrame 131.0
    PASS A2.02-three-leases      page 209pt -> contentSize 209.0 / preferred 209.0   after 86ms
    PASS A2.03-twelve-leases     page 499pt -> contentSize 499.0 / preferred 499.0   after 87ms
    PASS A2.04-many-leases       page 2347pt -> ceiling 870 -> contentSize 870.0 / preferred 870.0
    PASS A3b                     window contentView 870.0, window frame 896.0, ceiling 870
    PASS A4a                     page 2347pt, viewport 870pt, web view 870pt
    PASS A4b                     html 2347 > 870; body 2347 > 2347
    PASS A4c                     room 1477pt, asked 160; scrollTop became 160; .app top 0 -> -160
    FAIL A4d                     overflow box html(hidden) has computed overflow-y hidden
    PASS A5a                     native 109.3,55.0 38.0x41.0 on the page's own slot 109.3,55.0 38.0x41.0
    PASS A5d                     native 111.0,48.5 38.0x38.0 on the page's own slot 111.0,48.5 38.0x38.0
    PASS A6b..A6f                exit 1 as the FAIL implies, server reaped, nothing left, no WebKit
                                 process outliving the host, page and MenuUI.swift unchanged

HEAD and `work` are the same bytes here (`dz/index.html` is still `fdab0d9e`), and both produce
identical verdicts. Three HEAD runs, and two runs from a different working directory, agree.

The **frozen candidate** (sha `15e6a461`) passes all 30, twice, and its A4d line is the
comparison that makes HEAD's failure a finding rather than an artefact:

    PASS A4d  a person can scroll the page (D4: the page owns the scroll)  |
              overflow box html(auto) has computed overflow-y auto; html auto, body auto
    PASS A4c  room 1288pt, asked 160; scrollTop became 160; .app top 0 -> -160, painted shift 160pt

A clean build plus a full run takes about 10 seconds on this Mac.

### Why A4d exists when A4b/A4c pass on HEAD

`html,body{overflow:hidden}` still makes the document *programmatically* scrollable:
`scrollHeight` exceeds `clientHeight` and `scrollTop = 160` really moves the paint. So the
literal test in the brief — "body.scrollHeight > clientHeight and setting scrollTop actually
scrolls" — **passes on HEAD while the panel cannot be scrolled by a person at all**: no scrollbar,
no wheel, no trackpad. A4d is the assertion that separates the two, it is the one D4 asks for, and
it is the one that goes red on HEAD and green on the candidate.

## Does it fail? (selftest.sh)

Three mutated pages, four expectations, all met:

    PASS selftest/lie     A2\.  went red  |  4 FAIL line(s) matching, run exit 1
    PASS selftest/lie     A1d\. went red  |  4 FAIL line(s) matching, run exit 1
    PASS selftest/syntax  A1b   went red  |  1 FAIL line(s) matching, run exit 1
    PASS selftest/nopost  A2.cold-open went red  |  1 FAIL line(s) matching, run exit 1

`lie` reports height+40 (the container follows the lie, so it is no longer at the page's
own measurement), `syntax` adds one unparsable script, `nopost` makes `postHeight` a no-op.

Only the wall-clock needed for a state to converge and the ephemeral fixture port differ between
runs; the verdicts, the details and the measured sizes are stable.

## What this still cannot see

- **the glass**: the popover's material, its translucency, the seam at the arrow. AppKit draws it;
  nothing here inspects a pixel.
- **the arrow** and the popover's edge placement: `preferredEdge: .minY` is requested, but the
  anchor is a borderless window, not a status button, so where AppKit puts the arrow is not the
  shipped geometry.
- **the real menubar**: no status item, so no click-to-open, no menu-bar overlap, no
  space/display changes while open, no right-click session menu.
- **hover, focus, typing, the pointer**: no mouse events are synthesised. Nothing here proves a
  hover state, a focus ring, a click target's hit box or that a text field takes keystrokes.
  (The drag view is created and placed, but no drag is performed.)
- **the feel of the animation**: the height animation runs for real and its end state is asserted;
  its easing is not judged, only that the three numbers agree and stay agreed. A frame-by-frame
  record of the animation lives in v1's directory.
- **device pixel ratio**: this Mac is 1x. A Retina panel's rasterisation is not exercised.
- **keyboard**: Escape closing a transient popover, Tab order, the Edit menu's key equivalents.
- **drag and drop** of the permission icon onto System Settings, and the clipboard.
- **multi-display**: the clamp is taken from the screen the anchor is on (the main screen); the
  popover following a display change or opening on a shorter screen is not exercised.
- **the real permission prompts**, the About text's own layout beyond the icon's slot rect.
- **occlusion**: the popover is visible for the run, so WebKit's throttling of an occluded or
  hidden window (which is a real state for a menubar popover) is not exercised.
- **Victory/AppKit-level crashes in other processes**: only the host's own exit code and the
  process table are checked.

## Files

- `run.sh` — the gate: resolve the page, build the host against `dz/`, fixtures, server,
  run, A6 checks, summary, exit code
- `PodHost.swift` — the host and every assertion
- `main.swift` — the entry point
- `MCPServerShim.swift` — the two values `PopoverVC` asks the server for
- `serve.py` — the page over HTTP plus `/api/state` from a file the host rewrites
- `fixtures.py` — five states, fixed values, no clock
- `selftest.sh` — the three control pages and their expected verdicts
- `.agents/tmp/verify/podtest/runs/<stamp>-<ref>/` — `page.html`, `host.out`, `host.err`,
  `verdict.txt`, `server.log` (the compiled host is in `.../podtest/build/`; both are output,
  so neither is in the checkout)