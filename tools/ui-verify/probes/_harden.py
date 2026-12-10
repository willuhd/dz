import os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))

def patch(path, old, new, label):
    text = open(path).read()
    if text.count(old) != 1:
        sys.exit("%s: %d matches in %s" % (label, text.count(old), path))
    open(path, "w").write(text.replace(old, new, 1))
    print("patched %s: %s" % (path, label))

# A one-shot: it records how the checks were hardened, and nothing runs it.
# Paths are relative to this file so it keeps working wherever it is checked out.
CH = os.path.join(HERE, "checks.py")
CA = os.path.join(HERE, "cases.py")
SE = os.path.join(HERE, "selftest.py")

# --- A13: read the card's sentence whatever it is called -------------------
patch(CH, '''def a13(env):
    """D10's second half: the ellipsis stays everywhere except the parity field."""
    measurements = [
        ("a lease row's window title", S(env, "leases", 0).get("subStyle")),
        ("a foreground card's sentence", S(env, "foreground", 0).get("subStyle")),
        ("a display row's detail line", S(env, "hosting", 0).get("displaySubStyle")),
    ]
    for what, style in measurements:
        if not style:
            raise Missing("%s was not on screen" % what)
        if style.get("white-space") != "nowrap":
            return False, ("D10 says the parity line wraps and everything else keeps its ellipsis, "
                           "but %s has white-space %r" % (what, style.get("white-space")))
        if style.get("text-overflow") != "ellipsis" or style.get("overflow") != "hidden":
            return False, ("%s has overflow/ellipsis %r/%r, so a long line is cut without a mark"
                           % (what, style.get("overflow"), style.get("text-overflow")))
    return True, ""''', '''def a13(env):
    """D10's second half: the ellipsis stays everywhere except the parity field."""
    card = S(env, "foreground", 0)
    measurements = [
        ("a lease row's window title", S(env, "leases", 0).get("subStyle"), None),
        ("a foreground card's sentence", card.get("sentenceStyle"), card.get("sentenceTag")),
        ("a display row's detail line", S(env, "hosting", 0).get("displaySubStyle"), None),
    ]
    for what, style, tag in measurements:
        if not style:
            raise Missing("%s was not on screen" % what)
        label = "%s (%s)" % (what, tag) if tag else what
        if style.get("white-space") != "nowrap":
            return False, ("D10 says the parity line wraps and everything else keeps its ellipsis, "
                           "but %s has white-space %r" % (label, style.get("white-space")))
        if style.get("text-overflow") != "ellipsis" or style.get("overflow") != "hidden":
            return False, ("%s has overflow/ellipsis %r/%r, so a long line is cut without a mark"
                           % (label, style.get("overflow"), style.get("text-overflow")))
    return True, ""''', "A13 reads the sentence")

# --- C8: anchor on a unique marker height ---------------------------------
patch(CH, '''    anchors = [e for e in entries if e.get("n") == "dzHeight"]
    if not anchors:
        raise Missing("the anchor dzHeight never arrived in the close stage")
    anchor = anchors[0]["t"]''', '''    # 57 is the marker height the stage posts in the click's own task: no real
    # paint of this page is 57pt, so the anchor cannot be confused with one.
    anchors = [e for e in entries if e.get("n") == "dzHeight" and e.get("b") == 57]
    if not anchors:
        raise Missing("the 57pt anchor dzHeight never arrived (dzHeight values were %s)"
                      % [e.get("b") for e in entries if e.get("n") == "dzHeight"])
    anchor = anchors[0]["t"]''', "C8 anchor")

# --- B106: compare with the page's content box ----------------------------
patch(CH, '''    if box.get("rect") and agents.get("rect"):
        if not near(box["rect"][0], agents["rect"][0]) or not near(box["rect"][2], agents["rect"][2]):
            return False, ("#perms sits at x=%s width %s, the agents panel at x=%s width %s"
                           % (box["rect"][0], box["rect"][2], agents["rect"][0], agents["rect"][2]))
    return True, ""''', '''    content = v.get("appContent") or {}
    if box.get("rect") and content:
        if (not near(box["rect"][0], content.get("x", -999))
                or not near(box["rect"][2], content.get("width", -999))):
            return False, ("#perms sits at x=%s width %s; the page's content box is x=%s width %s, "
                           "so it is not laid out like the other panels"
                           % (box["rect"][0], box["rect"][2], content.get("x"), content.get("width")))
    return True, ""''', "B106 content-box anchor")

# --- foreground case: find the sentence element ---------------------------
patch(CA, '''const card = document.querySelector('#panel-agents .card');
return JSON.stringify({
  cardText: card.textContent,''', '''const card = document.querySelector('#panel-agents .card');
// The sentence is whatever element in the card carries it, not a class name: a
// rewrite may rename .sub and the probe still has to see the line.
const sentence = Array.from(card.querySelectorAll('div,span,p'))
  .find(n => !n.querySelector('button') && (n.textContent || '').trim().length > 8);
return JSON.stringify({
  cardText: card.textContent,
  sentenceTag: sentence ? sentence.tagName + '.' + sentence.className : null,
  sentenceStyle: sty(sentence, ['white-space','overflow','text-overflow','display']),''', "foreground sentence")

# --- perms case: an anchor that is on screen even when panels are hidden ---
patch(CA, '''  agentsBox: { cls: document.getElementById('panel-agents').className,
    style: sty(document.getElementById('panel-agents'), ['margin-top','padding-bottom']),
    rect: R(document.getElementById('panel-agents')) },''', '''  agentsBox: { cls: document.getElementById('panel-agents').className,
    style: sty(document.getElementById('panel-agents'), ['margin-top','padding-bottom']),
    rect: R(document.getElementById('panel-agents')) },
  appContent: (() => { const app = document.querySelector('.app');
    const cs = getComputedStyle(app); const ar = app.getBoundingClientRect();
    return { x: Math.round((ar.left + parseFloat(cs.paddingLeft)) * 10) / 10,
      width: Math.round((ar.width - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight)) * 10) / 10 }; })(),''', "perms appContent")

# --- close case: post the 57pt marker in the click's task -----------------
patch(CA, '''lastHeight = 0;
postHeight();
document.getElementById('about').click();''', '''// 57 is not a height this page ever paints: padding-bottom only moves the bottom
// edge, so the marker cannot move the head or the wordmark being measured.
document.querySelector('.app').style.paddingBottom = '8px';
lastHeight = 0;
postHeight();
document.getElementById('about').click();''', "close marker")

# --- selftest: one break may target two probes ----------------------------
patch(SE, '''    ("C1", "  const h = Math.ceil(contentHeight());", "  const h = Math.ceil(contentHeight()) + 2;"),''',
      '''    (("C1", "C7"), "  const h = Math.ceil(contentHeight());",
     "  const h = Math.ceil(contentHeight()) + 2;"),''', "C1+C7 target")

patch(SE, '''        for edit in BREAKS:
            pid = edit[0]
            got = hit.get(pid)
            good = got is not None and not got[0]
            if not good:
                bad += 1
            print("%-5s %-6s %s" % (pid, "FAIL" if good else "PASS",
                                    "ok" if good else "BLIND: " + (got[1] if got else "no verdict")))
        others = [pid for pid, (ok, _why) in hit.items()
                  if not ok and pid not in [b[0] for b in BREAKS]
                  and pid not in KNOWN and cls_of(pid) != "B"]''',
      '''        targets = []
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
                  and pid not in KNOWN and cls_of(pid) != "B"]''', "selftest targets")
