"""The probe table: what 'nothing was lost' means, item by item.

Every check reads measurements the cases took in a real WKWebView and returns
(ok, one-line reason). Nothing here samples a timeline: where motion matters the
case froze it first, so a rerun prints the same verdict.

  K1..K14  the known-broken list (known-broken.md). MUST FAIL on HEAD.
  A/B/C/D/E invariants: MUST PASS on HEAD and after a rewrite.
  B1xx     board-decided defects outside the 14. Broken on HEAD by decision.
"""
import re


class Missing(Exception):
    pass


def S(env, case, index):
    res = env.get(case)
    if not res:
        raise Missing("case %r did not run" % case)
    stages = res.get("stages") or {}
    if index not in stages:
        raise Missing("%s stage %d returned nothing (page hung?)" % (case, index))
    value = stages[index]
    if isinstance(value, dict) and "__raw" in value:
        text = " ".join(str(value["__raw"]).split())
        if "is not an object" in text or "is not a function" in text:
            raise Missing("%s stage %d threw: %s" % (case, index, text[-160:]))
        raise Missing("%s stage %d threw: %s" % (case, index, text[-160:]))
    return value


def LOG(env, case, index):
    res = env.get(case) or {}
    return (res.get("logs") or {}).get(index, [])


def every_message(env, name=None):
    out = []
    for case, res in env.items():
        for index, entries in sorted((res.get("logs") or {}).items()):
            for entry in entries:
                if name is None or entry.get("n") == name:
                    out.append((case, index, entry))
    return out


def unspaced(text):
    return "".join(str(text).split())


def padding_bottom(shorthand):
    parts = str(shorthand or "").split()
    if len(parts) == 1:
        return parts[0]
    if len(parts) == 2:
        return parts[0]
    if len(parts) == 3:
        return parts[2]
    if len(parts) >= 4:
        return parts[2]
    return ""


def near(a, b, tol=0.5):
    return abs(float(a) - float(b)) <= tol


def check_text(ok, reason):
    return ok, reason


# --------------------------------------------------------------------------
# K: the 14 known-broken items
# --------------------------------------------------------------------------
def k1(env):
    v = S(env, "app-leases", 0)
    pad = v["nameStyle"]["padding"]
    row_h = v["rowRects"][0][3]
    name_h = v["nameRect"][3]
    if pad != "0px":
        return False, ("the lease-row app name carries the page container's padding (%s) "
                       "so the name box is %spt tall" % (pad, name_h))
    if not near(row_h, 40):
        return False, "the first lease row is %spt, not glyph 28 + 12 = 40" % row_h
    return True, ""


def k2(env):
    v = S(env, "settings-client", 0)
    parity = v.get("parity")
    if not parity:
        raise Missing("no Parity field on the settings panel")
    clipped = parity["scrollWidth"] - parity["clientWidth"]
    style = parity["subStyle"]
    text = (parity.get("subText") or "").strip()
    if style.get("white-space") == "nowrap" and clipped > 0:
        return False, ("the parity line is %dpt wider than its field (%d of %d visible, %.0f%% cut) "
                       % (clipped, parity["clientWidth"], parity["scrollWidth"],
                          100.0 * clipped / max(1, parity["scrollWidth"])))
    # "no overflow" is not enough: an empty or invisible field has none either.
    if clipped != 0:
        return False, "the parity line still overflows its field by %dpt" % clipped
    if not text:
        return False, "the parity line is empty"
    if not parity.get("subVisible"):
        return False, "the parity line is not on screen (offsetParent/rect/visibility)"
    if parity["clientWidth"] < 100:
        return False, "the parity field is only %dpt wide, so nothing could be read in it" % parity["clientWidth"]
    if style.get("white-space") != "normal":
        return False, "the parity line's white-space is %r, not normal: it wraps" % style.get("white-space")
    if style.get("visibility") not in ("visible", None) or style.get("opacity") in ("0", "0.0"):
        return False, "the parity line is styled invisible (%s/%s)" % (style.get("visibility"), style.get("opacity"))
    return True, ""


def k3(env):
    v = S(env, "perms", 1)
    if v["panelHidden"]:
        return False, ("after permissions return the actions re-enable but #panel-main stays "
                       "hidden: .app is %spt of head with nothing under it" % v["appRect"][3])
    if v["panelRows"] < 1:
        return False, "#panel-main is visible but no lease row was built"
    return True, ""


def k4(env):
    v = S(env, "about-noperms", 0)
    on_screen = v.get("permOnScreen") and v.get("permsDisplay") != "none"
    if on_screen:
        return False, ("the permission card is still on screen in About mode (#perms display %s, "
                       "card %s, %spt of panel above it)"
                       % (v.get("permsDisplay"), v.get("permRect"), v["appRect"][3]))
    if not near(v["rowCentre"], v["headCentre"]):
        return False, ("the About row centres on .app, not the head: row %s vs head %s"
                       % (v["rowCentre"], v["headCentre"]))
    return True, ""


def k5(env):
    v = S(env, "about", 0)["after"]
    if not near(v["rowCentre"], v["headCentre"]):
        return False, ("the About row sits %.1fpt off the head axis (row centre %s, head centre %s)"
                       % (abs(v["rowCentre"] - v["headCentre"]), v["rowCentre"], v["headCentre"]))
    return True, ""


def k6(env):
    entries = [e for c, i, e in every_message(env, "dzPermRect") if isinstance(e["b"], dict) and e["b"].get("show")]
    if not entries:
        raise Missing("dzPermRect never posted a rect")
    body = entries[-1]["b"]
    icon = S(env, "perms", 0)["imgRect"]
    if not near(body.get("height", -1), 38):
        return False, ("dzPermRect posts height %s for a %sx%s icon"
                       % (body.get("height"), icon[2], icon[3]))
    if not near(body.get("width", -1), icon[2]):
        return False, "dzPermRect posts width %s for a %spt icon" % (body.get("width"), icon[2])
    if not near(body.get("y", -1), icon[1]):
        return False, ("dzPermRect posts y %s for an icon at y %s" % (body.get("y"), icon[1]))
    return True, ""


