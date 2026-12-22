#!/usr/bin/env python3
"""Self-test for the probe runner: proves the gate can tell before from after.

Two pages are generated from the baseline (git show 5309ac1:dz/index.html):

  selftest/fixed.html   the baseline with one minimal fix per known-broken item.
                        Every K probe must flip FAIL -> PASS, and no invariant
                        may break: a probe that cannot pass is not a gate.
  selftest/broken.html  the SAME fixed page with targeted damage: one invariant
                        broken at a time. Every named probe must turn FAIL while
                        the rest stay PASS, which is what makes a green run mean
                        something.

    python3 scripts/ui-verify/probes/selftest.py            # both halves
    python3 scripts/ui-verify/probes/selftest.py --fixed    # only the 14

The three generated pages and their logs are output, not instrument, so they go
to the scratch output root (.agents/tmp/verify/probes/selftest by default,
override with UI_VERIFY_OUT) and never into the checkout.
"""
import argparse
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
OUT_ROOT = os.environ.get("UI_VERIFY_OUT") or os.path.join(ROOT, ".agents", "tmp", "verify")
SELFTEST = os.path.join(OUT_ROOT, "probes", "selftest")
BASELINE = "5309ac1"

# One minimal edit per known-broken item. Each is the fix its owner would make;
# none is a redesign.
FIXES = [
    # K1  scope the page container's padding off the lease-row app name
    ("  .title .app{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}",
     "  .title .app{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;width:auto;padding:0}"),
    # K2  let the parity line wrap
    ("  .field{display:grid;grid-template-columns:78px 1fr 92px;align-items:center;gap:8px;padding:3px 0}",
     "  .field{display:grid;grid-template-columns:78px 1fr 92px;align-items:center;gap:8px;padding:3px 0}\n"
     "  .field .sub{white-space:normal;overflow:visible}"),
    # K3  a rendered tab is a shown tab
    ("  if (tab === 'agents') renderAgents(s);",
     "  for (const name of ['agents','remote','settings']) $('panel-' + name).hidden = name !== tab;\n"
     "  if (tab === 'agents') renderAgents(s);"),
    # K4/K5  hide the permission card in About mode, and let the About row live in
    # the head (40pt) instead of in the re-growing .app - one positioned ancestor,
    # the same one in both modes, which is also what stops the landing drifting.
    ("  body.about .tabs,body.about #quit{display:none}",
     "  body.about .tabs,body.about #quit{display:none}\n  body.about #perms{display:none}"),
    ("  body.about .app{position:relative}\n  body.about .head{position:static}\n", ""),
    # K6  the icon is the box that is measured
    ("  .perm img{width:38px;height:38px;border-radius:9px}",
     "  .perm img{width:38px;height:38px;border-radius:9px;display:block}"),
    # K7  the panel's last-child rule must not eat the editor's padding
    ("  .panel > :last-child{margin-bottom:0;padding-bottom:0}",
     "  .panel > :last-child{margin-bottom:0;padding-bottom:0}\n"
     "  .panel > .editor:last-child{padding-bottom:8px}"),
    # K8 rides on K4/K5: with the row's containing block pinned to the head, the
    # .app re-growing during the close no longer moves the row under the flight.
    # K11 the icon hole closes when the corner comes back, not when the wordmark leaves
    ("""  aboutClosing = true;
  postAboutIcon();
  mark.style.transition = 'opacity .1s linear';""",
     """  aboutClosing = true;
  mark.style.transition = 'opacity .1s linear';"""),

    # K9  0 must mean 0
    ("    node.style.transition = 'opacity ' + (duration || 200) + 'ms ease-out';",
     "    node.style.transition = 'opacity ' + (duration === undefined ? 200 : duration) + 'ms ease-out';"),
    # K10 a landing from a flight that was interrupted must not fire
    ("""  const land = () => {
    aboutClosing = false;""",
     """  const land = () => {
    if (aboutOpen) return;
    aboutClosing = false;
    postAboutIcon();"""),
    # K11 rides on K8/K10: the early postAboutIcon() goes with the K8 edit and
    # land() now posts it, so the hole closes when the wordmark lands.
    # K12 the quiet field hover on the two controls that had none
    ("  .quit{height:23px;padding:0 9px;font-size:12px;border-radius:6px;background:transparent;color:#ff453a}",
     "  .quit{height:23px;padding:0 9px;font-size:12px;border-radius:6px;background:transparent;color:#ff453a}\n"
     "  .tabs button:hover{background:var(--field)}\n"
     "  #quit:hover{background:var(--field)}"),
    # K13 keep the outcome on screen; rebuild when it is done being read
    ("""    apply.textContent = ok ? 'Applied' : 'Failed';
    draft.settings = {};
    await refresh(true);
    setTimeout(() => {
      apply.textContent = 'Apply';
      apply.classList.add('primary');
      apply.disabled = false;
    }, ok ? 900 : 1200);""",
     """    apply.textContent = ok ? 'Applied' : 'Failed';
    draft.settings = {};
    setTimeout(() => {
      apply.textContent = 'Apply';
      apply.classList.add('primary');
      apply.disabled = false;
      refresh(true);
    }, ok ? 900 : 1200);"""),
    # K14 the signature has to include what the panel paints
    ("    displays:(s.displays||[]).map(d=>[d.id,d.width,d.height]),",
     "    displays:(s.displays||[]).map(d=>[d.id,d.width,d.height,d.name,d.scale]),"),
    ("    fg:s.foreground?[s.foreground.mode,s.foreground.requestId,s.foreground.observation]:null",
     "    fg:s.foreground?[s.foreground.mode,s.foreground.requestId,s.foreground.observation,"
     "s.foreground.agent]:null"),
]

