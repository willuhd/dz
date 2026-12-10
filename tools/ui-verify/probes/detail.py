#!/usr/bin/env python3
"""Print the measurement behind every K verdict on one ref.

Reporting tool only: it calls the same case table and the same accessors the gate
uses, then prints the numbers each K check reads. It changes no probe and no
threshold, so a verdict from here is the gate's verdict with its evidence.

    python3 detail.py <ref|path>
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import probes            # noqa: E402
import cases             # noqa: E402
import checks            # noqa: E402

NEEDED = ["app-leases", "perms", "about", "about-rapid", "about-noperms",
          "settings-client", "remote-idle", "shell", "sig-agent", "sig-displays",
          "leases", "foreground", "hosting", "close", "apply-fail", "sharing"]


def show(name, value):
    print("    %-22s %s" % (name, value))


def main(argv):
    ref = argv[1] if len(argv) > 1 else "HEAD"
    html, meta = probes.resolve(ref)
    print("ref %s: %s" % (meta["ref"], meta["what"]))
    env = {}
    for case in cases.CASES:
        if case["name"] in NEEDED:
            env[case["name"]] = probes.run_case(html, case)

    S, LOG, every = checks.S, checks.LOG, checks.every_message

    print("\nK1  the lease-row app name is not the page container")
    v = S(env, "app-leases", 0)
    show("name padding", v["nameStyle"]["padding"])
    show("name box height", v["nameRect"][3])
    show("row heights (2 rows)", v["rowRects"][0][3])
    show("glyph", v["glyphRect"][2])

    print("\nK2  the parity line fits its field")
    p = S(env, "settings-client", 0)["parity"]
    show("clientWidth / scrollWidth", "%s / %s" % (p["clientWidth"], p["scrollWidth"]))
    show("overflow", p["scrollWidth"] - p["clientWidth"])
    show("white-space / display", "%s / %s" % (p["subStyle"]["white-space"], p["subStyle"]["display"]))
    show("text", p["subText"])

    print("\nK3  a permitted push leaves a visible panel")
    v = S(env, "perms", 1)
    show("#panel-agents.hidden", v["agentsHidden"])
    show("children / .app height", "%s / %s" % (v["agentsChildren"], v["appRect"][3]))
    show("panel text", v["agentsText"])

    print("\nK4  About mode hides the permission card")
    v = S(env, "about-noperms", 0)
    show("#perms display", v["permsDisplay"])
    show("card on screen", v["permOnScreen"])
    show("card rect", v["permRect"])
    show(".app height", v["appRect"][3])
    show("row centre / head centre", "%s / %s" % (v["rowCentre"], v["headCentre"]))

    print("\nK5  the About row sits on the head axis")
    v = S(env, "about", 0)["after"]
    show("row centre / head centre", "%s / %s" % (v["rowCentre"], v["headCentre"]))
    show("delta", round(abs(v["rowCentre"] - v["headCentre"]), 2))

    print("\nK6  dzPermRect posts the icon's own box")
    entries = [e for c, i, e in every(env, "dzPermRect") if isinstance(e["b"], dict) and e["b"].get("show")]
    show("posted rect", entries[-1]["b"] if entries else "never posted")
    show("the icon's rect", S(env, "perms", 0)["imgRect"])

    print("\nK7  the editor keeps its bottom padding as the last child")
    v = S(env, "remote-idle", 2)
    show("padding mid-list", (v.get("mid") or {}).get("padding"))
    show("padding as last child", (v.get("last") or {}).get("padding"))
    show("editor height mid / last", "%s / %s" % ((v.get("mid") or {}).get("rect", [0, 0, 0, 0])[3],
                                                  (v.get("last") or {}).get("rect", [0, 0, 0, 0])[3]))

    print("\nK8  the close lands on the corner")
    v = S(env, "about", 1)
    show("last frame, glyphs", v["endText"])
    show("last frame, box", v["end"])
    show("the corner dz", v["target"])
    show("glyph delta y / x", "%.1f / %.1f" % (v["endText"][1] - v["target"][1], v["endText"][0] - v["target"][0]))

    print("\nK9  the first About paint is instant")
    show("icon transition at open", S(env, "about", 0)["sync"]["iconTransition"])
    show("durations", checks.durations(S(env, "about", 0)["sync"]["iconTransition"]))

    print("\nK10 a rapid close->open keeps a wordmark")
    v = S(env, "about-rapid", 1)
    show("body class", v["bodyClass"])
    show("#about-inline hidden", v["inlineHidden"])
    show("#about-name rect", v["nameRect"])
    show("corner mark shows", v["markHTML"])

    print("\nK11 the icon hole closes when the wordmark lands")
    entries = [e for c, i, e in every(env, "dzAboutIcon") if c == "about" and i == 1]
    show("dzAboutIcon during the close", [(e["b"], e["t"]) for e in entries] or "nothing posted")
    show("flight frozen at", "238ms of 240 (land at 250)")

    print("\nK12 tabs and Quit have the quiet hover")
    v = S(env, "shell", 2)
    show(".tabs button hover rules", v["rules"]["tabs"])
    show("#quit hover rules", v["rules"]["quit"])
    show("hover rules in the sheet", v["hoverRuleCount"])

    print("\nK13 the Apply outcome survives 500ms")
    v = S(env, "settings-client", 1)
    show("buttons at 500ms", (v.get("at500") or {}).get("buttonTexts"))
    show("panel at 500ms", ((v.get("at500") or {}).get("panelText") or "")[:96])
    show("settled", v.get("settled"))

    print("\nK14 a push that changes only a signature field repaints")
    v = S(env, "sig-agent", 0)
    show("card before", (v.get("before") or "")[:60])
    show("card after", (v.get("after") or "")[:60])
    d = S(env, "sig-displays", 0)
    show("displays before", d["before"]["names"])
    show("displays after", d["after"]["names"])

    print("\nA13  the ellipsis stays everywhere except the parity field")
    show("lease row .sub", S(env, "leases", 0).get("subStyle"))
    fg = S(env, "foreground", 0)
    show("card sentence element", fg.get("sentenceTag"))
    show("card sentence style", fg.get("sentenceStyle"))
    show("display row .sub", S(env, "hosting", 0).get("displaySubStyle"))

    print("\nC8   the icon hole closes at the landing")
    events = LOG(env, "close", 1)
    anchor = [e for e in events if e.get("n") == "dzHeight" and e.get("b") == 57]
    hides = [e for e in events if e.get("n") == "dzAboutIcon" and isinstance(e["b"], dict)
             and not e["b"].get("show")]
    show("anchor dzHeight (57pt)", anchor[0]["t"] if anchor else "never posted")
    show("dzAboutIcon show:false", hides[-1]["t"] if hides else "never posted")
    show("gap", ("%dms" % (hides[-1]["t"] - anchor[0]["t"])) if hides and anchor else "-")

    print("\nB103 Delete carries the danger fill, Cancel is the ghost")
    v = S(env, "remote-idle", 1)
    for b in v["buttons"]:
        show("%-7s" % b[0], "%s  -> %s" % (b[3].get("background-color"), checks.rgba(b[3].get("background-color"))))

    print("\nB104/B105 a refused Apply")
    v = S(env, "apply-fail", 0)
    show("buttons at 500ms", v.get("buttons"))
    notes = [c for c in v.get("colours") or []
             if c.get("tag") != "BUTTON" and len(c.get("text") or "") >= 8
             and checks.is_danger(c.get("colour"))]
    show("danger notes", [(c["tag"], c["text"][:40], c["colour"]) for c in notes] or "none")
    show("recovered", S(env, "apply-fail", 1).get("button"))

    print("\nB106 the permission card is a panel")
    v = S(env, "perms", 0)
    show("#perms", "%s.%r %s rect %s" % (v["permsBox"]["tag"], v["permsBox"]["cls"],
                                         v["permsBox"]["style"], v["permsBox"]["rect"]))
    show("panel", "%r %s" % (v["agentsBox"]["cls"], v["agentsBox"]["style"]))
    show("content box", v.get("appContent"))

    print("\nB107 the separator glyph")
    show("about meta", S(env, "about", 0)["after"].get("metaText"))
    show("mcp line", S(env, "sharing", 0).get("mcpLine"))
    show("mcp separators", S(env, "sharing", 0).get("separators"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
