#!/usr/bin/env python3
"""Fixtures for /api/state.

One dict per capture state, in the shape dz/MCPServer.swift answers. Every value
is fixed: the fixtures never read the clock, so two runs render the same page.

Shapes, for reference (dz/MCPServer.swift:616, dz/SessionController.swift:51,
dz/DesktopState.swift:377):
  session:  {role, status, settings?, hostId?, profileName?, hostState?,
             configured?, error?, bytes, frames, packets, fps, mbps, skipped,
             skippedIdentical, skippedBusy, skippedCadence, effectiveFec,
             received, receivedFps, dropped, repaired, gated, videoResets, sent}
  sessions: [{pid, app, agent, id, acquisitionId, token, scope, coordSpace, icon,
              wid?, windowTitle?}]
  foreground: {mode: idle|pending|active, requestId?, agent?, reason?,
               sessionId?, observation?, startedAt?|requestedAt?, app, approval,
               requiresHuman, timeoutMs}
"""
import base64
import struct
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


# The real panel draws dz's own icon here, through a native NSImageView over the
# page (MenuUI.swift:223). A fixture cannot supply that, so this flat tile stands
# in for it and keeps the box the same size.
APP_ICON = base64.b64encode(_png(96, 96, (10, 132, 255))).decode("ascii")

DISPLAY_MAIN = {"id": 1, "name": "Built-in Retina Display", "width": 1512, "height": 982, "scale": 2, "main": True}
DISPLAY_STUDIO = {"id": 2, "name": "Studio Display", "width": 2560, "height": 1440, "scale": 2, "main": False}
DISPLAY_SIDECAR = {"id": 11, "name": "Sidecar", "width": 1920, "height": 1080, "scale": 1, "main": False}

STREAM = {"width": 1512, "height": 982, "frameRate": 60, "bitrate": 8000000,
          "resolutionScale": 0.75, "fecOverhead": 0.05, "audioKbps": 96}

HOST_A = {"id": "host-studio", "alias": "Studio", "address": "100.64.0.12",
          "profileName": "Studio", "settings": STREAM}
HOST_B = {"id": "host-mini", "alias": "Mini", "address": "mini.tailnet.ts.net",
          "profileName": "Balanced", "settings": STREAM}


def _lease(pid, app, agent, ident, token, scope="app", wid=None, title=None):
    d = {"pid": pid, "app": app, "agent": agent, "id": ident, "acquisitionId": ident,
         "token": token, "scope": scope, "coordSpace": "norm1000", "icon": APP_ICON}
    if wid is not None:
        d["wid"] = wid
    if title is not None:
        d["windowTitle"] = title
    return d


TWO_LEASES = [
    _lease(401, "Safari", "lead", "acq-2f81", "QH7F2K9A"),
    _lease(8891, "Xcode", "h1", "acq-7c02", "M3KQ81ZP", scope="window", wid=4113,
           title="MenuUI.swift — dz"),
]

LONG_LIST = [
    _lease(401, "Safari", "lead", "acq-2f81", "QH7F2K9A"),
    _lease(8891, "Xcode", "h1", "acq-7c02", "M3KQ81ZP", scope="window", wid=4113,
           title="MenuUI.swift — dz"),
    _lease(8891, "Xcode", "u2", "acq-7c11", "R8D4T0WN", scope="window", wid=4120,
           title="index.html — dz"),
    _lease(51230, "Terminal", "lead", "acq-1a44", "B9W2LM4T"),
    _lease(330, "Finder", "u3", "acq-3b19", "Z7X1C0V6"),
    _lease(7712, "Notes", "u3", "acq-4c88", "H4R8N2YD"),
    _lease(9401, "Slack", "h2", "acq-5d37", "P5T9G3SB"),
    _lease(6612, "Figma", "u2", "acq-6e51", "W6J0D8FK", scope="window", wid=2201,
           title="dz — Figma"),
    _lease(7710, "Chrome", "h2", "acq-7f60", "L2Y7X4MQ"),
    _lease(4401, "Music", "u4", "acq-8a12", "C1N5V9RA"),
    _lease(5502, "Photos", "u4", "acq-9b03", "T4K8B2WP"),
    _lease(880, "Mail", "lead", "acq-0c94", "F6M1Q7YE"),
]

FG_IDLE = {"mode": "idle", "app": "This Mac", "approval": "ask", "requiresHuman": True, "timeoutMs": 120000}
FG_PENDING = {"mode": "pending", "requestId": "fg-7f3a", "agent": "h1",
              "reason": "h1 wants the real pointer and keyboard",
              "app": "This Mac", "requestedAt": 0, "approval": "ask",
              "requiresHuman": True, "timeoutMs": 120000}