# Board rulings the gate encodes that are not among the 14. The fixed page has to
# satisfy these too, otherwise an invariant that encodes a decision could never be
# shown green anywhere.
DECISIONS = [
    # D13: the foreground-request sentence is an ask, not a label: .sub -> .note,
    # line-height 1.35, so it wraps instead of being cut.
    ("  .hint{font-size:11px;", "  .note{line-height:1.35}\n  .hint{font-size:11px;"),
    ("el('div','sub',(fg.agent||'An agent')+' wants full control of this Mac.')",
     "el('div','note',(fg.agent||'An agent')+' wants full control of this Mac.')"),
    ("el('div','sub',(fg.agent||'An agent')+' is controlling this Mac.')",
     "el('div','note',(fg.agent||'An agent')+' is controlling this Mac.')"),
]

# Targeted damage to the fixed page: (probe that must notice, old, new).
BREAKS = [
    ("A3", "  .app{width:100%;padding:9px 14px 6px;box-sizing:border-box}",
     "  .app{width:100%;padding:8px 14px 6px;box-sizing:border-box}"),
    ("A10", "  .glyph{width:28px;height:28px;border-radius:7px;", "  .glyph{width:28px;height:28px;border-radius:6px;"),
    ("A11", "  .field{display:grid;grid-template-columns:78px 1fr 92px;",
     "  .field{display:grid;grid-template-columns:78px 1fr 94px;"),
    ("A12", "  .about-name{font:300 24px/1 ", "  .about-name{font:400 24px/1 "),
    ("A1", "      --fill: color-mix(in srgb, CanvasText 8%, transparent);",
     "      --fill: rgba(255,255,255,.08);"),
    ("B1", "  .tabs,#quit{transition:opacity .16s ease-out}",
     "  .tabs,#quit{transition:opacity .18s ease-out}"),
    ("B4", "            transition:background .12s ease-out}",
     "            transition:background .15s ease-out}"),
    (("C1", "C7"), "  const h = Math.ceil(contentHeight());",
     "  const h = Math.ceil(contentHeight()) + 2;"),
    ("D1", "  for (const b of document.querySelectorAll('.tabs [data-tab]')) b.setAttribute('aria-selected', String(b.dataset.tab === name));",
     "  for (const b of document.querySelectorAll('.tabs [data-tab]')) b.setAttribute('aria-selected', 'true');"),
    ("D3", "  const refreshCommit = () => { commit.disabled = !usable(); };",
     "  const refreshCommit = () => { commit.disabled = false; };"),
    ("D4", "    span.append(el('span','overlay','Copied'));",
     "    span.append(el('span','overlay','Copied!'));"),
]

