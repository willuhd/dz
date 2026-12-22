# dz ui harness (h0)

Renders the panel page in a real WebKit and writes, per state, a PNG plus the
numbers behind it, so "before" and "after" can be compared by measurement
instead of by opinion.

    sh scripts/ui-verify/harness/shoot.sh 5309ac1 .agents/tmp/verify/harness/before
    sh scripts/ui-verify/harness/shoot.sh work    .agents/tmp/verify/harness/after
    sh scripts/ui-verify/harness/compare.sh .agents/tmp/verify/harness/before \
                                          .agents/tmp/verify/harness/after

    (.agents/tmp/verify is the default output root; --out / UI_VERIFY_OUT moves it.
     A relative <out> is resolved against the repository root, not the caller's
     cwd, so keep it under .agents/tmp/... or pass an absolute path.)

    sh scripts/ui-verify/harness/shoot.sh 5309ac1 out/head-2x --dpr 2
    sh scripts/ui-verify/harness/shoot.sh 5309ac1 out/one  --only 17-inputs-remote

    sh scripts/ui-verify/harness/drag.sh HEAD   # one slow slider drag, move by move
    sh scripts/ui-verify/harness/drag.sh work --row "Frame rate" --trigger push

`HEAD` is `git show HEAD:dz/index.html` (the current commit; pass `5309ac1`
for the pinned baseline); `work` is `dz/index.html` from the working tree. Both
modes are read-only. Nothing here edits `dz/**`.

`--dpr 2` shoots the same states at two device pixels per CSS pixel in a
WKWebView with `pageZoom = 2` (see "2x" below). `--only a,b` shoots a subset,
for debugging. A full 1x run is ~100 s; the 2x run is ~30 s.

Because `dz/index.html` is frozen for writes, the writer's page can be shot
directly - the first argument is also a path or any git ref:

    sh scripts/ui-verify/harness/shoot.sh path/to/candidate.html out/candidate
    sh scripts/ui-verify/harness/shoot.sh 5309ac1 out/baseline

A full 1x run takes ~100 s (the input states are slow on purpose: every control
is driven in its own document, with a real pointer and a wait for the transition
to finish). The 2x run is ~30 s. It needs Safari -> Settings -> Developer -> "Allow remote
automation and external agents". It spawns its own `safaridriver --mcp` and
reaps its own Safari instance afterwards; a lock file stops two runs from
reaping each other.

## How it works

1. A fixture HTTP server answers `/api/state` (the state for this capture) and
   `/api/*` (`{"ok":true}`) and serves the page.
2. The page is served with one extra inline script before `</head>`: a stand-in
   for the WKWebView message handlers that records `dzHeight`, `dzPermRect`
   and `dzAboutIcon` instead of forwarding them, plus error capture. It adds no
   DOM and no CSS, so it cannot move the layout.
3. Each state gets a fresh document (`/?s=<state>`), the fixture is set first.
4. States that need it are driven the way a person drives them: click the tab,
   click the wordmark, or freeze the toggle (see below).
5. The browser viewport is resized to exactly 380 x content height - 380 is the
   popover's own width (`dz/MenuUI.swift:159`) - and the viewport is
   screenshotted, so the PNG is the page at its own size, 1 CSS px per pixel.
6. Every named element's rect, computed styles, overflow and text are read at
   that size, twice, and the run fails if the page moved between reads.
7. After the PNG - so nothing here can move the picture - the states that have
   something to reach are measured: the hairline rasterisation from the PNG,
   the scroll facts for a clamped window, and, each in its own fresh document,
   the input states, the typed field, the editor and the confirm row. Those
   fresh documents are driven by the same clicks the state declares.

Two clicks worth knowing about:

* **The flight record** (`12-about-open`) samples `getComputedStyle` every
  animation frame across the toggle in and back out, starting before the click.
* **The freeze** (`13`, `14`) pauses WebKit's own `CSSTransition` objects
  (`a.pause(); a.currentTime = 120`) and holds the page's short `setTimeout`s,
  because `toggleAbout()` swaps the corner wordmark for a chevron on a 150 ms
  timer that would otherwise fire before a screenshot arrives. Without holding
  the timers the PNG would show a frame that never existed.

