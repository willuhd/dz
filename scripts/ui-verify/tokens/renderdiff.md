# renderdiff - the acceptance instrument for the rewrite

    sh scripts/ui-verify/tokens/renderdiff.sh <refA> <refB> [--expect FILE] [--options]

Refs are what `shoot.sh` takes: a git ref (`5309ac1`, `HEAD`), `work` for
`dz/index.html` (generated: build it first, see below), or a path to a page.

It answers one question, as a table instead of a claim: **do these two pages render
the same, and if not, exactly which values moved?** Per fixture state, per element,
per invariant property - and it prints only the values that differ.

## What it reuses

Nothing is a second browser stack. h0's harness supplies the browser
(one `safaridriver --mcp` session, real WebKit), h0's `fixtures.py` supplies all
22 states (including the ones h0 added for D1/D3/D4/D7: `16-clamped-24-leases`,
`17-inputs-remote`, `19-editor-add-host`, `20-delete-confirm`,
`21-typed-bitrate`), and h0's `js/inject.js` supplies the bridge stub recording
`dzHeight`/`dzPermRect`/`dzAboutIcon`. One fixture server per page, one browser
session, both pages driven through every state in the same **380 x 900** frame.
It takes h0's `harness/.run.lock`, so it refuses to run beside another h0 process
instead of killing its Safari.

A run is about 25 s: 22 states x 2 pages.

## The row

    state <TAB> element <TAB> property <TAB> A <TAB> B <TAB> delta

* **element** is a markup path: `tag.class[n]` segments built from the nearest id
  ancestor (or from `html` when there is none), `[n]` only when siblings share the
  same tag+class signature. The same element therefore has the same name on both
  pages while its markup path is unchanged, e.g.
  `#panel-agents/div.row[12]/div.row-actions/button.small`.
* **delta** is B - A when both values are numbers or `px` (`+1`, `-6`, `+6.47`),
  `-` otherwise (colours, keywords, matrices).
* Tabs and newlines inside a value are printed as spaces; `diff.json` keeps the raw
  value.

## The properties (`render-props.tsv`)

* **E1-E6** are `invariants.tsv` verbatim (type, box, space, shape, paint, geometry):
  renderdiff and diffcheck mean the same thing by "invariant".
* **E7-render** is what a rewrite can also change and a reviewer must see: overflow
  and clipping (D10 is a wrapping decision), position, alignment, border styles,
  shadows, filters.
* **E8-text** is each element's own text nodes, whitespace-collapsed, 80 chars.
* **E9-bridge** is the three bridge channels, compared at their **settled** value.
* `rect.x/y/w/h` are always compared (E6-geom); they are not computed style.

An element that has no box on either page is **not compared** (a render diff has
nothing to say about something that is not rendered); the count is printed and in
`diff.json`.

## Verdicts

| code | kind | meaning | exit |
|---|---|---|---|
| (a) | `IDENTICAL` | zero differing rows | 0 |
| (b) | `EXPECTED` | every differing row is claimed by the expectations file, and every expectation fired | 0 |
| (c) | `UNEXPECTED` | at least one row nobody claimed (c1); no expectations file means every row is unlisted | 1 |
| (c) | `PARTIAL` | every row is claimed, but a listed change did **not** happen (c2) | 1 |
| - | `REFUSED` | a page that cannot be rendered as one document (unbalanced `<style>`, missing `</head>`/`<body>`, not UTF-8), or the harness lock is held | 3 |

## Expectations file

TSV, `#` comments and blank lines ignored. `expect-u1.tsv` is the worked example:

    # state <TAB> element <TAB> property <TAB> A <TAB> B [<TAB> note]
    *	*button.small*	border-*-radius	5px	6px	U1 .small gets the control corner (5 -> 6)

Every field is an fnmatch glob (`*` spans `/` too). `A` and `B` may be `*` to accept
any value, which is how you say "this element's width may move" without listing
every state. The two characters `""` mean the empty string, for the rows that
legitimately carry one - an element's own text goes empty when the text moves into
a child element, and "empty" is a stronger, checkable claim than "anything". The note is echoed on every row the line claims, so the table says
which decision owns the row, and `diff.json` carries it as `expectedNote`.

Write one line per decision, not one line per row: D1 is one line on `span.app`
`padding-*`, U1 is one line on `*button.small*` `border-*-radius`.

## Outputs