def k7(env):
    v = S(env, "remote-idle", 2)
    mid, last = v.get("mid"), v.get("last")
    if not mid or not last:
        raise Missing("the editor did not open in both positions")
    mid_b, last_b = padding_bottom(mid["padding"]), padding_bottom(last["padding"])
    # "equal" would also accept 0px and 0px, which is the whole editor losing its foot.
    if mid_b != "8px" or last_b != "8px":
        return False, ("the editor's bottom padding is %s mid-list and %s as last child; the box "
                       "is 8px by design (padding %r / %r)"
                       % (mid_b, last_b, mid["padding"], last["padding"]))
    if mid_b != last_b:
        return False, ("the editor's bottom padding is %s mid-list but %s when it ends the panel, "
                       "so .panel > :last-child collapses it (%r vs %r)"
                       % (mid_b, last_b, mid["padding"], last["padding"]))
    return True, ""


def k8(env):
    v = S(env, "about", 1)
    end, box, target = v["endText"], v["end"], v["target"]
    dy = end[1] - target[1]
    if abs(dy) > 0.5:
        return False, ("the wordmark's glyphs end at y %s but the corner dz reappears at y %s "
                       "(%.1fpt %s; the box ends %s, %.1fpt below the corner)"
                       % (end[1], target[1], abs(dy), "low" if dy > 0 else "high",
                          box[1], box[1] - target[1]))
    if abs(end[0] - target[0]) > 0.5:
        return False, ("the wordmark's glyphs end at x %s but the corner dz reappears at x %s"
                       % (end[0], target[0]))
    return True, ""


DURATION = None


def durations(transition):
    """Every duration in a transition shorthand, in seconds."""
    import re
    return [float(value) * (0.001 if unit == "ms" else 1.0)
            for value, unit in re.findall(r"([0-9]*\.?[0-9]+)(ms|s)\b", str(transition or ""))]


def k9(env):
    v = S(env, "about", 0)["sync"]
    transition = (v.get("iconTransition") or "").strip()
    long = [d for d in durations(transition) if d > 0]
    if long:
        return False, ("fadeAboutContent(false, 0) is not instant: the icon's first transition reads "
                       "'%s', because 'duration || 200' turns 0 into 200ms" % transition)
    return True, ""


def k10(env):
    v = S(env, "about-rapid", 1)
    rect = v.get("nameRect") or [0, 0, 0, 0]
    opened = "about" in (v.get("bodyClass") or "")
    if opened and (rect[2] <= 0 or rect[3] <= 0 or v.get("inlineHidden")):
        return False, ("the About screen is open with no wordmark: #about-name is %sx%s, overlay "
                       "hidden=%s, mark shows %r"
                       % (rect[2], rect[3], v.get("inlineHidden"), v.get("markHTML")))
    if not opened:
        return False, "the third click left the panel out of About mode (body %r)" % v.get("bodyClass")
    return True, ""


def k11(env):
    entries = [e for c, i, e in every_message(env, "dzAboutIcon") if i == 1 and c == "about"]
    hides = [e for e in entries if isinstance(e["b"], dict) and not e["b"].get("show")]
    if hides:
        return False, ("dzAboutIcon {show:false} is posted while the wordmark is still flying "
                       "(frozen at 238 of the 240ms flight, land is at 250ms)")
    return True, ""


def k12(env):
    rules = S(env, "shell", 2)["rules"]
    missing = [name for name in ("actions", "quit") if not rules.get(name)]
    if missing:
        return False, ("no :hover rule matches %s (the sheet has %d hover rules, none for %s)"
                       % (" or ".join("#quit" if m == "quit" else "#actions button" for m in missing),
                          S(env, "shell", 2)["hoverRuleCount"], " or ".join(missing)))
    return True, ""


def k13(env):
    v = S(env, "settings-client", 1)
    seen = (v.get("at500") or {}).get("panelText", "") + " " + " ".join((v.get("at500") or {}).get("buttonTexts", []))
    if "Applied" in seen or "Failed" in seen:
        return True, ""
    return False, ("500ms after Apply the panel reads %r - the outcome label was discarded by the "
                   "refresh that rebuilt the button" % (v.get("at500") or {}).get("buttonTexts"))


def k14(env):
    agent = S(env, "sig-agent", 0)
    if not agent.get("before"):
        raise Missing("the pending card was not on screen to compare")
    if agent["before"] == agent["after"]:
        return False, ("a push that changes only foreground.agent does not repaint: the card still "
                       "reads %r" % agent["after"])
    displays = S(env, "sig-displays", 0)
    if displays["before"]["names"] == displays["after"]["names"]:
        return False, ("a push that changes only displays[].name/scale does not repaint: the rows "
                       "still read %s" % displays["after"]["names"])
    return True, ""


# --------------------------------------------------------------------------
# A: visual values
# --------------------------------------------------------------------------
def a1(env):
    v = S(env, "shell", 0)
    if not v["colorMix"]:
        return False, "this WebKit has no color-mix, so the page is on its fallback tokens"
    flat = [k for k, val in v["tokens"].items() if "color-mix" not in val]
    if flat:
        return False, "these tokens are not on the @supports branch: %s" % ", ".join(flat)
    return True, ""


def a2(env):
    v = S(env, "shell", 0)["bodyStyle"]
    if v["font-size"] != "13px":
        return False, "body type is %s, not 13px" % v["font-size"]
    if not v["font-family"].startswith("-apple-system"):
        return False, "body font-family is %r" % v["font-family"]
    if v["cursor"] != "default":
        return False, "body cursor is %s" % v["cursor"]
    if v["-webkit-user-select"] != "none":
        return False, "text is selectable (-webkit-user-select %r)" % v["-webkit-user-select"]
    return True, ""


def a3(env):
    v = S(env, "shell", 0)
    if v["appStyle"]["padding"] != "9px 14px 6px":
        return False, ".app padding is %r, not 9px 14px 6px" % v["appStyle"]["padding"]
    if v["appStyle"]["box-sizing"] != "border-box":
        return False, ".app box-sizing is %r" % v["appStyle"]["box-sizing"]
    if not near(v["appRect"][2], 380):
        return False, ".app is %spt wide in a 380pt window" % v["appRect"][2]
    return True, ""


def a4(env):
    v = S(env, "shell", 0)["headStyle"]
    if v["display"] != "flex" or v["align-items"] != "center":
        return False, "the head is %s/%s, not flex/center" % (v["display"], v["align-items"])
    if v["gap"] != "6px" or v["min-height"] != "40px":
        return False, "the head is gap %s min-height %s, not 6px/40px" % (v["gap"], v["min-height"])
    return True, ""


