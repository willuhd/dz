# UI leanness — how to measure "much leaner" (a1b)

    sh scripts/ui-verify/lean/lean.sh HEAD            # the "before" ref (5309ac1)
    sh scripts/ui-verify/lean/lean.sh work            # the candidate on disk
    sh scripts/ui-verify/lean/lean.sh compare         # HEAD vs work, delta per row
    sh scripts/ui-verify/lean/lean.sh compare A B     # any two refs, delta = B - A
    sh scripts/ui-verify/lean/lean.sh list TAG [REF]  # the set behind a row
                          TAG: px classes built dead colours css-bodies
                               js-shapes js-px font-size gap border-radius

work = the generated dz/index.html (build it first: sh scripts/build-ui.sh, which
runs scripts/gen-index-html.py and re-checks it), plus dz/MenuUI.swift and
dz/AppDelegate.swift from the
working tree. Point UI_CANDIDATE at another page to measure that as "work". HEAD
or any git revision is read with: git show <rev>:dz/<file>.

The method for every row is in the header of lean.sh; the counting is in lean.py
beside it. The table carries no timestamp, no absolute path and no temporary
name, so the same tree measured twice prints the same bytes.

## HEAD @5309ac1
dz UI leanness   ref=HEAD  page=git
----------------------------------------  ------
index.html lines                            1038
MenuUI.swift lines                           304
AppDelegate.swift lines                      182
css: rules                                   109
css: classes defined                          65
css: classes built by js                      57
css: classes defined but never built           3
px: distinct values                           33
px: occurrences                              140
px (a1 selector): distinct values             31
px (a1 selector): occurrences                133
px in js string literals: distinct             2
px in js string literals: occurrences          3
font-size: distinct values                     8
font-size: occurrences                        22
font shorthand size: distinct                  4
font shorthand size: occurrences               5
gap: distinct values                           7
gap: occurrences                              23
border-radius: distinct values                 7
border-radius: occurrences                    17
colour literals hex/rgb/hsl: distinct          9
colour literals hex/rgb/hsl: occurrences      13
colour keywords: distinct                      2
colour keywords: occurrences                  19
js: decls distinct names                     156
js: decls bindings (raw)                     213
js: function declarations                     32
js: variable declarations                    181
index.html comment lines                     111
MenuUI.swift comment lines                    61
AppDelegate.swift comment lines               21
comment lines total                          193
dup: identical css rule bodies (groups)        9
dup: identical css rule bodies (excess)       14
dup: repeated property:value pairs            61
dup: excess occurrences of those pairs       212
dup: repeated js line shapes (groups)         83
dup: excess js lines                         308

## Against a1's numbers

Reproduced exactly: 1038 lines, 109 rules, 156 js declarations ("decls distinct
names"), and 31 px / 133 by the "px (a1 selector)" rows.

Not reproduced: a1 said 64 css classes; the file has 65 distinct class names.
"lean.sh list classes" prints all 65 -- none is a duplicate, a pseudo-element or
a keyword. Readings that would drop one give 62 (only classes the page builds),
63 (drop the one-letter .k/.v) or 56 (a selector regex that misses compound
selectors such as body.about); none is 64. So 64 was a miscount by one.

a4's 30 px / 132 is the same narrower selector with the negative also dropped
(-3px): hence one value and one occurrence below a1.

## What this table cannot tell you

- It does not measure appearance or behaviour. That is h0's harness.
- It does not count "removable lines". a1's ~96 is a judgement about what can go
  with zero visual change; this table only counts what is there.
- A duplicated idiom is a repeated shape, not a repeated intent. Two identical
  .5px hairline rules may be one intent written twice, or two dividers that
  happen to look alike; the row says "this text repeats", not "this repeat is
  wrong".
- Per-row deltas are directional, not a verdict: three small named helpers can
  make "js decls" go up while the file gets clearly leaner.
- "classes built by js" is the intersection of CSS class names with whole string
  literals in the script block (el()/button() arguments, className, classList,
  innerHTML, and class names passed through ternaries). A class name assembled by
  string concatenation would be invisible to it.
- Comment lines are whole-line comments only; turning three line comments into
  one doc-comment block moves that row without adding or removing bloat.
- Native points (CGFloat literals in MenuUI.swift / AppDelegate.swift) are not
  counted; this table's px rows are the page's CSS and its JS strings.
