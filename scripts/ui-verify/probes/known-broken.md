# known-broken: the 14 items a rewrite must not preserve

Owner: a3b (probe runner). Source: U3's measured list, passed verbatim by lead.
The gate is `scripts/ui-verify/probes/probes.sh <ref>`. Every id below must print
`FAIL` against HEAD (`git show 5309ac1:dz/index.html`) and `PASS` against a page
that has been fixed. An id that passes on HEAD cannot tell before from after.

| id  | one line | FIXED means (what the gate asserts) |
|-----|----------|-------------------------------------|
| K1  | `.title .app` inherits the page-container rule: computed padding `9px 14px 6px`, width 205.2px, box 31px tall inside a 37px row; every lease row inflated ~15px | padding `0px`; row height = glyph 28 + 12 |
| K2  | Parity line clipped: `.sub` clientWidth 166 vs scrollWidth 264 (98px, 37% never visible) | scrollWidth - clientWidth == 0 (it wraps) |
| K3  | Permissions regained leaves an empty panel: after ax:false->true the tabs re-enable but `#panel-agents` stays hidden; .app is 55pt of head with nothing under it | `#panel-agents.hidden === false` after the permitted state renders |
| K4  | About keeps the permission card on screen and centres the row on `.app`: with no perms .app 135, row y 48.5 (centre 67.5) vs head centre 29; the native perm drag icon overlaps the About icon | `#perms` hidden in about mode; row centre == head centre |
| K5  | About row sits 1.5px above the head axis even in the normal case (page padding 9 top / 6 bottom: row centre 27.5, head centre 29) | the two centres equal within 0.5px |
| K6  | `dzPermRect` posts height 41 for a 38x38 icon (unstyled wrapper div, inline image adds a 3pt descender) | height === 38 |
| K7  | `.panel > :last-child` collapses the editor's bottom padding when it ends the panel: `8px 8px 0px` as last child vs `8px` mid-list; Add Host renders 66px with buttons on the border | padding-bottom 8px in both positions |
| K8  | About close flight lands ~3.5px low: .app re-grows 55->104 during the close so `#about-inline` re-centres while the transform interpolates; wordmark ends y~19, corner dz reappears at y 15.5 | the two y values agree within 0.5px |
| K9  | `fadeAboutContent(false, 0)` is not instant: `duration \|\| 200` turns 0 into 200ms, so .about-icon's transition at open reads `opacity 200ms ease-out` | the open-time transition is 0ms (immediate) |
| K10 | Rapid close->open inside 250ms: the pending land() runs after the reopen; body.className === 'about' with `#about-name` rect [0,0,0,0] | a visible wordmark rect after the third click |
| K11 | `dzAboutIcon {show:false}` is sent when the close STARTS, not when it lands (measured 103ms before the 250ms land) | the message lands with (or after) the flight, not a quarter second before |
| K12 | No hover on `.tabs button` or `#quit` while .mark/.display/.copyable/.linkish all have one; 9 hover rules, none for those two | a hover rule exists for both |
| K13 | The Apply label is discarded: 'Applied'/'Failed' is set, then refresh(true) rebuilds the button, so sampling at 500ms reads 'Apply' | the outcome is readable at 500ms after the click |
| K14 | signature() ignores foreground.agent and displays[].name/scale: changing only those leaves the panel text unchanged | a state push that changes only those repaints |

Not in this list (board decisions, not measured defects, do not gate them as K):
D1..D11 in `.agents/AGENTS.md`. Where a decision deliberately changes a value
(`.small` radius, `.stat` 7em, `.field .value` 24px, `.linkish` weight,
`.display .art` 26px, the D8 hover set), the gate asserts only the invariant, so a
rewrite is free to make the change.