def a5(env):
    v = S(env, "shell", 0)["markStyle"]
    want = {"height": "28px", "min-width": "28px", "padding": "0px 4px", "font-size": "23px",
            "font-weight": "350", "letter-spacing": "0.2px", "border-radius": "7px"}
    bad = [k for k, x in want.items() if v.get(k) != x]
    if bad:
        return False, "the corner wordmark's %s is not the documented value (%s)" % (
            ", ".join(bad), ", ".join("%s=%s" % (k, v.get(k)) for k in bad))
    return True, ""


def a6(env):
    v = S(env, "shell", 0)
    actions, action = v["actionsStyle"], v["actionStyle"]
    if actions["display"] != "flex" or actions["align-items"] != "center" or actions["gap"] != "6px":
        return False, "the actions row is %s/%s gap %s, not flex/center gap 6px" % (
            actions["display"], actions["align-items"], actions["gap"])
    if action["height"] != "23px" or action["font-size"] != "12px" or action["padding"] != "0px 9px":
        return False, "an actions button is %s tall, %s type, padding %s" % (
            action["height"], action["font-size"], action["padding"])
    if action["border-radius"] != "6px":
        return False, "an actions button's radius is %s, not 6px" % action["border-radius"]
    return True, ""


def a7(env):
    v = S(env, "shell", 0)["quitStyle"]
    if v["height"] != "23px" or v["padding"] != "0px 9px" or v["font-size"] != "12px":
        return False, "Quit is %s tall, padding %s, %s type" % (v["height"], v["padding"], v["font-size"])
    if v["color"] != "rgb(255, 69, 58)":
        return False, "Quit is %s, not the destructive red" % v["color"]
    return True, ""


def a8(env):
    v = S(env, "shell", 0)["stopStyle"]
    if not v:
        raise Missing("no Stop button on the lease row")
    if v["height"] != "23px" or v["font-size"] != "12px" or v["padding"] != "0px 9px":
        return False, "a small button is %s tall, %s type, padding %s" % (
            v["height"], v["font-size"], v["padding"])
    return True, ""


def a9(env):
    v = S(env, "sharing", 0)["inputStyle"]
    want = {"height": "25px", "padding": "0px 7px", "border-radius": "6px",
            "border-width": "1px", "font-size": "12px", "text-align": "right",
            "font-variant-numeric": "tabular-nums"}
    bad = [k for k, x in want.items() if v.get(k) != x]
    if bad:
        return False, "a number input's %s is not the documented value" % ", ".join(bad)
    return True, ""


def a10(env):
    v = S(env, "leases", 0)
    g, row = v["glyphStyle"], v["rowStyle"]
    if g["width"] != "28px" or g["height"] != "28px" or g["border-radius"] != "7px":
        return False, "the glyph is %sx%s radius %s, not 28x28 radius 7" % (
            g["width"], g["height"], g["border-radius"])
    if row["gap"] != "9px" or not row["padding"].startswith("6px"):
        return False, "the row is gap %s padding %s" % (row["gap"], row["padding"])
    return True, ""


def a11(env):
    v = S(env, "settings-client", 0)["fieldStyle"]
    if v["display"] != "grid" or v["grid-template-columns"] != "78px 166px 92px":
        return False, "a settings row is %s %r" % (v["display"], v["grid-template-columns"])
    if v["gap"] != "8px":
        return False, "a settings row's gap is %s" % v["gap"]
    return True, ""


def a12(env):
    v = S(env, "about", 0)["after"]
    name, icon = v["nameStyle"], v["iconStyle"]
    if name["font-size"] != "24px" or name["font-weight"] != "300":
        return False, "the wordmark is %s/%s, not 300 24px" % (name["font-weight"], name["font-size"])
    if icon["width"] != "38px" or icon["height"] != "38px":
        return False, "the About icon slot is %sx%s, not 38x38" % (icon["width"], icon["height"])
    return True, ""


# --------------------------------------------------------------------------
# B: motion
# --------------------------------------------------------------------------
def b1(env):
    v = S(env, "shell", 0)
    for name, style in (("#actions", v["actionsStyle"]), ("#quit", v["quitStyle"])):
        if "opacity 0.16s ease-out" not in style["transition"]:
            return False, "%s transition is %r, not opacity 0.16s ease-out" % (name, style["transition"])
    return True, ""


def b2(env):
    v = S(env, "about", 1)
    want = "transform0.24scubic-bezier(0.16,1,0.3,1)"
    if unspaced(v["nameTransition"]) != want:
        return False, "the close flight transition is %r" % v["nameTransition"]
    return True, ""


def b3(env):
    v = S(env, "about", 1)
    actions = v["actionsStyle"]
    if actions["display"] == "none":
        return False, "the actions row is still display:none during the close, so it cannot fade in"
    if float(actions["opacity"]) < 0.5:
        return False, "the actions row is at opacity %s 238ms into the close" % actions["opacity"]
    return True, ""


def b4(env):
    v = S(env, "shell", 1)
    transition = v["cpStyle"]["transition"]
    if "background 0.12s" not in transition:
        return False, "a copyable's transition is %r, not background 0.12s" % transition
    return True, ""


def b5(env):
    v = S(env, "about", 0)["sync"]
    transform = v.get("nameTransform") or ""
    if "translate" not in transform or "scale(" not in transform:
        return False, "opening About does not start the wordmark displaced (%r)" % transform
    if v.get("inlineHidden") or "about" not in (v.get("bodyClass") or ""):
        return False, "the About screen is not open after the click (hidden=%s body=%r)" % (
            v.get("inlineHidden"), v.get("bodyClass"))
    return True, ""


def b6(env):
    entries = LOG(env, "shell", 2)
    posts = [e for e in entries if e.get("n") == "dzHeight"]
    if posts:
        return False, "%d dzHeight posts during 1.2s of nothing happening: the page is repainting on a timer" % len(posts)
    return True, ""


# --------------------------------------------------------------------------
# C: the bridge
# --------------------------------------------------------------------------
def c1(env):
    v = S(env, "shell", 0)
    heights = [e["b"] for c, i, e in every_message(env, "dzHeight") if i == 0 and c == "shell"]
    if not heights:
        raise Missing("no dzHeight post at all")
    want = int(v["appRect"][3] + 0.999)
    if int(heights[-1]) != want:
        return False, "dzHeight posted %s for a %spt page" % (heights[-1], v["appRect"][3])
    return True, ""