## The native height clamp

`dzHeight` is the page's own number; the popover bounds it. That bound lives in
Swift, so the harness reads it out of `dz/MenuUI.swift` instead of hard-coding
it, and pairs the right copy with the page: `HEAD` (or any git ref) reads that
ref's `MenuUI.swift`, while `work` and a file path read the working tree's.

Both shapes it has had are understood:

    max(58, min(720, raw))                                at 5309ac1 -> 58..720, exact
    max(Self.minimumPanelHeight, min(screenBudget, raw))  after D4, where
      screenBudget = max(320, screen.visibleFrame.height - 96)

The second one depends on a screen the browser cannot see, so
`screen.availHeight` stands in for `visibleFrame.height` and
`nativeClampApprox` is true. Anything the harness cannot parse comes back null
with the expression quoted in `nativeClampSource`, so a wrong number is never
invented - and `measuredAppHeight` / `reportedToNative`, the page's own facts,
are always exact.

## When the page does not render

A page that throws before its first render fails the run with the page's own
error, not a timeout: `pageErrors`, `document.readyState`, whether the DOM is
built, and the console messages. A candidate that does not parse is a finding,
so the harness reports which line the script died on.

## States (22, fixed order)

| state | what it shows |
|---|---|
| 00-no-permissions | no Accessibility, no Screen Recording: the panel is the permission card, no tab is built |
| 01-no-leases | permissions granted, nothing held: the empty line and the setup prompt |
| 02-one-app-lease | one app lease: glyph, app, token, Stop |
| 03-two-window-leases | two window leases on one app, each with its own window title |
| 04-long-list-12 | twelve leases, the tallest agents panel (631 px) |
| 05-foreground-pending | a pending approval: the card, Deny, End Background & Allow |
| 06-foreground-active | a held grant: the card and Stop |
| 07-remote-idle-hosts | Remote tab, nothing running, two saved hosts |
| 08-hosting | Remote tab hosting: Stop Sharing, display picker, four stat rows |
| 09-remoting | Remote tab as client: identity card, Stop Remote, remote picker, four stat rows |
| 10-settings-idle | Settings tab, no session: the MCP port row only |
| 11-settings-client | Settings tab on a client: resolution, bitrate, frame rate, audio, parity, port |
| 12-about-open | about, settled: wordmark and version centred, tabs and Quit gone |
| 13-about-mid-flight | the toggle frozen 120 ms in: wordmark at 97% of the flight |
| 14-about-flight-40ms | the same toggle frozen at 40 ms, where the wordmark is visibly between the corner and the centre |
| 15-perms-regained | permissions arrive while the panel is open; the page repaints itself through `refresh(true)`, no reload |
| 16-clamped-24-leases | twenty-four leases (1159 px) in a window held at the popover's own clamp (720 px): D4 finally has something to measure |
| 17-inputs-remote | hosting with MCP exposed: an unselected tab, Quit, the selected display row, the row under it and an mcp-line copyable, hovered and pressed for real |
| 18-inputs-agents | one lease: the token copyable and the small Stop button, hovered and pressed for real |
| 19-editor-add-host | the host editor open: the primary button's disabled state with zero, one and two fields filled in |
| 20-delete-confirm | the first saved host asked to delete itself: Delete and Cancel on the same row |
| 21-typed-bitrate | the Bitrate number driven to 40, four times the slider's max of 10, then Apply |

The first sixteen are read at rest. The last six exist because a decision with
no measurement is not covered: 16 is the only state where the page is taller
than its window, 17 and 18 are the only ones with a pointer over a control,
19 and 20 are the two halves of the editor and the confirm flow, and 21 is the
only one where anything is typed.

## states.json

