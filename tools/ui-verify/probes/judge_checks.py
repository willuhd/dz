#!/usr/bin/env python3
"""One-off judge checks: things the gate prints a verdict for without seeing.

Not part of the gate (no thresholds, no verdicts): it drives the same instrument
through two situations the case table does not contain, and prints the raw bridge
traffic so a human can read it.

  1. a PLAIN close (open -> close, no reopen): does dzAboutIcon ever say
     {show:false}?  Without this, a page that drops the message still passes K11.
  2. the parity line and the editor padding, read as values rather than as
     equalities, so "0 == 0" cannot pass for "8px == 8px".

    python3 judge_checks.py <ref|path>
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import probes    # noqa: E402
import cases     # noqa: E402

CASES = [
    {
        "name": "judge-plain-close",
        "fixture": "02-one-app-lease",
        "stages": [
            cases.js(r"""
await waitFor(() => document.querySelector('#panel-agents .row'), 5000);
document.getElementById('about').click();
await sleep(600);
return JSON.stringify({ opened: R(document.getElementById('about-name')) });"""),
            cases.js(r"""
document.getElementById('about').click();
await sleep(500);
return JSON.stringify({
  bodyClass: document.body.className,
  inlineHidden: document.getElementById('about-inline').hidden,
  markHTML: document.getElementById('about').innerHTML.slice(0, 40),
  markLabel: document.getElementById('about').getAttribute('aria-label'),
  nameRect: R(document.getElementById('about-name')) });"""),
        ],
        "queue": [],
        "size": (380, 700),
    },
    {
        "name": "judge-ellipsis-and-separator",
        "fixture": {"fixture": "01-no-leases",
                    "over": {"remote": {"expose": True, "address": "100.64.0.2", "token": "tok-xyz"}}},
        "stages": [
            cases.js(r"""
await waitFor(() => document.querySelector('#panel-agents .empty'), 5000);
document.querySelector('.tabs [data-tab="remote"]').click();
await waitFor(() => document.querySelector('#panel-remote .mcp-line'), 4000);
const seg = Array.from(document.querySelectorAll('#panel-remote .mcp-line .sep')).map(s => ({
  text: s.textContent, code: s.textContent.charCodeAt(0) }));
const line = document.getElementById('panel-remote');
return JSON.stringify({
  mcpLine: (document.querySelector('#panel-remote .mcp-line') || {}).textContent,
  separators: seg,
  pairs: Array.from(document.querySelectorAll('#panel-remote .mcp-line .copyable .text')).map(t => t.textContent) });"""),
        ],
        "queue": [],
        "size": (380, 700),
    },
    {
        "name": "judge-row-ellipsis",
        "fixture": "03-two-window-leases",
        "stages": [
            cases.js(r"""
await waitFor(() => document.querySelectorAll('#panel-agents .row').length === 2, 5000);
const sub = document.querySelector('#panel-agents .row .sub');
const s = sub ? getComputedStyle(sub) : null;
return JSON.stringify({
  subText: sub ? sub.textContent : null,
  whiteSpace: s ? s.whiteSpace : null, overflow: s ? s.overflow : null,
  textOverflow: s ? s.textOverflow : null,
  clipped: sub ? sub.scrollWidth > sub.clientWidth + 1 : null });"""),
        ],
        "queue": [],
        "size": (380, 700),
    },
]



def main(argv):
    ref = argv[1] if len(argv) > 1 else "HEAD"
    html, meta = probes.resolve(ref)
    print("ref %s: %s\n" % (meta["ref"], meta["what"]))
    for case in CASES:
        result = probes.run_case(html, case)
        for index in sorted(result["stages"]):
            print("stage %d: %s" % (index, result["stages"][index]))
        for index in sorted(result["logs"]):
            icons = [e for e in result["logs"][index] if e["n"] == "dzAboutIcon"]
            print("log   %d dzAboutIcon: %s" % (index, icons if icons else "nothing"))
        print("all dzAboutIcon this case: %s"
              % [e["b"] for i in sorted(result["logs"]) for e in result["logs"][i]
                 if e["n"] == "dzAboutIcon"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
