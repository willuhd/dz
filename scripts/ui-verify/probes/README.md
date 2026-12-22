# probes — the gate

    sh scripts/ui-verify/probes/probes.sh HEAD      # the baseline, git show 5309ac1:dz/index.html
    sh scripts/ui-verify/probes/probes.sh work      # the working-tree dz/index.html
    sh scripts/ui-verify/probes/probes.sh path/to/candidate.html   # any file
    sh scripts/ui-verify/probes/probes.sh <git-ref>  # any ref: git show <ref>:dz/index.html

68 probes (14 known-broken + 45 invariants + 9 board defects), ~50 s. Two runs on the
same ref are byte-identical. On the current page:

    PASS C4
    PASS K6
    ...
    68 pass, 0 fail
    known-broken (K, must all fail on HEAD): 0/14 fail   invariants (I, must all pass): 45/45 pass   board defects (B, fail until fixed): 0/9 fail

and on the pinned baseline (`probes.sh 5309ac1`) it is 45 pass, 23 fail — the 14
known-broken items and the 9 board defects are supposed to be red there.

`work` is the **generated** `dz/index.html`: run `sh scripts/build-ui.sh` (it is what
the target's "Generate dz/index.html" phase runs) before judging the working tree, or
this scores the last build. `python3 scripts/gen-index-html.py --check` says whether
the page on disk is stale.

Extras: `--only K1,K2,A3` (a subset), `--dump <case,...>` (raw measurements, no verdicts).

## What it is

A real WKWebView (the engine the popover uses), 380pt wide, loading the page over a
fixture server that answers /api/state, driven by a staged probe binary
(`probe.swift` -> `probe`). States that cannot be synthesised from the page alone are
injected before render as fixtures, and the fixtures are h0's
(`../harness/fixtures.py`) - not a second set. Where motion matters the case freezes
`document.getAnimations()` at a chosen instant first, so a verdict is a comparison,
not a sampled timeline.

The bridge is the real one: dzHeight, dzPermRect and dzAboutIcon arrive at a
WKScriptMessageHandler, so the C probes and K6/K11 read the messages the app would
receive, with their order preserved.

## Three classes

| class | meaning | on HEAD |
|-------|---------|---------|
| K1..K14 | the known-broken list in `known-broken.md`. A rewrite must not preserve them. | all 14 FAIL; all 14 PASS on a fixed page |
| A*/B*/C*/D*/E* | invariants: the look, the motion, the bridge, the interactions, the states | all 44 PASS, and every one is proved to FAIL when broken |
| B101..B108 | board-decided defects outside the 14 (D3 typed range, D4 scroll, D5 the card, D6 D3's failed apply, D7 Delete fill, D13 the wrapping sentence, U7 the separators) | all 9 FAIL until fixed |

Where a decision deliberately changes a value (.small radius, .stat 7em, .field .value
24px, .linkish weight, .display .art 26px, the D8 hover set) the invariants do not
assert the old value, so a rewrite is free to make the change.

## Proof that a green line means something

    python3 scripts/ui-verify/probes/selftest.py

Three runs, each generated from the baseline by string edits, all in `selftest/`:

1. `fixed.html` - one minimal fix per known-broken item. Every K must flip FAIL -> PASS,
   and no invariant may break.
2. `broken.html` - 11 targeted edits to the fixed page, one invariant each. Every named
   probe must turn FAIL, with no collateral failures elsewhere.
3. `sweep.html` - 31 further invariants damaged at once. Every named probe must notice,
   and a 7-probe control set must stay green, which proves the page is still alive and
   the red lines are the edits rather than a crash.

## The probes

Cases (one browser launch each): shell (a lease, tokens, type, hover rules, idle
traffic), app-leases (two one-line rows), leases (two window leases), perms (no
permissions, then a permitted push), about, about-rapid, about-noperms,
settings-client, settings-idle, remote-idle (tabs, delete confirm, editor), hosting,
remoting, foreground, hang (a state request that never answers), sig-agent /
sig-displays (a push that changes only a signature field), clamped (a 631pt page in a
420pt window).

| id | what it measures |
|----|------------------|
| A1 | the five tokens are on the color-mix branch |
| A2 | body type: 13px, -apple-system, cursor default, unselectable |
| A3 | .app: 380 wide, padding 9/14/6, border-box |
| A4 | head: flex, centre, gap 6, min-height 40 |
| A5 | the corner wordmark: 28x28, 23px/350, letter-spacing .2, radius 7 |
| A6 | the tab strip: gap 1, padding 2, radius 7; a tab 23pt / 12px |
| A7 | Quit: 23pt, 12px, destructive red |
| A8 | a small button: 23pt, 12px, padding 0 9 |
| A9 | a number input: 25pt, padding 0 7, radius 6, 12px, tabular |
| A10 | the lease row: glyph 28x28 radius 7, gap 9, padding 6 |
| A11 | a settings row: 78px 1fr 92px, gap 8 |
| A12 | About: wordmark 300 24px, icon slot 38x38 |
| A14 | the empty state reads 'No apps owned / copy setup prompt' |
| B1 | the tabs and Quit carry the opacity .16s transition |
| B2 | the close flight is transform .24s cubic-bezier(.16,1,.3,1) |
| B3 | the tabs are laid out again and visible 238ms into the close |
| B4 | a copyable keeps background .12s |
| B5 | opening About starts the wordmark displaced (it really flies) |
| B6 | 1.2s of nothing produces no dzHeight: no timer repaints the page |
| C1 | dzHeight equals ceil(.app height) |
| C2 | postHeight never sends the same height twice in a row |
| C3 | a permitted page sends dzPermRect {show:false} |
| C4 | the permission screen's rect is the icon's own x/y |
| C5 | About posts dzAboutIcon {show:true} at the 38x38 slot |
| C6 | no bridge message carries a null or NaN field |
| C7 | the tallest page reports its true height (631) |
| D1 | a tab click selects one tab and shows one panel |
| D2 | delete confirm: one row, dimmed to .45, Cancel + Delete |
| D3 | editor: Add gated on both fields, Save gated on a change |
| D4 | copy on click: overlay 'Copied', text hidden, same width, clears |
| D5 | editing a saved host puts the editor in the host's place |
| D6 | Apply settles back to an enabled Apply with its primary style |
| D7 | the display picker: radiogroup, radios, exactly one checked |
| D8 | foreground: Deny + End Background & Allow, or Stop |
| E1 | no permissions: tabs disabled, no panel, the card and its two buttons |
| E2 | after permissions return the tabs enable and the card goes |
| E3 | two window leases: two rows, each naming its window, its token, Stop |
| E4 | hosting: Stop Sharing, This Mac disabled, four stat rows |
| E5 | connected as a client: identity card, four stats, 0.31% loss, Stop Remote |
| E6 | settings with no session: one row, port 3060 / 1024..65535 |
| E7 | settings on a client: six rows, 1920x1080, 96 kbps, auto 5% |
| E8 | About: the wordmark, version + GitHub, tabs gone |
| E9 | a request that never answers keeps the panel, releases at 4s, recovers |
| E10 | no page error in any state |
| A13 | D10's second half: every .sub outside the parity field keeps nowrap + ellipsis |
| B101 | a typed Bitrate above the slider's max is not silently clamped (D3) |
| B102 | a 631pt page in a 420pt window can scroll (D4) |
| B103 | Delete carries the danger fill or the 15% tint, Cancel is the ghost (D7) |
| B104 | a refused Apply shows 'Failed' at 500ms and the button comes back (D3/D6) |
| B105 | a refused Apply leaves a danger-coloured sentence, not just a label |
| B106 | #perms is a .panel and sits on the panels' margins (D5) |
| B107 | the About meta and the MCP line each carry one separator, U+00B7 (U7) |
| B108 | the foreground-request sentence is a `.note` that wraps at line-height 1.35 (D13) |

## Not implemented, and what each would need

- **D8, the third clause** (the selected display row gets a hover). WKWebView cannot
  synthesise :hover, and a CSSOM order/specificity simulation would pass a page that
  shows nothing on hover. It needs a real pointer over the page: dz's own `hover` on a
  persistent probe window, or safaridriver's native hover (h0's harness has the same
  blind spot).
- **D4, the native half** (min(visibleFrame.height - 96, raw) in MenuUI.swift). B102
  gates the page side only; the Swift clamp needs a built app and a real window.
- **K11 as an exact interval.** The gate asserts the order - no show:false while the
  wordmark is still flying - rather than '103ms before the land': the interval is not
  repeatable, the order is.
- **Glass, dpr, native overlays.** The About icon hole and the vibrancy are native
  views; a page probe sees an empty box where they are.

## Quiescence

Every run prints the hash of the gate's own files and re-hashes them at the end:

    instrument cases.py=… checks.py=… probe=… probe.swift=… probes.py=…
    ...
    instrument stable for the whole run (5 files hashed before and after)

If a file changed while the run was in flight the gate prints
`INSTRUMENT CHANGED MID-RUN (…): this verdict is void` and exits 3. This exists
because it happened: a run taken while checks.py was mid-edit reported two failures
(B103/B105) that were a NameError in the instrument, not the page.

## Not gated here, on purpose

- **U1–U6** (the seven unifications): the A probes deliberately do not assert
  values a decision is allowed to change. a4c's `renderdiff.sh` owns them.
- **The selected display row's hover** (D8's third clause): needs a real pointer;
  h0b is building pointer coverage.
- The native clamp (D4's Swift half), glass, dpr, native overlays.