FG_ACTIVE = {"mode": "active", "requestId": "fg-7f3a", "sessionId": "s-9c1", "agent": "h1",
             "app": "This Mac", "observation": "clean", "startedAt": 0,
             "approval": "ask", "requiresHuman": True, "timeoutMs": 120000}


def base(**over):
    s = {
        "version": "0.1.9",
        "session": {"role": "idle", "status": "Idle"},
        "stream": dict(STREAM),
        "hosts": [],
        "displays": [dict(DISPLAY_MAIN)],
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


HOSTING_SESSION = {
    "role": "host", "status": "Hosting: 4312 frames, 90312 packets",
    "settings": dict(STREAM),
    "hostState": {"hostName": "This Mac", "displayID": 1, "configured": True,
                  "settings": dict(STREAM),
                  "displays": [dict(DISPLAY_MAIN), dict(DISPLAY_STUDIO)]},
    "bytes": 12582912, "frames": 4312, "packets": 90312, "fps": 59.7, "mbps": 8.4,
    "skipped": 4, "skippedIdentical": 12, "skippedBusy": 3, "skippedCadence": 2,
    "effectiveFec": 0.06, "received": 90312,
}

REMOTING_SESSION = {
    "role": "client", "status": "Connected: 900 frames shown, 3 dropped",
    "hostId": "host-studio", "profileName": "Studio",
    "settings": dict(STREAM), "configured": True,
    "hostState": {"hostName": "Studio Mac", "displayID": 2, "configured": True,
                  "settings": dict(STREAM),
                  "displays": [dict(DISPLAY_STUDIO), dict(DISPLAY_SIDECAR)]},
    "frames": 900, "received": 90120, "latencyMs": 12, "latencyPeakMs": 48,
    "videoResets": 1, "receivedFps": 59.5, "dropped": 3, "repaired": 7, "gated": 1,
    "gaps": 0, "sent": 90400, "mbps": 7.9, "fps": 60, "skipped": 2, "targetFps": 60,
    "effectiveFec": 0.05,
}


# A list long enough to be taller than any window the popover could give it:
# 24 leases is ~1120 pt, past both the 720 pt ceiling at 5309ac1 and the
# screen-budget ceiling D4 introduces. Without a page this tall there is no
# "window shorter than page" case to shoot.
HUGE_LIST = LONG_LIST + [
    _lease(2000 + i, "Batch%d" % i, "u%d" % (i % 4), "acq-b%03d" % i, "TOK%04d" % i)
    for i in range(12)
]

# Hosting with MCP exposed: the one state that has the selected display row
# (the picker needs two displays and a live session) *and* the mcp-line
# copyables (which only appear while sharing).
HOSTING_SHARING = dict(HOSTING_SESSION)
SHARING_REMOTE = {"expose": True, "address": "dz-studio.tailnet.ts.net", "token": "T9K2M4XR"}


def states():
    """The capture list. Order is fixed: it is part of the output."""
    return [
        {
            "name": "00-no-permissions",
            "note": "Accessibility and Screen Recording both missing: the panel is the permission card and the head's actions are disabled",
            "state": base(ax=False, scr=False,
                          perms="Missing: Accessibility + Screen Recording. Grant as dz.app via the button below."),
            "ready": "!!document.querySelector('#perms .perm')",
            "actions": [],
        },
        {
            "name": "01-no-leases",
            "note": "permissions granted, nothing held: the idle head and an empty #panel-main (no empty line or setup prompt)",
            "state": base(),
            "ready": "document.querySelectorAll('#actions button').length === 3 && Array.from(document.querySelectorAll('#actions button')).map(b => b.textContent).join('/') === 'This Mac/Computer/Add Host' && document.getElementById('panel-main').childElementCount === 0",
            "actions": [],
        },
        {
            "name": "02-one-app-lease",
            "note": "one app lease: glyph, app, token, Stop",
            "state": base(sessions=[TWO_LEASES[0]], apps=[{"pid": 401, "app": "Safari",
                                                          "icon": APP_ICON, "token": "QH7F2K9A",
                                                          "lastActivity": 0}]),
            "ready": "document.querySelectorAll('#panel-main .row').length === 1",
            "actions": [],
        },
        {
            "name": "03-two-window-leases",
            "note": "two window leases on one app: one row each, each with its own window title",
            "state": base(sessions=[TWO_LEASES[1], _lease(8891, "Xcode", "u2", "acq-7c11",
                                                          "R8D4T0WN", scope="window", wid=4120,
                                                          title="index.html — dz")]),
            "ready": "document.querySelectorAll('#panel-main .row').length === 2",
            "actions": [],
        },
        {
            "name": "04-long-list-12",
            "note": "twelve leases: the tallest panel",
            "state": base(sessions=LONG_LIST),
            "ready": "document.querySelectorAll('#panel-main .row').length === 12",
            "actions": [],
        },
        {
            "name": "05-foreground-pending",
            "note": "a pending approval: the card, Deny and End Background & Allow",
            "state": base(sessions=TWO_LEASES, foreground=dict(FG_PENDING)),
            "ready": "!!document.querySelector('#panel-main .card .primary')",
            "actions": [],
        },
        {
            "name": "06-foreground-active",
            "note": "a held grant: the card and Stop",
            "state": base(sessions=[], foreground=dict(FG_ACTIVE)),
            "ready": "!!document.querySelector('#panel-main .card .destructive')",
            "actions": [],
        },
        {
            "name": "07-remote-idle-hosts",
            "note": "idle with nothing running and two saved hosts",
            "state": base(hosts=[dict(HOST_A), dict(HOST_B)]),
            "ready": "document.querySelectorAll('#panel-main .row').length === 2",
            "actions": [],
        },
        {
            "name": "08-hosting",
            "note": "hosting: Stop Sharing in the head, the display picker, four stat rows",
            "state": base(session=dict(HOSTING_SESSION),
                          displays=[dict(DISPLAY_MAIN), dict(DISPLAY_STUDIO)]),
            "ready": "document.querySelectorAll('#panel-main .stat').length === 4",
            "actions": [],
        },
        {
            "name": "09-remoting",
            "note": "remoting as client: the identity card, Stop Remote in the head, the Viewing row, four stat rows, six settings rows",
            "state": base(session=dict(REMOTING_SESSION),
                          displays=[dict(DISPLAY_MAIN)],
                          hosts=[dict(HOST_A), dict(HOST_B)]),
            "ready": "!!document.querySelector('#panel-main .card.live')",
            "actions": [],
        },
        {
            "name": "10-settings-idle",
            "note": "idle, no session: #panel-main has no settings rows at all",
            "state": base(),
            "ready": "Array.from(document.querySelectorAll('#actions button')).map(b => b.textContent).join('/') === 'This Mac/Computer/Add Host' && document.querySelectorAll('#panel-main .field').length === 0",
            "actions": [],
        },
        {
            "name": "11-settings-client",
            "note": "remoting client: six settings rows in #panel-main (resolution, bitrate, frame rate, audio, parity, port), no tab click",
            "state": base(session=dict(REMOTING_SESSION)),
            "ready": "document.querySelectorAll('#panel-main .field').length === 6",
            "actions": [],
        },
        {
            "name": "12-about-open",
            "note": "about, settled: wordmark and version centred in the head, actions and Quit gone",
            "state": base(sessions=TWO_LEASES),
            "record": "aboutFlight",
            "actions": [{"click": "#about"}, {"wait": 700}],
            "ready": "!!document.getElementById('about-name') && document.body.classList.contains('about')",
        },
        {
            "name": "13-about-mid-flight",
            "note": "about, frozen 120 ms into the toggle: the wordmark transform at ~120 ms, chrome fading",
            "state": base(sessions=TWO_LEASES),
            "actions": [{"freeze": 120}],
            "ready": "!!document.getElementById('about-name') && document.body.classList.contains('about')",
            "settle_ms": 0,
        },
        {
            "name": "14-about-flight-40ms",
            "note": "the same toggle frozen at 40 ms, where the wordmark is still visibly between the corner and the centre (the 120 ms frame is 97% of the way there)",
            "state": base(sessions=TWO_LEASES),
            "actions": [{"freeze": 40}],
            "ready": "!!document.getElementById('about-name') && document.body.classList.contains('about')",
            "settle_ms": 0,
        },
        {
            "name": "15-perms-regained",
            "note": "permissions arrive while the panel is open: the fixture changes under the page and the page repaints itself through refresh(true), with no reload. At 5309ac1 the panel stays empty here.",
            "state": base(ax=False, scr=False,
                          perms="Missing: Accessibility + Screen Recording. Grant as dz.app via the button below."),
            "ready": "!!document.querySelector('#perms .perm')",
            "then": {
                "state": base(),
                "call": "refresh(true)",
                "ready": "!document.querySelector('#perms .perm')",
            },
        },
        # ---- the four cases the first sixteen could not reach ---------------
        {
            "name": "16-clamped-24-leases",
            "note": ("the page is taller than the window the popover would give it: 24 leases in a "
                     "window held at the native clamp, so D4 (does the page scroll, or is the bottom "
                     "cut off) has something to measure"),
            "state": base(sessions=HUGE_LIST),
            "ready": "document.querySelectorAll('#panel-main .row').length === 24",
            "actions": [],
            "windowClamped": "the window is the popover's own clamp, not the content height",
        },
        {
            "name": "17-inputs-remote",
            "note": ("hosting while MCP is exposed: the head's action button, Quit, the selected display "
                     "row, the row under it and an mcp-line copyable, all hovered and pressed for real"),
            "state": base(session=HOSTING_SHARING,
                          displays=[dict(DISPLAY_MAIN), dict(DISPLAY_STUDIO)],
                          remote=dict(SHARING_REMOTE)),
            "ready": "!!document.querySelector('#panel-main .display[aria-checked=\"true\"]')",
            "actions": [],
            "inputs": [
                {"id": "actionButton", "selector": "#actions button",
                 "role": "a head action button (Stop Sharing) - the #actions row's own hover"},
                {"id": "quit", "selector": "#quit", "role": "Quit - D8"},
                {"id": "displaySelected", "selector": "#panel-main .display[aria-checked=\"true\"]",
                 "role": "the selected display row - D8"},
                {"id": "displayUnselected", "selector": "#panel-main .display[aria-checked=\"false\"]",
                 "role": "the row under it, which has a :hover rule today",
                 "control": "if this one does not change, the pointer never landed and every other "
                            "row is a broken probe, not a finding"},
                {"id": "copyable", "selector": "#panel-main .mcp-line .copyable",
                 "role": "a copyable value, which has a :hover rule today"},
            ],
        },
        {
            "name": "18-inputs-agents",
            "note": "one lease: the token copyable and the small Stop button, hovered and pressed for real",
            "state": base(sessions=[TWO_LEASES[0]]),
            "ready": "document.querySelectorAll('#panel-main .row').length === 1",
            "actions": [],
            "inputs": [
                {"id": "copyable", "selector": "#panel-main .copyable", "role": "the lease token"},
                {"id": "smallButton", "selector": "#panel-main .row .small", "role": "Stop"},
            ],
        },
        {
            "name": "19-editor-add-host",
            "note": ("the host editor open with nothing typed: the Add button is disabled; both fields "
                     "filled: it is enabled. D7's editor half"),
            "state": base(hosts=[dict(HOST_A), dict(HOST_B)]),
            "ready": "document.querySelectorAll('#panel-main .row').length === 2",
            "actions": [{"clickText": ["#actions", "Add Host"]}],
            "editor": {
                "box": "#panel-main .editor",
                "button": "#panel-main .editor .primary",
                "fill": ["Lab", "100.64.0.9"],
                "how": "click Add Host in #actions, then type into each field with real keystrokes "
                       "and read the primary button after zero, one and two fields",
            },
        },
        {
            "name": "20-delete-confirm",
            "note": ("the first saved host asked to delete itself: Delete and Cancel on the same row. "
                     "D7 says Delete is the filled one"),
            "state": base(hosts=[dict(HOST_A), dict(HOST_B)]),
            "ready": "document.querySelectorAll('#panel-main .row').length === 2",
            "actions": [{"clickText": ["#panel-main .row", "\u00d7"]}],
            "confirm": {
                "row": "#panel-main .row",
                "how": "click the x in the first saved host row, then read both buttons on it",
                "deleteText": "Delete",
                "cancelText": "Cancel",
            },
        },
        {
            "name": "21-typed-bitrate",
            "note": ("the Bitrate number driven to 40, four times the slider's max of 10: what the "
                     "slider's max becomes, what the slider shows, what the Apply path puts on the "
                     "wire. D3"),
            "state": base(session=dict(REMOTING_SESSION)),
            "ready": "document.querySelectorAll('#panel-main .field').length === 6",
            "actions": [{"typeField": ["bitrate", "40"]}],
            "typed": {
                "field": "bitrate",
                "value": "40",
                "why": "40 is 4x the slider's own max of 10 and well under the number input's 200",
                "how": "type into the number input with real keystrokes, read the slider, then click "
                       "Apply and read the payload the page actually posts",
            },
        },
    ]