KNOWN = ["K%d" % n for n in range(1, 15)]

from sweep import SWEEP_TARGETS, SWEEP_CONTROLS  # noqa: E402,F401


def baseline():
    show = subprocess.run(["git", "-C", ROOT, "show", "%s:dz/index.html" % BASELINE],
                          capture_output=True)
    if show.returncode != 0:
        raise SystemExit("selftest: cannot read the baseline page from git")
    return show.stdout.decode("utf-8")


def apply(text, edits, label):
    """Apply (id, old, new) edits, one match each, in order."""
    for edit in edits:
        old, new = edit[-2], edit[-1]
        if text.count(old) != 1:
            raise SystemExit("selftest: %s: %d matches for %r" % (label, text.count(old), old[:70]))
        text = text.replace(old, new, 1)
    return text


def run(ref):
    """{id: (passed?, reason)} from the runner."""
    proc = subprocess.run([sys.executable, os.path.join(HERE, "probes.py"), ref],
                          capture_output=True, text=True, timeout=900)
    out = {}
    for line in proc.stdout.splitlines():
        match = re.match(r"^(PASS|FAIL) (\S+)(?: (.*))?$", line)
        if match:
            out[match.group(2)] = (match.group(1) == "PASS", match.group(3) or "")
    if not out:
        raise SystemExit("selftest: the runner printed no verdicts:\n%s\n%s"
                         % (proc.stdout[-2000:], proc.stderr[-2000:]))
    return out


def is_board_defect(pid):
    """Class B: broken on HEAD by decision or defect, must pass when fixed."""
    return pid == "C8" or bool(re.match(r"^B\d{3}$", pid))


def is_invariant(pid):
    return not pid.startswith("K") and not is_board_defect(pid)