def c2(env):
    for case, index in (("shell", 0), ("about", 0), ("remote-idle", 2), ("settings-client", 0)):
        values = [e["b"] for e in LOG(env, case, index) if e.get("n") == "dzHeight"]
        for a, b in zip(values, values[1:]):
            if a == b:
                return False, "%s sent dzHeight %s twice in a row (postHeight should drop it)" % (case, a)
    return True, ""


def c3(env):
    entries = [e for c, i, e in every_message(env, "dzPermRect") if c == "shell"]
    if not entries:
        raise Missing("no dzPermRect on a permitted page")
    body = entries[-1]["b"]
    if not isinstance(body, dict) or body.get("show"):
        return False, "a permitted page still posts a perm rect (%r)" % (body,)
    return True, ""


def c4(env):
    v = S(env, "perms", 0)
    entries = [e for c, i, e in every_message(env, "dzPermRect") if c == "perms" and i == 0]
    if not entries:
        raise Missing("no dzPermRect on the permission screen")
    body = entries[-1]["b"]
    icon = v["imgRect"]
    if not isinstance(body, dict) or not body.get("show"):
        return False, "the permission screen does not post its icon rect"
    if not near(body.get("x", -1), icon[0]) or not near(body.get("y", -1), icon[1]):
        return False, "dzPermRect posts %s,%s for an icon at %s,%s" % (
            body.get("x"), body.get("y"), icon[0], icon[1])
    return True, ""


def c5(env):
    v = S(env, "about", 0)["after"]
    entries = [e for c, i, e in every_message(env, "dzAboutIcon") if c == "about" and i == 0]
    shows = [e["b"] for e in entries if isinstance(e["b"], dict) and e["b"].get("show")]
    if not shows:
        raise Missing("About never posts its icon rect")
    body, icon = shows[-1], v["iconRect"]
    if not near(body.get("width", -1), icon[2]) or not near(body.get("height", -1), icon[3]):
        return False, "dzAboutIcon posts %sx%s for a %sx%s slot" % (
            body.get("width"), body.get("height"), icon[2], icon[3])
    if not near(body.get("x", -1), icon[0]) or not near(body.get("y", -1), icon[1]):
        return False, "dzAboutIcon posts %s,%s for a slot at %s,%s" % (
            body.get("x"), body.get("y"), icon[0], icon[1])
    return True, ""


def c6(env):
    for name in ("dzPermRect", "dzAboutIcon"):
        for case, index, entry in every_message(env, name):
            body = entry.get("b")
            if not isinstance(body, dict):
                return False, "%s posted %r, not an object" % (name, body)
            if body.get("show"):
                for key in ("x", "y", "width", "height"):
                    value = body.get(key)
                    if not isinstance(value, (int, float)) or value != value:
                        return False, "%s posted %s=%r" % (name, key, value)
    for case, index, entry in every_message(env, "dzHeight"):
        value = entry.get("b")
        if not isinstance(value, (int, float)) or isinstance(value, bool) or value <= 0:
            return False, "dzHeight posted %r" % (value,)
    return True, ""


def c7(env):
    v = S(env, "clamped", 0)
    heights = [e["b"] for e in LOG(env, "clamped", 0) if e.get("n") == "dzHeight"]
    if not heights:
        raise Missing("no dzHeight for the tall page")
    if int(heights[-1]) != int(v["appH"] + 0.999):
        return False, "the 12-lease page is %spt tall but dzHeight said %s" % (v["appH"], heights[-1])
    return True, ""


# --------------------------------------------------------------------------
# D: interactions
# --------------------------------------------------------------------------
def d2(env):
    v = S(env, "remote-idle", 1)
    if v["confirming"] != 1:
        return False, "%d rows are in the confirm state, expected exactly 1" % v["confirming"]
    labels = [b[0] for b in v["buttons"]]
    if labels != ["Cancel", "Delete"]:
        return False, "the confirm row offers %s" % (labels,)
    if v["glyphOpacity"] != "0.45" or v["copyOpacity"] != "0.45":
        return False, "the confirming row is not dimmed (glyph %s, copy %s)" % (
            v["glyphOpacity"], v["copyOpacity"])
    return True, ""


def d3(env):
    v = S(env, "remote-idle", 2)
    validation = v.get("validation") or {}
    one = dict(validation.get("one") or [])
    two = dict(validation.get("two") or [])
    if one.get("Add") is not True:
        return False, "Add is enabled with only one field filled"
    if two.get("Add") is not False:
        return False, "Add stays disabled with both fields filled"
    save = dict(v.get("saveStates") or [])
    if save.get("Save") is not True:
        return False, "Save is enabled before anything was changed"
    return True, ""


def d4(env):
    v = S(env, "shell", 1)
    if not v["shown"]:
        return False, "clicking a copyable never showed the confirmation"
    after = v["after"]
    if after.get("overlayText") != "Copied" or after.get("textVis") != "hidden":
        return False, "the copy confirmation is %r with the text %s" % (
            after.get("overlayText"), after.get("textVis"))
    if not after.get("sameWidth"):
        return False, "the copyable changed width when it copied"
    if v["reset"]["overlay"]:
        return False, "the copy confirmation never went away"
    return True, ""


def d5(env):
    v = S(env, "remote-idle", 2)
    mid = v.get("mid") or {}
    if mid.get("isLast"):
        return False, "editing a saved host appends the editor after the list"
    if mid.get("index") != 0:
        return False, ("the editor is at index %s of #panel-main, not in the first host's place"
                       % mid.get("index"))
    return True, ""


def d6(env):
    v = S(env, "settings-client", 1)
    settled = v.get("settled") or {}
    if settled.get("text") != "Apply" or settled.get("disabled") is not False:
        return False, "Apply settles as %r (disabled %r)" % (settled.get("text"), settled.get("disabled"))
    if "primary" not in (settled.get("cls") or ""):
        return False, "Apply comes back as %r, without its primary style" % settled.get("cls")
    return True, ""


def d7(env):
    v = S(env, "hosting", 0)
    group = v.get("displayGroup") or {}
    rows = v.get("displays") or []
    if group.get("role") != "radiogroup" or group.get("label") != "Displays":
        return False, "the picker is %r/%r" % (group.get("role"), group.get("label"))
    if [r[0] for r in rows] != ["radio", "radio"]:
        return False, "the picker rows are %s" % [r[0] for r in rows]
    checked = [r for r in rows if r[1] == "true"]
    if len(checked) != 1:
        return False, "%d displays are marked checked, expected exactly 1" % len(checked)
    return True, ""