`diff.json` (schema `dz-ui-tokens/renderdiff/1`) has: `a`/`b` (label, origin,
bytes, sha256), `engine`, `states` (requested/compared/skipped, the actions driven,
page errors), `coverage` (element pairs, values per element, values, elements not
compared, the property lists), `summary` (rows and counts `byState`, `byElement`
(tag+class signature), `byElementPath` (full locator), `byProperty`, `byGroup`),
`rows` (every row with `group`, `signature`, `expectedLine`, `expectedNote`),
`expectations` (every line with its fired count, plus `unmet`), `verdict`, and
`blind` - the list below, written into every report so it cannot be forgotten.
The same table is also written as `diff.tsv`.

## Calibration - what the identical pair forced

The first proof (5309ac1 vs itself) is the instrument's own test, and it failed
twice before it passed:

1. **The frame must be set before the measured load.** 5309ac1 posts `dzPermRect`
   from the permission card's rect while the page loads. Loading into whatever
   window the previous state left behind made that value depend on state order:
   the identical pair reported `dzPermRect x = 431.27 vs 109.27` in
   `00-no-permissions`. Now the viewport is set to 380 x 900 before every
   navigation (safaridriver cannot size a window with no tab, so the session's
   first load is a discarded primer).
2. **Settled, not last.** Comparing every message a channel ever sent made
   `dzHeight` differ by a boot transient (`104 | 276` vs `276`); comparing only
   the last message let a load-time race through in `15-perms-regained`. Now the
   capture waits for the images to decode and for the bridge record to stop
   changing (`wait_quiet`: three consecutive reads, no new message), then compares
   the settled value.

After both fixes, three consecutive runs are byte-identical.

## The three proofs

| pair | B | rows | verdict |
|---|---|---|---|
| 1 | `5309ac1` again | 0 of 72,044 values | (a) IDENTICAL, exit 0, three runs byte-identical |
| 2 | 5309ac1 + U1 alone | 224 over 22 states, 52 over states 02+04 | (b) EXPECTED, every row is `border-*-radius` on `button.small`, `5px -> 6px`, `+1` |
| 3 | the frozen candidate page (995 lines, sha256 e2367963...) | 2371 | (c) UNEXPECTED, no expectations supplied |

Pair 2 in detail: the 4 corner longhands on 56 rendered `.small` buttons across 14
states - 224 values, all of them the one declaration U1 changes, zero rows on any
other property (by property: 56 + 56 + 56 + 56; by group: E4-shape 224). Restricted
to states 02+04 it is exactly the 52 a4b measured, which is the cross-check.

## What it cannot see

Written into every `diff.json` as `blind`:

1. **hover, focus, focus-visible, active** - no fixture state drives a real pointer
   or keyboard focus, so rules that apply only there are never computed.
2. **typing** - `.editor` inputs render empty; D3's own path (a value above a
   slider's max) is not measured here.
3. **scroll** - the frame is fixed at 380 x 900, so content taller than that is
   measured where it is clipped, not where it is scrolled to.
4. **the native window** - the popover's real height clamp, the glass behind the
   page and the display's dpr are AppKit facts a browser cannot see.
5. **pixels** - computed values and laid-out boxes, not images: anti-aliasing, image
   content and sub-pixel rounding inside the same computed value are invisible.
6. **element identity** - the markup path. A renamed class reads as one element gone
   and one new one (counted once, not once per property); `--match pos` pairs by
   document position instead, which shows property deltas across a rename but is
   only meaningful while the two pages still have the same shape.
7. **external resources** - the fixture server 404s anything external, so the page is
   measured as it renders without them (reported as `BLIND` in the header).
8. **the fixtures' own interactions** - `17-inputs-remote`, `18-inputs-agents`,
   `19-editor-add-host`, `20-delete-confirm` and `21-typed-bitrate` describe a
   hover, press or keystroke in h0's vocabulary; renderdiff renders the state
   *before* that interaction. The interactions are h0's and a3b's to measure.
9. **timing** - two pages are compared at the same nominal moment in the same state;
   this is not a frame-by-frame animation proof. States 13 and 14 freeze transitions
   at a fixed millisecond precisely so that they are comparable at all.

## Options

    --expect FILE     the intended changes (default: none)
    --props FILE      the property list (default: render-props.tsv)
    --states 02,04    only states whose name starts with one of these prefixes
    --match pos       pair elements by document position instead of markup path
    --out DIR         where diff.json and diff.tsv land
    --max-rows N      cap the printed table; the verdict, the counts and diff.json
                      are always whole