Repeatable: no clock, no paths, no timestamps, every float rounded to 2 places.
Two runs on the same source produce a byte-identical file.

    schema            "dz-ui-harness/states/1"
    source            mode, path, blob, commit, sourceBytes, sourceSha256,
                      servedBytes, workingTreeDirty, baselineRef, onBaseline,
                      nativeRef, note
    harness           name, viewportWidth, nativeFloor, nativeCeiling,
                      nativeClampSource, nativeClampExpression,
                      nativeClampBudget, nativeClampApprox, screenAvailHeight,
                      webEngine, devicePixelsPerCss, inputDriven,
                      focusReachability, instrumentFiles,
                      instrumentChangedDuringRun, note
    elementSet        the named slots, in order
    stylesRead        the computed properties read for every element
    stateOrder        the capture order
    states.<name>
      order           position in stateOrder
      note            one line saying what the state is
      stateChange     the clicks/waits/freezes used to reach it
      viewport        width, height            (the browser viewport used)
      page            innerWidth, innerHeight, dpr, colorScheme, docScrollHeight,
                      activePanelId, bodyClass, tabSelected, rowCount
      height          measuredAppHeight        (ceil of .app's box, what the page reports)
                      reportedToNative       (last dzHeight value)
                      nativeClampedHeight    (after the popover's clamp)
                      nativeClampDelta, nativeClamp [floor, ceiling], clamped,
                      nativeClampApprox
      bridge          bridgeInstalled, dzHeight[], dzPermRect[], dzAboutIcon[]
      elements.<slot> present
                      rect    {x, y, w, h}     (page top-left, CSS px)
                      styles  {the 21 properties}
                      overflow{scrollW, clientW, scrollH, clientH, clipped}
                      text    first 80 chars, whitespace collapsed
                      suspect only if a slot resolved to its own panel
      animationsAtCapture  transitions live at the moment of capture
      pageErrors      this page's own uncaught errors
      png, pngSize, pngKind ("page" | "window"), pngExactHeight
      devicePixelsPerCss  only in a --dpr 2 run
      probes[]        id, decision, claim, observed, verdict, note
                      the gate: one line per claim this state could settle

    and, only in the states that measured them:

      inputs          purpose, controls.<id>.{selector, role, control, present,
                      tag, label, disabled, rect, resting, hover, afterPark,
                      focus, active}
                        hover      {how, matched, styles, changed[], changedAny}
                        focus      {captured, matched, styles, changed[],
                                    attempts[], documentFocused, why, seeAlso}
                        active     {captured, when, matched, styles, changed[],
                                    samples[{when, active}], sideEffects[]}
      typed           field, typed, how, editableNodes, uidAgreement,
                      before/after {slider, number, draft, documentFocused},
                      apply {posted, path, body, wireValue, wireMegabits}
      editor          how, box, button, editableNodes, uidAgreement,
                      phases[{filled, values[], disabled, label, styles, how}],
                      enabledWith[], disabledWith[]
      confirmDelete   how, row, confirmingRows, delete, cancel,
                      fill {delete, cancel}, strongerBackground
      scroll          window, document, overflowY, effectiveOverflowY,
                      moreThanAWindow, userScrollable, hiddenPx, hiddenShare,
                      lastElement, afterScrollingToTheEnd, verdict
      hairlines       scale, devicePixelsPerCss, how, items[], notMeasured[],
                      thickerThanAsked
                        item {selector, cls, declaredCss, computedBorderTop,
                              cssTop, deviceRow, deviceRows,
                              renderedCssThickness, peak, backdropAbove,
                              backdropInside, verdict}

## Determinism, and knowing the instrument was still

Two runs on the same source produce the same file: no clock, no path, no
timestamp, every float rounded. That was checked here, not assumed - a full 1x
run on 5309ac1 twice gave the same states.json byte for byte and the same 22
PNGs byte for byte.

Getting there cost three corrections, each a field that had to go: the press
sampler's frame samples (however many frames the run happened to get), the
`hover` flag inside them, and the node UIDs from `get_page_content`, which are a
counter that depends on how many nodes the driver has minted. UIDs drive, they
never get written down.

A verdict from a moving instrument is not a verdict, so the run hashes its own
files (`harness.py`, `fixtures.py`, `compare.py`, `shoot.sh`, `js/*`,
`scripts/ui-verify/harness/tools/*.swift`) at the start and again at the end, and records
`harness.instrumentChangedDuringRun`. If that list is not empty, the run is a
mixture of two versions and its numbers should not be trusted.

## animations.json

Observed once; by nature the timings will not repeat byte for byte. Everything
that must be comparable lives in states.json instead.

    schema, source, harness {chromeOffsetPx, maxInnerHeightPx, note}
    states.<name>
      order, stateChange
      heightReporting  events [{t_ms since document start, v}], values[],
                       measuredAppHeight, nativeClampedHeight, suppressed,
                       nativeModelDerived {derived: true, source: MenuUI.swift:269,
                                           steps: 10, target}
      bridgeEvents     dzPermRect[], dzAboutIcon[] with timestamps
      animationsAtCapture
      records          aboutFlight (state 12 only)
        docStart, beforeRect, cornerBoxBefore, cornerBoxAfter, landedAt,
        heightsBefore, heightsAfter, errors
        in  {clickAtDoc, samples[], animsFirstFrame, animsAtEnd}
        out {clickAtDoc, samples[], animsFirstFrame, animsAtEnd}
        landing {derived: true, flyingBox, transform, targetBox, delta{x,y,w,h}}
        sample: {tDoc, name (transform), nameRect, tabs, quit, icon, meta, about}
      records          freeze (states 13, 14 only)
        frozenAtMs, attempts, holdFrames, heldTimers,
        found [{kind, property, target, duration, easing, currentTime, playState}],
        nameTransform, nameRect, markVisibility, markInnerHTML,
        chrome {tabs, quit, icon, meta}, height, errors
      screenshot       png, bytes, sha256, size

## The element set (33 slots)

Absolute: `app` .app, `head` .head, `mark` #about, `tabs` .tabs, `quit` #quit,
`permsCard` #perms .perm, `permsIcon` #perms .perm img, `permsActions`
#perms .perm-actions, `panelAgents`/`panelRemote`/`panelSettings`,
`aboutInline` #about-inline, `aboutRow`, `aboutIcon` #about-icon,
`aboutName` #about-name, `aboutMeta` #about-meta.

Inside the active panel (the one that is actually laid out): `activePanel`,
`actionsRow`, `firstRow`, `lastRow`, `empty`, `card`, `stat`, `field`,
`displays`, `editor`, `button`, `primary`, `destructive`, `leaseTitle`,
`leaseAppName` (.title .app - the D1 leak), `leaseWindowTitle`, `paritySub`
(.the D10 clipping).

Styles read for each: display, visibility, opacity, color, background-color,
font-family, font-size, font-weight, letter-spacing, line-height, padding
top/right/bottom/left, margin-top, margin-bottom, border-radius, transform,
transition-property, transition-duration, transition-timing-function.

## compare.sh

Prints only what moved: per state, per element, per field, before -> after, plus
a decoded-pixel diff (changed pixel count, share, max channel delta, bounding
box). Writes `<after>/compare.json`. The PNGs are decoded here, with no
dependency beyond the standard library.

It knows the new blocks too: `probes.<id>` (the verdict), the input states'
resting/hover/background colours and `changed` lists, the typed field's slider
and wire values, the editor phases, the confirm fills, the scroll verdict and
overflow, and every hairline's `declaredCss` / `deviceRows` /
`renderedCssThickness`. A change in what the panel does under the pointer now
shows up as a changed field like any other.

## The input states (17, 18)

:hover cannot be photographed from script: a synthetic `Event` does not put the
pointer anywhere, and an inline style would be the probe answering its own
question. So each control is driven with the WebDriver input actions - a real
pointer move, a real press - and the harness reads the *computed* style before,
during and after.

One control at a time, in its own fresh document, in this order:

1. **at rest** - after the pointer is parked on the page padding, off every
   control;
2. **hovered** - a real pointer move onto the control's centre, then a wait
   until the page has no running animations, because reading a 120 ms colour
   fade at 40 ms is not reading the design;
3. **parked again** - and the record shows the style came back, which is what
   proves the pointer left rather than the style being sticky;
4. **focused** - `el.focus()`, then the `:focus` and `:focus-visible` flags and
   the outline properties;
5. **pressed** - a sampler installed in the page reads the computed style
   *inside* `pointerdown`/`mousedown`, because `:active` exists only between
   the press and the release, which is shorter than a screenshot's round trip.
   The samples are kept, so the record shows the state was real.

A press is destructive - it runs the control's own handler, which can switch a
tab or stop a lease - which is why each control gets its own document, and why
every press records the requests it caused (`active.sideEffects`).

Each state also carries **control probes**: an unselected display row and a
copyable value, both of which have a `:hover` rule today. If those two stop
changing, the pointer never landed and every null result beside them is a
broken probe rather than a finding. They are the reason a FAIL on the tab next
to them can be believed.

### Keyboard focus does not reach this window

`document.hasFocus()` is false in the automation window - before a real click,
after it, and after real key presses - so `:focus` and `:focus-visible` cannot
match even though `document.activeElement` is set. Safari also only tabs through
buttons when Keyboard Navigation is on. That is measured once per run and stored
as `harness.focusReachability` (`documentHasFocusAfterClick`, a four-press
`tabWalk`, a programmatic focus), and each control's `focus` block says
`captured: false` with that reason instead of pretending the style did not
change. The focus columns are therefore **not** a verdict on the page: they are
an honest "this window cannot see it", waiting for a machine where it can.

## The typed control, the editor and the confirm row (19, 20, 21)

Typing is real too: `page_interactions type` sends keystrokes into the node the
page exposes, so WebKit's own editing runs. The node is found by ordinal - the
accessibility tree lists inputs in document order and nothing else identifies
them - and the count the page reports is checked against the count parsed out of
the tree; a mismatch downgrades the drive to `value` + one `input` event and
says so in `typed.how` / `editor.phases[n].how`. Node UIDs are a counter that
changes between runs, so they are used to drive and never written to the record.

**D3** (`21-typed-bitrate`): the main capture types `40` into the Bitrate number
(four times the slider's own max of `10`), so the PNG shows the typed state.
The drive then repeats it in a fresh document, reads the slider and the number
before and after, and finally clicks Apply and reads **the body the page actually
posted** from the fixture server:

    slider.max      10 -> 10     (D3 says it should grow to 40)
    slider.value     8 -> 10     (clamped, while the number says 40)
    draft.bitrate     - -> 40
    POST /api/settings  {"bitrate": 40000000, ...}   (40 Mbps)

That is the whole defect in four numbers: the slider never grows, it silently
pins itself at its old max, and the wire carries the value nobody could see.

**D7** (`19-editor-add-host`, `20-delete-confirm`): the editor's primary button
is read with zero, one and two fields filled (`disabled`, label, background,
opacity); the confirm row is read after clicking the `×`, and both buttons are
recorded with their computed fills, so "which one is the filled one" is a
number (`fill.delete` vs `fill.cancel`, from the alpha of `background-color`)
rather than an opinion.

## The clamped window (16)

Every other state is shot in a window exactly as tall as the page, which cannot
answer D4. State 16 is 24 leases (1159 px) shot in a window held at the
popover's own clamp - read from the ref's `dz/MenuUI.swift`, so it is 720 at
5309ac1 and the screen budget after D4. The record has:

* `document.scrollHeight` vs `scrollHeight` of the window, and the share of the
  panel that is below the fold;
* `overflowY` for both `html` and `body`, and the **effective** one plus where
  it came from (CSS propagates the root's overflow to the viewport, and the
  body's only when the root's is `visible`);
* where the panel's last element sits, before and after scrolling to the end;
* `verdict`: `fits` / `scrolls` / `clipped`.

One trap is recorded rather than hidden: the tool's own scroll action **moves
the page even when `overflow` is `hidden`**, so it is not a user scroll and the
`afterScrollingToTheEnd` block says as much. The scroller's computed overflow is
what decides whether a person can scroll; the geometry only says how much there
is.
## 2x: `--dpr 2`

Every state above is shot in Safari at `devicePixelRatio` 1, which is not the
screen the panel ships on. At 1x a `0.5px` border is *computed as 1px* and drawn
one whole CSS pixel thick - twice what the stylesheet asked for - so every
hairline in every 1x PNG is heavier than the real panel's. WebDriver cannot set
devicePixelRatio and this Mac has no Retina display, so the only way to see the
shipped rasterisation is to ask WebKit itself.

`scripts/ui-verify/harness/tools/wk2x.swift` is a ~200-line WKWebView host, compiled on demand into
`.agents/tmp/verify/harness/wk2x`. It loads the same served page from the same fixture server, sets
`pageZoom = 2` in a 760 pt view (so the page lays out in 380 CSS px, the
popover's own width), and reports `window.devicePixelRatio == 2` from inside the
page. The PNG is 760 px wide, two device pixels per CSS pixel.

    sh scripts/ui-verify/harness/shoot.sh 5309ac1 out/head-2x --dpr 2

What it changes, measured (5309ac1, the same states):

| | 1x (Safari) | 2x (WKWebView) |
|---|---|---|
| `page.dpr` | 1 | 2 |
| `.row + .row` asks for | 0.5 px | 0.5 px |
| `.row + .row` computed border | 1 px | 0.5 px |
| what the PNG shows | **1.0 CSS px thick** | **0.5 CSS px thick** |
| PNG | 380 x H | 760 x 2H |

The hairline numbers are the point: the same rule, `border-top: .5px solid`,
renders one device pixel either way, which is 1.0 CSS px at 1x and 0.5 at 2x.
`DPR.hairline-exact` is FAIL in the 1x run and PASS in the 2x run of the same
ref - the same probe, both directions, so it is not a decoration.

### What the 2x mode cannot do

* **No pointer and no keyboard.** It is a WKWebView, not a WebDriver: the input
  states (17, 18) and the typed/editor/confirm drives exist only in the 1x run,
  and `state.notApplicable` says so. Hairlines and geometry do not need them.
* **No mid-page fixture change.** `15-perms-regained` changes the fixture while
  the page is open; the 2x renderer runs one document at a time, so that state is
  skipped there and recorded as skipped (not silently missing).
* **Page zoom is not a Retina screen.** `pageZoom = 2` multiplies the CSS lengths
  before layout, so glyph advances are quantised at 2x and text can measure
  slightly differently: `04-long-list-12` is 631 px at 1x and 614 at 2x, and the
  mcp-line wraps one time fewer. The **pixels and the hairline thickness are
  exact**; the heights are the 1x run's to own. If the two ever disagree about a
  height by more than a couple of points, that is this, not the page.
* **Offscreen it does not animate.** WebKit stops running
  `requestAnimationFrame` for a window that is off screen, and the page reports
  its height from a frame callback - so the renderer's window is on screen at
  `alphaValue = 0`. Invisible, but it is a window.

## The probe gate

`states.json` ends each state with `probes`: a claim, the measurement, and
PASS/FAIL. A probe that cannot fail is a decoration, so each one is written so
the page as committed fails it, and the run prints them grouped by probe id
(the same border in eight states is one finding, not eight):

| probe | decision | claim | 5309ac1 | candidate 15e6a461 |
|---|---|---|---|---|
| `D8.tab-hover` | D8 | an unselected tab gains the quiet hover | FAIL | PASS |
| `D8.quit-hover` | D8 | Quit gains the quiet hover | FAIL | PASS |
| `D8.selected-display-hover` | D8 | the selected display row gains a hover | FAIL | PASS |
| `CTRL.display-hover` | - | *control*: the unselected row's hover works | PASS | PASS |
| `CTRL.copyable-hover` | - | *control*: a copyable's hover works | PASS | PASS |
| `CTRL.small-press` | - | *control*: a press can be photographed | PASS | PASS |
| `D3.control-found` | D3 | the Bitrate row has a slider and a number | PASS | PASS |
| `D3.slider-max-grows` | D3 | a typed 40 grows the slider's max | FAIL | PASS |
| `D3.slider-shows-typed` | D3 | the slider shows the typed value | FAIL | PASS |
| `D3.wire-matches-slider` | D3 | the wire matches the slider | FAIL | PASS |
| `D7.confirm-row` | D7 | the row asks for its own confirmation | PASS | PASS |
| `D7.delete-filled` | D7 | Delete is the filled one | FAIL | PASS |
| `EDITOR.disabled-when-empty` | - | 0 fields disables the primary action | PASS | PASS |
| `EDITOR.enabled-when-full` | - | 2 fields enable it, 1 does not | PASS | PASS |
| `D4.page-scrolls` | D4 | a page taller than the window scrolls | FAIL | PASS |
| `DPR.hairline-exact` | hairlines | a `0.5px` border is drawn 0.5 px | FAIL | FAIL at 1x, PASS at 2x |

5309ac1: 26 probes, 8 pass / 18 FAIL. The frozen candidate: 26 probes, 16 pass / 10 FAIL,
and all ten are `DPR.hairline-exact` - which is the *instrument* being 1x, not the page.
Every page decision in the list flips. That is the other half of the proof: a probe that
cannot pass on a fixed page is as worthless as one that cannot fail on a broken one.

`note` on each probe says what would have to change to flip it, and `observed`
carries the numbers it was decided on.
## The slow drag (`drag.sh`)

The one input this harness could not produce was a **held** drag: WebDriver's
click is atomic (press and release in one call), and a synthetic DOM event does
not enter WebKit's own slider code. So the reported slider bug - "you drag and
the thumb stops halfway" - was outside every instrument here.

`drag.sh` is a second host, `scripts/ui-verify/harness/tools/dragdrive.swift`: a real WKWebView fed real
NSEvents through the window's responder chain, with the button held down between
moves. It loads the same materialised page and the same fixture state as
`shoot.sh`, and reads the page after every move:

    sh scripts/ui-verify/harness/drag.sh HEAD
    sh scripts/ui-verify/harness/drag.sh work --row "Frame rate" --trigger push
    sh scripts/ui-verify/harness/drag.sh HEAD --trigger refresh --expect lost
    sh scripts/ui-verify/harness/drag.sh work --resize-at 20 --resize-height 520

The first argument is `HEAD` (`git show HEAD:dz/index.html`), `work`
(`dz/index.html`, generated - run `sh scripts/build-ui.sh` first), a git ref or
a page path - so a before/after pair is two runs of the same command on the same
instrument. Output goes under `$UI_VERIFY_OUT/harness-drag` (default
`.agents/tmp/verify/harness-drag`).

### The row it prints

One line per move, and after the release:

| column | what it is |
|---|---|
| `value` / `box` | the range's own value and the value box's text (the number input, or `Auto`) |
| `same` | whether the node under the pointer is still the node that was pressed |
| `ptr` | whether the page's document-level `pointermove` still lands on that node |
| `active` | `document.activeElement` - `BODY` for the whole drag: a range is never focused by a press, which is why `isTyping()` cannot guard it |
| `held` / `defer` | the page's own `sliderHeld` and `deferredRender` |
| `appH` / `innerH` | the page's measured height and the window's: the only things the popover can resize |
| `rnd` | renders the page ran; a render is what replaces the row |

`--trigger` decides what happens halfway through the drag:

- `none` - the control: a plain slow drag.
- `refresh` - `refresh(false)` with the fixture unchanged. On a page whose tab
  switch did not record the signature, this paints anyway.
- `push` - the fixture changes and `refresh(false)` runs, which is the call
  `dz/AppDelegate.swift` makes on every state change. The panel is brought up to
  date before the press, so the stale-tab defect above cannot be what the push
  test measured.

After the release the host waits 450 ms (the deferred render, if any), then
presses Apply for real; the fixture server's recorded `/api/settings` body is
printed as `Apply sent`, so "the draft is the value and Apply sends it" is a
measurement, not a reading of the code.

`--expect held|lost` turns the report into a gate (exit 4 on a miss); without it
the command always exits 0 and just says `VERDICT ...`. A `LOST at move-N` means
the pressed node was replaced mid-drag: every later move still reaches the page,
but not the slider that was dragging, so the value stays where the rebuild left
it and Apply sends that instead of where the person let go.

`--resize-at N --resize-height H` resizes the window at move N, the way the
popover's `preferredContentSize` resizes the web view; it is the control for
"the panel moved under the pointer", and the drag survives it.

## What this harness cannot see

1. **The popover's glass.** The real page is a transparent WKWebView over the
   popover's own material (`MenuUI.swift:116-128`). Here it composites over
   Safari's canvas (flat, near-black in dark mode). So `--fill`,
   `--fill-strong`, hairlines and any glass-dependent contrast judgement are
   NOT measured - only the alpha values in `background-color` are, and those
   are recorded, so you can compute them for any backdrop. The PNG shows one
   flat backdrop.
2. **The native overlays.** `#about-icon` and `#perms .perm img` are holes the
   native side fills with an `NSImageView` (`MenuUI.swift:210-253`). In the
   about PNG the icon is simply absent; in the permission card it is drawn,
   but from a flat generated blue tile supplied by the fixture, not dz's icon.
   The frames are recorded (`dzAboutIcon`, `dzPermRect`), the icon pixels are
   not real.
3. **The arrow.** AppKit draws it, not the page. No PNG has it, and it is why
   the panel's real bottom edge is not the page's bottom edge.
4. **The window's own height animation.** `animate(to:)` steps the popover 10
   times at 60 Hz in AppKit. The harness records the page's `dzHeight` values
   and states an explicit model of what the popover would do with them; it does
   not run AppKit, and it resizes the browser instantly.
5. **A Retina screen.** `devicePixelRatio` is 1 in the 1x run, so half-point
   values rasterise as whole CSS pixels. `--dpr 2` reaches 2 device pixels per
   CSS pixel through `pageZoom`, which is exact for borders and hairlines but
   relayouts text (see "2x" above): it is a rasterisation, not the panel's
   screen.
6. **Keyboard focus.** `:focus` and `:focus-visible` cannot match in this
   automation window at all - `document.hasFocus()` is false after a real click
   and after real key presses, and Tab only reaches buttons with Keyboard
   Navigation on. Measured once per run (`harness.focusReachability`) and
   reported as `captured: false` with the reason, never as "no change".
7. **A user scroll.** The tool's scroll action moves the page even with
   `overflow: hidden`, so it cannot prove a person could scroll; the probe uses
   the scroller's computed overflow instead, and says which. A real wheel event
   cannot be sent.
8. **A drag.** Nothing drags: the drag-to-permission-list (`#perms .perm img`)
   and any press-and-move gesture are still unexercised. The copy-on-click
   overlay is half-covered - the click is real, the 900 ms overlay is not
   photographed.
9. **A native interaction.** The 2x renderer has no pointer or keyboard, so
   17, 18 and the typed/editor/confirm drives are 1x only; state 15 (a fixture
   change mid-page) is skipped there too, and recorded as skipped.
10. **Anything native-side.** `dz/MenuUI.swift` is only read, for the height
    clamp expression and the 380 pt width. There is no harness for the popover,
    the icon overlay, the drag overlay or the AX tree.
11. **Another machine's fonts.** `-apple-system` resolves to this Mac's SF Pro.
    A different macOS version moves every glyph box.
12. **The landing instant.** `land()` hides the inline row 10 ms after the
    240 ms flight ends, so the resting frame is not reliably among the samples.
    `landing` in animations.json is the last sampled frame, marked derived.
13. **Byte-identical PNGs** were not promised, and they are what happened: two
    runs on 5309ac1 gave the same 22 PNGs byte for byte and the same states.json
    byte for byte. compare.sh checks at the pixel level, which is the real claim.

## What it approximates

- **Fixtures** are plausible values shaped exactly like `MCPServer.swift`
  answers, not recorded from a live dz.app. Text widths follow from the names,
  tokens, addresses and versions chosen in `fixtures.py`.
- **Icons**: one generated 96x96 blue PNG for both `appIcon` and every lease
  icon.
- **`nativeClampedHeight`** comes from a regex over `dz/MenuUI.swift`
  (`max(58, min(720, raw))`), with an explicit fallback and a note when the
  expression changes shape.
- **The freezes** are 120 ms / 40 ms of *transition time* on each transition,
  with the page's short timers held. They are the only way to photograph those
  instants; they are not frames a real run can produce, because a real run does
  not stop.
- **Transition durations in `found`** are the ones WebKit actually assigned,
  which can differ from what the CSS asked for: WebKit shortens a retargeted
  transition (a 220 ms fade reversed mid-way showed up as 67.841 ms).
- **The landing delta** is derived from the last sampled frame, not from the
  frame at rest.
- **The 2x rasterisation** comes from `pageZoom = 2`, not from a Retina screen
  (this Mac has none). It is exact for borders, hairlines and every pixel; it
  is not exact for text, because zoom multiplies the CSS lengths before layout
  (see "2x" above).
- **The fixture server** also records every POST body, which is how the D3 probe
  reads the payload the Apply path really sends instead of re-deriving it from
  the page's own log line.