def d8(env):
    pending = S(env, "sig-agent", 0)
    labels = [b[0] for b in pending.get("buttons") or []]
    if labels != ["Deny", "End Background & Allow"]:
        return False, "a pending approval offers %s" % (labels,)
    active = S(env, "foreground", 0)
    labels = [b[0] for b in active.get("buttons") or []]
    if labels != ["Stop"]:
        return False, "a held grant offers %s" % (labels,)
    # The exact sentence, not a paraphrase: this was relaxed once and is back.
    if "h1 is controlling this Mac." not in (active.get("cardText") or ""):
        return False, "the held-grant card reads %r" % (active.get("cardText") or active.get("sub"))
    return True, ""


# --------------------------------------------------------------------------
# E: states
# --------------------------------------------------------------------------
def e1(env):
    v = S(env, "perms", 0)
    if v["actionsDisabled"] != [True, True, True]:
        return False, ("the head actions are not all disabled without permissions (%s)"
                       % (v["actionsDisabled"],))
    if not v["panelMainHidden"]:
        return False, "#panel-main is still shown without permissions"
    if v.get("panelMainChildren"):
        return False, "a content panel is still built without permissions"
    marks = dict((m[0], m[1]) for m in v["marks"])
    if marks.get("bad") != "\u2715" or "ok" in marks:
        return False, "the permission rows read %s" % (v["marks"],)
    labels = [b[0] for b in v["buttons"]]
    if labels != ["Open Settings", "Grant"]:
        return False, "the permission card offers %s" % (labels,)
    return True, ""


def e2(env):
    v = S(env, "perms", 1)
    if v["actionsDisabled"] != [False, False, False]:
        return False, ("the head actions are still disabled after permissions return (%s)"
                       % (v["actionsDisabled"],))
    if v["permsChildren"] != 0:
        return False, "the permission card is still in the panel after permissions return"
    return True, ""


def e3(env):
    v = S(env, "leases", 0)
    if v["rowCount"] != 2:
        return False, "%d rows for two leases" % v["rowCount"]
    if any(sub is None for sub in v["subs"]):
        return False, "a window lease row has no window title: %s" % (v["subs"],)
    first, second = v["tokenText"], v["actions"][1][0][0]
    if v["tokenText"] in (None, ""):
        return False, "the lease row has no token"
    if second != "Stop":
        return False, "the second row's action is %r" % second
    return True, ""


def e4(env):
    v = S(env, "hosting", 0)
    buttons = [(b[0], b[2]) for b in v["buttons"]]
    if buttons != [("Stop Sharing", False), ("Computer", False), ("Add Host", True)]:
        return False, "hosting offers %s" % (buttons,)
    ids = [s[2] for s in v["stats"]]
    if ids != ["stat-bitrate", "stat-encoderate", "stat-dropped", "stat-sent"]:
        return False, "the hosting stats are %s" % (ids,)
    return True, ""


def e5(env):
    v = S(env, "remoting", 0)
    card = v.get("card") or {}
    if card.get("title") != "Studio" or card.get("sub") != "Studio Mac":
        return False, "the identity card reads %r/%r" % (card.get("title"), card.get("sub"))
    ids = [s[2] for s in v["stats"]]
    if ids != ["stat-bitrate", "stat-received", "stat-packetloss", "stat-videoresets"]:
        return False, "the client stats are %s" % (ids,)
    loss = [s[1] for s in v["stats"] if s[0] == "Packet loss"]
    if loss != ["0.31%"]:
        return False, "packet loss reads %s" % (loss,)
    labels = [b[0] for b in v["buttons"]]
    if "Stop Remote" not in labels:
        return False, "a connected client is not offered Stop Remote (%s)" % (labels,)
    return True, ""


def e6(env):
    v = S(env, "settings-idle", 0)
    if v["fieldCount"] != 0 or v.get("inputCount") != 0:
        return False, ("idle with no session shows %d .field rows and %d inputs: idle has no "
                       "settings rows at all" % (v["fieldCount"], v.get("inputCount", -1)))
    if v.get("panelChildren") != 0:
        return False, ("idle with no hosts or session still builds %d element(s) in #panel-main"
                       % v.get("panelChildren"))
    return True, ""


def e7(env):
    v = S(env, "settings-client", 0)
    want = ["Resolution", "Bitrate", "Frame rate", "Audio rate", "Parity", "MCP port"]
    if v.get("fieldCount") != 6 or v["labels"] != want:
        return False, "the client's settings rows are %s (count %s)" % (v["labels"], v.get("fieldCount"))
    if (v.get("resolution") or {}).get("value") != "1920 \u00d7 1080":
        return False, "the resolution reads %r" % (v.get("resolution") or {}).get("value")
    if v.get("audio") != "96 kbps":
        return False, "the audio rate reads %r" % v.get("audio")
    return True, ""


def e8(env):
    v = S(env, "about", 0)["after"]
    if "about" not in (v.get("bodyClass") or ""):
        return False, "clicking the corner does not enter About mode (body %r)" % v.get("bodyClass")
    if v.get("nameText") != "dz":
        return False, "the About screen's wordmark is %r" % v.get("nameText")
    meta = v.get("metaText") or ""
    if "0.1.9" not in meta or "GitHub" not in meta:
        return False, "the About meta reads %r" % meta
    chrome = v.get("chrome") or {}
    for key, what in (("actions", "actions row"), ("quit", "Quit button"),
                      ("panel", "#panel-main")):
        style = chrome.get(key) or {}
        if style.get("display") != "none":
            return False, ("the %s is still laid out while About is open (display %r)"
                           % (what, style.get("display")))
    return True, ""


def e9(env):
    v0, v1, v2 = S(env, "hang", 0), S(env, "hang", 1), S(env, "hang", 2)
    if not v0["sameHTML"]:
        return False, "a state request that never answers blanked the panel"
    if not v0["inFlight"]:
        return False, "the page is not in flight 0.7s into a request that never answers"
    if v1["inFlight"]:
        return False, "inFlight is still true 6.9s later: the 4s deadline did not release it"
    if not v2["recoveredWithin4s"]:
        return False, "the page never repainted after the request came back (%d rows)" % v2["rows"]
    return True, ""