def main(argv):
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--fixed", action="store_true", help="only the 14-item half")
    ap.add_argument("--sweep", action="store_true", help="only the invariant sweep")
    args = ap.parse_args(argv[1:])
    os.makedirs(SELFTEST, exist_ok=True)

    page = baseline()
    fixed = apply(apply(page, FIXES, "fixed"), DECISIONS, "decisions")
    broken = apply(fixed, BREAKS, "broken")
    swept = apply(fixed, SWEEP_TARGETS, "sweep")
    paths = {"fixed": os.path.join(SELFTEST, "fixed.html"),
             "broken": os.path.join(SELFTEST, "broken.html"),
             "sweep": os.path.join(SELFTEST, "sweep.html")}
    for name, text in (("fixed", fixed), ("broken", broken), ("sweep", swept)):
        with open(paths[name], "w", encoding="utf-8") as fh:
            fh.write(text)
    print("selftest: wrote %s" % ", ".join(paths.values()))

    bad = 0
    after = None
    if not args.sweep:
        head = run("HEAD")
        after = run(paths["fixed"])
        print("\nhalf 1 - the 14 known-broken items: HEAD -> fixed")
        print("%-5s %-6s %-6s %s" % ("id", "HEAD", "fixed", "verdict"))
        for probe in KNOWN:
            was, now = head.get(probe), after.get(probe)
            good = (was is not None and not was[0]) and (now is not None and now[0])
            if not good:
                bad += 1
            print("%-5s %-6s %-6s %s" % (probe, "FAIL" if was and not was[0] else "PASS",
                                         "PASS" if now and now[0] else "FAIL",
                                         "ok" if good else "NOT A GATE: "
                                         + ((now[1] if now and not now[0] else "did not flip"))))
        # The fixed page carries the 14 fixes only, so the class-B probes (board
        # decisions outside the 14) are still red there by design - they are not
        # collateral, and they are counted in the gate's own run, not here.
        left = [pid for pid, (ok, _why) in after.items()
                if not ok and pid not in KNOWN and is_invariant(pid)]
        broken_b = sorted(pid for pid, (ok, _why) in after.items()
                          if not ok and is_board_defect(pid))
        inv = [pid for pid in after if is_invariant(pid)]
        print("\ninvariants on the fixed page: %d/%d pass%s"
              % (len(inv) - len(left), len(inv),
                 (" - FAILING: " + ", ".join(left)) if left else ""))
        print("class-B probes still red on the fixed page (expected, outside the 14): %s"
              % (", ".join(broken_b) if broken_b else "none"))
        bad += len(left)
        if args.fixed:
            print("\n%s" % ("selftest: FAILED" if bad else
                            "selftest: every known-broken item is a gate"))
            return 1 if bad else 0

        hit = run(paths["broken"])
        print("\nhalf 2 - targeted damage on the fixed page, one invariant at a time")
        print("%-5s %-6s %s" % ("id", "broken", "verdict"))
        targets = []
        for edit in BREAKS:
            for pid in (edit[0] if isinstance(edit[0], (list, tuple)) else [edit[0]]):
                targets.append(pid)
                got = hit.get(pid)
                good = got is not None and not got[0]
                if not good:
                    bad += 1
                print("%-5s %-6s %s" % (pid, "FAIL" if good else "PASS",
                                        "ok" if good else "BLIND: " + (got[1] if got else "no verdict")))
        others = [pid for pid, (ok, _why) in hit.items()
                  if not ok and pid not in targets
                  and pid not in KNOWN and is_invariant(pid)]
        print("collateral failures outside the target list: %s"
              % (", ".join(others) if others else "none"))
        bad += len(others)

    swept_run = run(paths["sweep"])
    print("\nhalf 3 - a sweep: %d invariants damaged on one page, controls must survive"
          % len(SWEEP_TARGETS))
    print("%-5s %-6s %s" % ("id", "sweep", "verdict"))
    missed = []
    for edit in SWEEP_TARGETS:
        pid = edit[0]
        got = swept_run.get(pid)
        good = got is not None and not got[0]
        if not good:
            missed.append(pid)
            bad += 1
        print("%-5s %-6s %s" % (pid, "FAIL" if good else "PASS", "ok" if good else
                                "BLIND: " + (got[1] if got else "no verdict")))
    controls = [(pid, swept_run.get(pid)) for pid in SWEEP_CONTROLS]
    dead = [pid for pid, got in controls if not (got and got[0])]
    print("controls (%s): %s" % (", ".join(SWEEP_CONTROLS),
                                 "all pass - the page is alive" if not dead
                                 else "FAILED: " + ", ".join(dead)))
    bad += len(dead)

    mutated = set()
    for edit in BREAKS:
        mutated.update(edit[0] if isinstance(edit[0], (list, tuple)) else [edit[0]])
    for edit in SWEEP_TARGETS:
        mutated.add(edit[0])
    inv = {pid for pid in swept_run if is_invariant(pid)}
    unwitnessed = sorted(inv - mutated)
    print("\n%d of %d invariants have a mutation that turns them red%s; %s"
          % (len(inv & mutated), len(inv),
             (" - NEVER MUTATED: " + ", ".join(unwitnessed)) if unwitnessed else "",
             "selftest: FAILED" if bad else
             "selftest: the gate can tell before from after, in both directions"))
    bad += len(unwitnessed)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

