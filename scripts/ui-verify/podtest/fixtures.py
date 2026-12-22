#!/usr/bin/env python3
"""Fixture states for /api/state, one file each, plus a manifest.

Same shape dz/MCPServer.swift answers (see dz/MCPServer.swift:616 and
dz/SessionController.swift:51): the panel reads ax, scr, sessions, apps,
foreground, session, remote, hosts, displays, appIcon, port, url, version.

Every value is fixed - no clock, no screen, no host state - so two runs render
the same page and report the same heights.

The states are chosen for what the container has to prove:
  01  short        the permission card, and the only state that asks for a
                   native overlay by rect (dzPermRect, MenuUI.swift:211)
  02  empty        permissions granted, nothing held: the short end
  03  three rows   a lease list: taller
  04  twelve rows  taller again, still under a 966pt screen's ceiling (870)
  04  fifty-four  ~2,300pt: far past the ceiling, so the window has to clamp and
                   the page has to be the thing that scrolls

usage: fixtures.py <outdir>   -> writes <state>.json per state + manifest.json
"""
import base64
import json
import os
import struct
import sys
import zlib


def _png(w, h, rgb):
    """A deterministic solid PNG, standing in for an app icon."""
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))

    def chunk(tag, data):
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


APP_ICON = base64.b64encode(_png(96, 96, (10, 132, 255))).decode("ascii")

STREAM = {"width": 1512, "height": 982, "frameRate": 60, "bitrate": 8000000,
          "resolutionScale": 0.75, "fecOverhead": 0.05, "audioKbps": 96}

FG_IDLE = {"mode": "idle", "app": "This Mac", "approval": "ask",
           "requiresHuman": True, "timeoutMs": 120000}


def lease(pid, app, agent, ident, token, scope="app", wid=None, title=None):
    d = {"pid": pid, "app": app, "agent": agent, "id": ident, "acquisitionId": ident,
         "token": token, "scope": scope, "coordSpace": "norm1000", "icon": APP_ICON}
    if wid is not None:
        d["wid"] = wid
    if title is not None:
        d["windowTitle"] = title
    return d


THREE = [
    lease(401, "Safari", "lead", "acq-2f81", "QH7F2K9A"),
    lease(8891, "Xcode", "h1", "acq-7c02", "M3KQ81ZP", scope="window", wid=4113,
          title="MenuUI.swift - dz"),
    lease(51230, "Terminal", "lead", "acq-1a44", "B9W2LM4T"),
]

TWELVE = THREE + [
    lease(8891, "Xcode", "u2", "acq-7c11", "R8D4T0WN", scope="window", wid=4120,
          title="index.html - dz"),
    lease(330, "Finder", "u3", "acq-3b19", "Z7X1C0V6"),
    lease(7712, "Notes", "u3", "acq-4c88", "H4R8N2YD"),
    lease(9401, "Slack", "h2", "acq-5d37", "P5T9G3SB"),
    lease(6612, "Figma", "u2", "acq-6e51", "W6J0D8FK", scope="window", wid=2201,
          title="dz - Figma"),
    lease(7710, "Chrome", "h2", "acq-7f60", "L2Y7X4MQ"),
]

# Fifty-four leases, ~2,300pt at the HEAD page's row height: far past the
# ceiling on any screen, so "the page is taller than the window" has room to be
# measured rather than asserted from a 50pt difference.
MANY = TWELVE + [
    lease(2000 + i, "Batch%d" % i, "u%d" % (i % 4), "acq-b%03d" % i, "TOK%04d" % i)
    for i in range(42)
]


def base(**over):
    s = {
        "version": "0.1.9",
        "session": {"role": "idle", "status": "Idle"},
        "stream": dict(STREAM),
        "hosts": [],
        "displays": [{"id": 1, "name": "Built-in", "width": 1512, "height": 982,
                      "scale": 2, "main": True}],
        "port": 3060,
        "url": "http://127.0.0.1:3060/mcp",
        "perms": "Permissions OK (Accessibility + Screen Recording).",
        "ax": True,
        "scr": True,
        "sessions": [],
        "apps": [],
        "appIcon": APP_ICON,
        "appPath": "/Applications/dz.app",
        "foreground": dict(FG_IDLE),
        "share": {"folder": ""},
        "inputTap": {"available": True, "taps": 0},
        "remote": {"expose": False, "address": "", "token": ""},
    }
    s.update(over)
    return s


STATES = [
    {
        "name": "01-empty",
        "roles": ["height"],
        "note": "first render of the document: permissions granted, nothing "
                "held. It is first on purpose - dz/index.html hides the three "
                "panels whenever permissions are missing and never unhides them "
                "on the way back (state 05 notes the measurement), so a cold "
                "open into the permission card would leave every later state "
                "with an empty panel and a 55pt page.",
        "expect": {"underCeiling": True},
        "state": base(),
    },
    {
        "name": "02-three-leases",
        "roles": ["height"],
        "note": "three leases, one of them window-scoped: one row each",
        "expect": {"underCeiling": True},
        "state": base(sessions=list(THREE)),
    },
    {
        "name": "03-twelve-leases",
        "roles": ["height"],
        "note": "twelve leases: taller, still under the ceiling",
        "expect": {"underCeiling": True},
        "state": base(sessions=list(TWELVE)),
    },
    {
        "name": "04-many-leases",
        "roles": ["height", "clamp", "scroll"],
        "note": "fifty-four leases, far past any ceiling this Mac has: the only "
                "state where the page is much taller than the window",
        "expect": {"underCeiling": False},
        "state": base(sessions=list(MANY)),
    },
    {
        "name": "05-permission-card",
        "roles": ["height", "perm-overlay"],
        "note": "both permissions missing: the panel is the card, and the only "
                "state that posts dzPermRect{show:true} (index.html:310)",
        "expect": {"underCeiling": True},
        "state": base(ax=False, scr=False, sessions=[], apps=[],
                      perms="Missing: Accessibility + Screen Recording."),
    },
]


def main():
    out = os.path.abspath(sys.argv[1])
    os.makedirs(out, exist_ok=True)
    manifest = []
    for item in STATES:
        fname = item["name"] + ".json"
        with open(os.path.join(out, fname), "w") as f:
            json.dump(item["state"], f, sort_keys=True)
        manifest.append({"name": item["name"], "file": fname, "roles": item["roles"],
                         "note": item["note"], "expect": item["expect"]})
    with open(os.path.join(out, "manifest.json"), "w") as f:
        json.dump({"states": manifest}, f, indent=1, sort_keys=True)
    print("fixtures: %d states in %s" % (len(manifest), out))


if __name__ == "__main__":
    main()