def e10(env):
    bad = []
    for case, res in sorted(env.items()):
        for index, value in sorted((res.get("stages") or {}).items()):
            if isinstance(value, dict) and isinstance(value.get("dbg"), dict):
                errors = value["dbg"].get("errors") or []
                if errors:
                    bad.append("%s stage %d: %s" % (case, index, errors[0]))
    if bad:
        return False, "the page threw: %s" % "; ".join(bad[:3])
    return True, ""


def _head_buttons(env, case):
    v = S(env, case, 0)
    rows = v.get("headButtons", v.get("buttons"))
    if rows is None:
        raise Missing("%s measured no #actions buttons" % case)
    return rows


def e11(env):
    """The head row is the whole set of actions, in order, with their styles."""
    want = [
        ("shell", ["This Mac", "Computer", "Add Host"], [False, False, False],
         [{"small", "primary"}, {"small"}, {"small"}]),
        ("hosting", ["Stop Sharing", "Computer", "Add Host"], [False, False, True],
         [{"small", "destructive"}, {"small"}, {"small"}]),
        ("remoting", ["This Mac", "Computer", "Stop Remote"], [True, False, False],
         [{"small", "primary"}, {"small"}, {"small", "destructive"}]),
        ("sharing", ["This Mac", "Stop MCP", "Add Host"], [False, False, False],
         [{"small", "primary"}, {"small", "destructive"}, {"small"}]),
    ]
    for case, labels, disabled, classes in want:
        rows = _head_buttons(env, case)
        if len(rows) != 3:
            return False, ("%s: #actions has %d buttons (%s), expected exactly 3"
                           % (case, len(rows), [r[0] for r in rows]))
        got = [r[0] for r in rows]
        if got != labels:
            return False, "%s: #actions shows %s, expected %s in that order" % (case, got, labels)
        got_disabled = [bool(r[2]) for r in rows]
        if got_disabled != disabled:
            return False, "%s: #actions disabled states are %s, expected %s" % (
                case, got_disabled, disabled)
        for row, tokens in zip(rows, classes):
            actual = set(str(row[1] or "").split())
            if actual != tokens:
                return False, "%s: %r has classes %s, expected %s" % (
                    case, row[0], sorted(actual), sorted(tokens))
    return True, ""


def e12(env):
    """Sharing without a session: the MCP port is the only settings row."""
    v = S(env, "sharing", 0)
    if v.get("fieldCount") != 1 or v.get("labels") != ["MCP port"]:
        return False, "sharing with no session shows %s rows: %r" % (
            v.get("fieldCount"), v.get("labels"))
    port = v.get("port") or {}
    if (port.get("value"), port.get("min"), port.get("max")) != ("3060", "1024", "65535"):
        return False, "the MCP port field reads %s" % (port,)
    apply = v.get("apply")
    if not apply or apply[0] != "Apply":
        return False, "the sharing-only settings have no Apply button (%r)" % (apply,)
    return True, ""


def e13(env):
    """The read-only Viewing row is for more than one remote display, and only then."""
    two = S(env, "remoting", 0)
    one = S(env, "remoting-single", 0)
    viewing = two.get("viewing") or []
    if len(viewing) != 1:
        return False, "the two-display remoting state shows %d Viewing rows, expected 1" % len(viewing)
    row = viewing[0]
    if not str(row.get("sub") or "").startswith("Viewing \u00b7 "):
        return False, "the Viewing row reads %r" % row.get("sub")
    if row.get("name") != "Studio Display":
        return False, "the Viewing row names %r, expected the active Studio Display" % row.get("name")
    if row.get("buttons"):
        return False, "the Viewing row offers %d button(s); it is read-only" % row.get("buttons")
    single = one.get("viewing") or []
    if single:
        return False, "a single-display remoting state still renders a Viewing row (%r)" % (
            single[0].get("sub"),)
    if one.get("rowCount"):
        return False, "a single-display remoting state still renders %d .row element(s)" % (
            one.get("rowCount"),)
    return True, ""


def e14(env):
    """Remoting shows all six settings rows without any tab click."""
    want = ["Resolution", "Bitrate", "Frame rate", "Audio rate", "Parity", "MCP port"]
    for case in ("remoting", "remoting-single"):
        v = S(env, case, 0)
        if v.get("fieldCount") != 6 or v.get("fieldLabels") != want:
            return False, "%s shows %s .field rows: %r" % (
                case, v.get("fieldCount"), v.get("fieldLabels"))
    return True, ""


# --------------------------------------------------------------------------
# B1xx: board-decided defects, outside the 14
# --------------------------------------------------------------------------
def b101(env):
    typed = S(env, "settings-client", 0).get("typed")
    if not typed:
        raise Missing("could not type into the Bitrate field")
    if float(typed["rangeValue"]) >= 50:
        return True, ""
    return False, ("typing 50 into Bitrate leaves the slider at %s (max %s): the typed value was "
                   "silently clamped" % (typed["rangeValue"], typed["rangeMax"]))


def b102(env):
    v = S(env, "clamped", 0)
    if v["scrollHeight"] <= v["clientHeight"]:
        raise Missing("the page fits its window, so there is nothing to scroll")
    if v["htmlOverflow"][0] == "hidden" or v["htmlOverflow"][1] == "hidden":
        return False, ("a %spt page in a %spt window cannot scroll (html/body overflow %s)"
                       % (v["scrollHeight"], v["clientHeight"], "/".join(v["htmlOverflow"])))
    return True, ""


def b103(env):
    """D7: Delete carries the danger colour as a fill or a tint; Cancel is the ghost."""
    v = S(env, "remote-idle", 1)
    buttons = {b[0]: b[3] for b in v["buttons"]}
    delete, cancel = buttons.get("Delete") or {}, buttons.get("Cancel") or {}
    fill = rgba(delete.get("background-color"))
    ghost = rgba(cancel.get("background-color"))
    if not fill:
        return False, "Delete's background %r cannot be read" % delete.get("background-color")
    r, g, b, alpha = fill
    if alpha < 0.10:
        return False, ("Delete is the ghost (background %s, alpha %.2f) and Cancel carries the fill "
                       "- the destructive action is the quieter one"
                       % (delete.get("background-color"), alpha))
    if not (r >= 180 and g <= 120 and b <= 120):
        return False, ("Delete's fill %s is not the danger red (r=%d g=%d b=%d)"
                       % (delete.get("background-color"), r, g, b))
    if ghost and ghost[3] > 0.06:
        return False, ("Cancel carries a fill too (%s, alpha %.2f); D7 makes it the ghost"
                       % (cancel.get("background-color"), ghost[3]))
    return True, ""





# --------------------------------------------------------------------------
# the hardening round: probes for the holes the first PASS could not see
# --------------------------------------------------------------------------
def rgba(text):
    """(r, g, b, a) from rgb()/rgba()/color(srgb ...), or None."""
    value = str(text or "").strip()
    match = re.match(r"^color\(srgb\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)(?:\s*/\s*([\d.]+%?))?\)$", value)
    if match:
        r, g, b, a = match.groups()
        alpha = 1.0 if a is None else (float(a[:-1]) / 100.0 if a.endswith("%") else float(a))
        return (float(r) * 255.0, float(g) * 255.0, float(b) * 255.0, alpha)
    match = re.match(r"^rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:[,\s/]+([\d.]+%?))?\s*\)$", value)
    if match:
        r, g, b, a = match.groups()
        alpha = 1.0 if a is None else (float(a[:-1]) / 100.0 if a.endswith("%") else float(a))
        return (float(r), float(g), float(b), alpha)
    return None


def is_danger(colour):
    parsed = rgba(colour)
    if not parsed:
        return False
    r, g, b, a = parsed
    return a > 0.5 and r >= 200 and 40 <= g <= 120 and 20 <= b <= 120


def a13(env):
    """D10's second half: every line that is a label keeps its ellipsis.

    The parity line wraps by D10; the foreground sentence wraps by D13 and is
    gated separately (B108). Everything else must stay one ellipsised line.
    """
    for what, style in [
        ("a lease row's window title", S(env, "leases", 0).get("subStyle")),
        ("a display row's detail line", S(env, "hosting", 0).get("displaySubStyle")),
    ]:
        if not style:
            raise Missing("%s was not on screen" % what)
        if style.get("white-space") != "nowrap":
            return False, ("D10 says the parity line wraps and everything else keeps its ellipsis, "
                           "but %s has white-space %r" % (what, style.get("white-space")))
        if style.get("text-overflow") != "ellipsis" or style.get("overflow") != "hidden":
            return False, ("%s has overflow/ellipsis %r/%r, so a long line is cut without a mark"
                           % (what, style.get("overflow"), style.get("text-overflow")))
    return True, ""


def a15(env):
    """The tabs and the three old panels are gone; #panel-main is the one content section."""
    v = S(env, "shell", 0)["structure"]
    if v["tabs"] or v["tabButtons"]:
        return False, ("the page still has a tab strip (%d .tabs, %d [data-tab] buttons)"
                       % (v["tabs"], v["tabButtons"]))
    if v["oldPanels"]:
        return False, "the page still has %s" % ", ".join("#" + i for i in v["oldPanels"])
    if v["panelMain"] != 1:
        return False, "the page has %d #panel-main sections, expected 1" % v["panelMain"]
    if v["sections"] != 2:
        return False, ("the page has %d section.panel elements, expected #perms and #panel-main"
                       % v["sections"])
    return True, ""


def b108(env):
    """D13: the foreground-request sentence wraps because it is an ask, not a label."""
    card = S(env, "foreground", 0)
    style, tag = card.get("sentenceStyle"), card.get("sentenceTag") or ""
    if not style:
        raise Missing("the foreground card's sentence was not on screen")
    if "note" not in tag:
        return False, ("D13 re-classes the foreground sentence .sub -> .note, but it is %s" % tag)
    if style.get("white-space") != "normal" or style.get("overflow") == "hidden":
        return False, ("D13's sentence must wrap; it has white-space %r and overflow %r"
                       % (style.get("white-space"), style.get("overflow")))
    try:
        ratio = float(str(style.get("line-height")).replace("px", "")) / float(
            str(style.get("font-size")).replace("px", ""))
    except (TypeError, ValueError, ZeroDivisionError):
        return False, ("the sentence's line-height is %r over %r, not D13's 1.35"
                       % (style.get("line-height"), style.get("font-size")))
    if not near(ratio, 1.35, 0.02):
        return False, ("the sentence's line-height is %.2f, not D13's 1.35" % ratio)
    return True, ""


def c8(env):
    """The icon hole has to close, at the landing - not at the click, and not never."""
    entries = LOG(env, "close", 1)
    # 57 is the marker height the stage posts in the click's own task: no real
    # paint of this page is 57pt, so the anchor cannot be confused with one.
    anchors = [e for e in entries if e.get("n") == "dzHeight" and e.get("b") == 57]
    if not anchors:
        raise Missing("the 57pt anchor dzHeight never arrived (dzHeight values were %s)"
                      % [e.get("b") for e in entries if e.get("n") == "dzHeight"])
    anchor = anchors[0]["t"]
    hides = [e for e in entries
             if e.get("n") == "dzAboutIcon" and isinstance(e["b"], dict) and not e["b"].get("show")]
    if not hides:
        return False, ("no dzAboutIcon {show:false} after a plain close: the About icon hole is "
                       "never closed, and K11 alone cannot see that")
    gap = hides[-1]["t"] - anchor
    if gap < 180:
        return False, ("dzAboutIcon {show:false} arrives %dms after the close click; the flight is "
                       "240ms, so the hole closes before the wordmark lands" % gap)
    if gap > 420:
        return False, ("dzAboutIcon {show:false} arrives %dms after the close click, later than the "
                       "landing at 250ms" % gap)
    return True, ""


def b104(env):
    """A refused Apply is readable, and the panel returns to Apply afterwards."""
    v = S(env, "apply-fail", 0)
    seen = " ".join([b[0] for b in v.get("buttons") or []]) + " " + (v.get("panelText") or "")
    if "Failed" not in seen:
        return False, ("500ms after a refused Apply the panel reads %r: the failure is never shown"
                       % [b[0] for b in v.get("buttons") or []])
    after = S(env, "apply-fail", 1)
    if (after.get("button") or {}).get("text") != "Apply" or (after.get("button") or {}).get("disabled") is not False:
        return False, "the Apply button does not come back after a failure: %r" % (after.get("button"),)
    return True, ""


def b105(env):
    """The failure is a sentence in the danger colour, not just a button label."""
    v = S(env, "apply-fail", 0)
    notes = [c for c in v.get("colours") or []
             if c.get("tag") != "BUTTON" and len((c.get("text") or "")) >= 8 and is_danger(c.get("colour"))]
    if not notes:
        reds = [(c.get("tag"), c.get("text", "")[:24], c.get("colour")) for c in v.get("colours") or []
                if is_danger(c.get("colour"))]
        return False, ("a refused Apply leaves no danger-coloured note on the panel (red elements: %s)"
                       % (reds or "none"))
    return True, ""


def b106(env):
    """D5: the permission card is a panel and inherits the panels' margins."""
    v = S(env, "perms", 0)
    box = v.get("permsBox") or {}
    main = v.get("mainPanelBox") or {}
    style = box.get("style") or {}
    if "panel" not in (box.get("cls") or "").split() or box.get("tag") != "SECTION":
        return False, ("#perms is <%s class=%r>, not a .panel section: it cannot inherit the "
                       "panel's margins" % (box.get("tag"), box.get("cls")))
    if style.get("margin-top") != (main.get("style") or {}).get("margin-top"):
        return False, ("#perms margin-top is %r but #panel-main's is %r"
                       % (style.get("margin-top"), (main.get("style") or {}).get("margin-top")))
    if style.get("padding-bottom") != (main.get("style") or {}).get("padding-bottom"):
        return False, ("#perms padding-bottom is %r but #panel-main's is %r"
                       % (style.get("padding-bottom"), (main.get("style") or {}).get("padding-bottom")))
    content = v.get("appContent") or {}
    if box.get("rect") and content:
        if (not near(box["rect"][0], content.get("x", -999))
                or not near(box["rect"][2], content.get("width", -999))):
            return False, ("#perms sits at x=%s width %s; the page's content box is x=%s width %s, "
                           "so it is not laid out like the other panels"
                           % (box["rect"][0], box["rect"][2], content.get("x"), content.get("width")))
    return True, ""


def b107(env):
    """U7: one separator, U+00B7, in the About meta and in the MCP line."""
    meta = S(env, "about", 0)["after"].get("metaText") or ""
    line = S(env, "sharing", 0).get("mcpLine") or ""
    for what, text in (("the About meta", meta), ("the MCP line", line)):
        dots = text.count("\u00b7")
        bullets = text.count("\u2022")
        if bullets:
            return False, "%s still uses a bullet (U+2022): %r" % (what, text[:48])
        if dots != 1:
            return False, "%s has %d separators (U+00B7), expected 1: %r" % (what, dots, text[:48])
    return True, ""


PROBES = [
    # cls K: the 14 known-broken items - must FAIL on HEAD, PASS when fixed
    # cls I: invariants - must PASS on HEAD and after a rewrite
    # cls B: broken on HEAD by decision or by defect, must PASS when fixed
    dict(id="K1", cls="K", check=k1),
    dict(id="K2", cls="K", check=k2),
    dict(id="K3", cls="K", check=k3),
    dict(id="K4", cls="K", check=k4),
    dict(id="K5", cls="K", check=k5),
    dict(id="K6", cls="K", check=k6),
    dict(id="K7", cls="K", check=k7),
    dict(id="K8", cls="K", check=k8),
    dict(id="K9", cls="K", check=k9),
    dict(id="K10", cls="K", check=k10),
    dict(id="K11", cls="K", check=k11),
    dict(id="K12", cls="K", check=k12),
    dict(id="K13", cls="K", check=k13),
    dict(id="K14", cls="K", check=k14),
    dict(id="A1", cls="I", check=a1),
    dict(id="A2", cls="I", check=a2),
    dict(id="A3", cls="I", check=a3),
    dict(id="A4", cls="I", check=a4),
    dict(id="A5", cls="I", check=a5),
    dict(id="A6", cls="I", check=a6),
    dict(id="A7", cls="I", check=a7),
    dict(id="A8", cls="I", check=a8),
    dict(id="A9", cls="I", check=a9),
    dict(id="A10", cls="I", check=a10),
    dict(id="A11", cls="I", check=a11),
    dict(id="A12", cls="I", check=a12),
    dict(id="A13", cls="I", check=a13),
    dict(id="A15", cls="I", check=a15),
    dict(id="B1", cls="I", check=b1),
    dict(id="B2", cls="I", check=b2),
    dict(id="B3", cls="I", check=b3),
    dict(id="B4", cls="I", check=b4),
    dict(id="B5", cls="I", check=b5),
    dict(id="B6", cls="I", check=b6),
    dict(id="C1", cls="I", check=c1),
    dict(id="C2", cls="I", check=c2),
    dict(id="C3", cls="I", check=c3),
    dict(id="C4", cls="I", check=c4),
    dict(id="C5", cls="I", check=c5),
    dict(id="C6", cls="I", check=c6),
    dict(id="C7", cls="I", check=c7),
    dict(id="C8", cls="B", check=c8),
    dict(id="D2", cls="I", check=d2),
    dict(id="D3", cls="I", check=d3),
    dict(id="D4", cls="I", check=d4),
    dict(id="D5", cls="I", check=d5),
    dict(id="D6", cls="I", check=d6),
    dict(id="D7", cls="I", check=d7),
    dict(id="D8", cls="I", check=d8),
    dict(id="E1", cls="I", check=e1),
    dict(id="E2", cls="I", check=e2),
    dict(id="E3", cls="I", check=e3),
    dict(id="E4", cls="I", check=e4),
    dict(id="E5", cls="I", check=e5),
    dict(id="E6", cls="I", check=e6),
    dict(id="E7", cls="I", check=e7),
    dict(id="E8", cls="I", check=e8),
    dict(id="E9", cls="I", check=e9),
    dict(id="E10", cls="I", check=e10),
    dict(id="E11", cls="I", check=e11),
    dict(id="E12", cls="I", check=e12),
    dict(id="E13", cls="I", check=e13),
    dict(id="E14", cls="I", check=e14),
    dict(id="B101", cls="B", check=b101),
    dict(id="B102", cls="B", check=b102),
    dict(id="B103", cls="B", check=b103),
    dict(id="B104", cls="B", check=b104),
    dict(id="B105", cls="B", check=b105),
    dict(id="B106", cls="B", check=b106),
    dict(id="B107", cls="B", check=b107), dict(id="B108", cls="B", check=b108),
]
