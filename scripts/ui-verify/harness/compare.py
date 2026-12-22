#!/usr/bin/env python3
"""Compare two harness runs by numbers.

    sh scripts/ui-verify/harness/compare.sh .agents/tmp/verify/harness/before \
                                         .agents/tmp/verify/harness/after

Reads states.json from both runs and prints only what changed, per state, per
named element, per field. Also decodes the PNGs (no dependencies; the images are
plain 8-bit non-interlaced) and reports how many pixels moved and where.

Writes <after>/compare.json with the same information, machine readable.
"""
import json
import os
import struct
import sys
import zlib

NON_VISUAL = {("source", "mode"), ("source", "note"), ("source", "workingTreeDirty"),
              ("source", "path"),
              ("source", "onBaseline"), ("source", "sourceSha256"), ("source", "sourceBytes"),
              ("source", "servedBytes"), ("source", "commit"), ("source", "blob"),
              ("source", "baselineRef")}


# ---------------------------------------------------------------- PNG decoding

def read_png(path):
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("%s is not a PNG" % path)
    pos = 8
    width = height = depth = color = interlace = None
    idat = bytearray()
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        kind = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            width, height, depth, color, _comp, _filt, interlace = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
    if depth != 8 or interlace != 0:
        raise ValueError("%s: only 8-bit non-interlaced PNGs are supported (depth %s, interlace %s)"
                         % (path, depth, interlace))
    channels = {0: 1, 2: 3, 4: 2, 6: 4}[color]
    raw = zlib.decompress(bytes(idat))
    stride = width * channels
    out = bytearray(height * stride)
    prev = bytearray(stride)
    pos = 0
    for row in range(height):
        ftype = raw[pos]
        pos += 1
        line = bytearray(raw[pos:pos + stride])
        pos += stride
        if ftype == 1:
            for i in range(channels, stride):
                line[i] = (line[i] + line[i - channels]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = line[i - channels] if i >= channels else 0
                b = prev[i]
                c = prev[i - channels] if i >= channels else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pred) & 0xFF
        elif ftype != 0:
            raise ValueError("%s: bad filter %d" % (path, ftype))
        out[row * stride:(row + 1) * stride] = line
        prev = line
    return {"w": width, "h": height, "channels": channels, "stride": stride, "pixels": out}


def png_diff(path_a, path_b):
    a = read_png(path_a)
    b = read_png(path_b)
    if (a["w"], a["h"]) != (b["w"], b["h"]):
        return {"sizeA": [a["w"], a["h"]], "sizeB": [b["w"], b["h"]], "changed": None,
                "note": "different image sizes, not compared pixel for pixel"}
    ch = a["channels"]
    stride = a["stride"]
    pa, pb = a["pixels"], b["pixels"]
    changed = 0
    max_delta = 0
    x0 = y0 = 10 ** 9
    x1 = y1 = -1
    for i in range(0, len(pa), ch):
        if pa[i:i + ch] != pb[i:i + ch]:
            changed += 1
            delta = max(abs(pa[i + k] - pb[i + k]) for k in range(ch))
            if delta > max_delta:
                max_delta = delta
            pixel = i // ch
            x = pixel % a["w"]
            y = pixel // a["w"]
            if x < x0: x0 = x
            if x > x1: x1 = x
            if y < y0: y0 = y
            if y > y1: y1 = y
    total = a["w"] * a["h"]
    return {"size": [a["w"], a["h"]], "changed": changed, "total": total,
            "percent": round(100.0 * changed / total, 3) if total else 0,
            "maxChannelDelta": max_delta,
            "bbox": [x0, y0, x1, y1] if changed else None}


# ---------------------------------------------------------------- state diffing

def flatten(state):
    """state -> {dotted key: value} for everything that can be compared."""
    flat = {}
    for key in ("viewport", "page", "height"):
        for sub, value in (state.get(key) or {}).items():
            if sub in ("measuredAppHeight", "innerHeight", "innerWidth", "nativeClampedHeight",
                       "nativeClampDelta", "clamped", "reportedToNative", "activePanelId",
                       "bodyClass", "actionLabels", "docScrollHeight", "dpr", "colorScheme"):
                flat["%s.%s" % (key, sub)] = value
    flat["note"] = state.get("note")
    for name, element in (state.get("elements") or {}).items():
        prefix = "elements.%s" % name
        flat[prefix + ".present"] = element.get("present")
        if not element.get("present"):
            continue
        for axis, value in (element.get("rect") or {}).items():
            flat["%s.rect.%s" % (prefix, axis)] = value
        flat[prefix + ".overflow.clipped"] = (element.get("overflow") or {}).get("clipped")
        flat[prefix + ".overflow.scrollW"] = (element.get("overflow") or {}).get("scrollW")
        flat[prefix + ".overflow.clientW"] = (element.get("overflow") or {}).get("clientW")
        flat[prefix + ".text"] = element.get("text")
        for prop, value in (element.get("styles") or {}).items():
            flat["%s.style.%s" % (prefix, prop)] = value

    # The states added after the first sixteen are measurements like any other:
    # the input states, the typed/editor/confirm flows, the scroll facts, the
    # hairline rasterisation and the probe verdicts all belong in the diff.
    flat["pngKind"] = state.get("pngKind")
    flat["devicePixelsPerCss"] = state.get("devicePixelsPerCss")
    flat["skipped"] = state.get("skipped")
    for ctl_id, ctl in ((state.get("inputs") or {}).get("controls") or {}).items():
        prefix = "inputs.%s" % ctl_id
        flat[prefix + ".present"] = ctl.get("present")
        flat[prefix + ".hover.matched"] = ((ctl.get("hover") or {}).get("matched") or {}).get("hover")
        flat[prefix + ".resting.background"] = (((ctl.get("resting") or {}).get("styles")) or {}).get("background-color")
        flat[prefix + ".hover.background"] = (((ctl.get("hover") or {}).get("styles")) or {}).get("background-color")
        flat[prefix + ".hover.changed"] = " ".join((ctl.get("hover") or {}).get("changed") or [])
        flat[prefix + ".focus.captured"] = (ctl.get("focus") or {}).get("captured")
        flat[prefix + ".focus.outline"] = (((ctl.get("focus") or {}).get("styles")) or {}).get("outline-style")
        flat[prefix + ".active.captured"] = (ctl.get("active") or {}).get("captured")
        flat[prefix + ".active.background"] = (((ctl.get("active") or {}).get("styles")) or {}).get("background-color")
        flat[prefix + ".active.sideEffects"] = " ".join((ctl.get("active") or {}).get("sideEffects") or [])
    typed = state.get("typed") or {}
    if typed:
        flat["typed.typed"] = typed.get("typed")
        flat["typed.how"] = (typed.get("how") or {}).get("how")
        for phase in ("before", "after"):
            block = typed.get(phase) or {}
            slider = block.get("slider") or {}
            number = block.get("number") or {}
            flat["typed.%s.sliderMax" % phase] = slider.get("max")
            flat["typed.%s.sliderValue" % phase] = slider.get("value")
            flat["typed.%s.numberValue" % phase] = number.get("value")
            flat["typed.%s.draft" % phase] = (block.get("draft") or {}).get("value")
        apply_blk = typed.get("apply") or {}
        flat["typed.apply.posted"] = apply_blk.get("posted")
        flat["typed.apply.wireMegabits"] = apply_blk.get("wireMegabits")
        flat["typed.apply.body"] = json.dumps(apply_blk.get("body"), sort_keys=True)
    for phase in (state.get("editor") or {}).get("phases") or []:
        index = phase.get("filled")
        flat["editor.filled%s.disabled" % index] = phase.get("disabled")
        flat["editor.filled%s.label" % index] = phase.get("label")
        flat["editor.filled%s.background" % index] = (phase.get("styles") or {}).get("background-color")
        flat["editor.filled%s.opacity" % index] = (phase.get("styles") or {}).get("opacity")
    confirm = state.get("confirmDelete") or {}
    if confirm:
        for side in ("delete", "cancel"):
            block = confirm.get(side) or {}
            styles = block.get("styles") or {}
            flat["confirm.%s.background" % side] = styles.get("background-color")
            flat["confirm.%s.color" % side] = styles.get("color")
            flat["confirm.%s.opacity" % side] = styles.get("opacity")
        flat["confirm.stronger"] = confirm.get("strongerBackground")
        flat["confirm.fill.delete"] = (confirm.get("fill") or {}).get("delete")
        flat["confirm.fill.cancel"] = (confirm.get("fill") or {}).get("cancel")
    scroll = state.get("scroll") or {}
    if scroll:
        for key in ("verdict", "userScrollable", "hiddenPx", "hiddenShare", "moreThanAWindow"):
            flat["scroll." + key] = scroll.get(key)
        flat["scroll.contentHeight"] = (scroll.get("document") or {}).get("scrollHeight")
        flat["scroll.windowHeight"] = (scroll.get("document") or {}).get("clientHeight")
        flat["scroll.overflowY"] = json.dumps(scroll.get("overflowY"), sort_keys=True)
        flat["scroll.effectiveOverflowY"] = (scroll.get("effectiveOverflowY") or {}).get("value")
        flat["scroll.lastElementWhenScrolled"] = json.dumps(
            ((scroll.get("afterScrollingToTheEnd") or {}).get("reached") or {}).get("lastElement"),
            sort_keys=True)
    for item in (state.get("hairlines") or {}).get("items") or []:
        prefix = "hairlines.%s" % (item.get("cls") or "?")
        flat[prefix + ".declaredCss"] = item.get("declaredCss")
        flat[prefix + ".computedBorderTop"] = item.get("computedBorderTop")
        flat[prefix + ".deviceRows"] = item.get("deviceRows")
        flat[prefix + ".renderedCssThickness"] = item.get("renderedCssThickness")
        flat[prefix + ".verdict"] = item.get("verdict")
    for probe in state.get("probes") or []:
        flat["probes." + probe.get("id", "?")] = probe.get("verdict")
    return flat


def compare(before_dir, after_dir, verbose=True):
    for directory in (before_dir, after_dir):
        if not os.path.exists(os.path.join(directory, "states.json")):
            sys.stderr.write("compare.py: %s has no states.json - run shoot.sh into it first\n"
                             % directory)
            raise SystemExit(2)
    with open(os.path.join(before_dir, "states.json"), encoding="utf-8") as fh:
        before = json.load(fh)
    with open(os.path.join(after_dir, "states.json"), encoding="utf-8") as fh:
        after = json.load(fh)

    report = {
        "before": {"dir": os.path.abspath(before_dir), "source": before.get("source")},
        "after": {"dir": os.path.abspath(after_dir), "source": after.get("source")},
        "schema": before.get("schema"),
        "states": {},
        "sameStateSet": before.get("stateOrder") == after.get("stateOrder"),
        "sameElementSet": before.get("elementSet") == after.get("elementSet"),
        "changedFieldCount": 0,
        "movedStateCount": 0,
        "changedPixelTotal": 0,
    }

    source_diffs = []
    for key in sorted(set((before.get("source") or {})) | set((after.get("source") or {}))):
        a = (before.get("source") or {}).get(key)
        b = (after.get("source") or {}).get(key)
        if a != b and ("source", key) not in NON_VISUAL:
            source_diffs.append({"field": "source." + key, "before": a, "after": b})
    report["sourceDiffs"] = source_diffs

    names = []
    for name in list(before.get("states") or {}) + list(after.get("states") or {}):
        if name not in names:
            names.append(name)
    order = {n: (s or {}).get("order", 99) for n, s in
             list((before.get("states") or {}).items()) + list((after.get("states") or {}).items())}
    names.sort(key=lambda n: order.get(n, 99))

    for name in names:
        sb = (before.get("states") or {}).get(name)
        sa = (after.get("states") or {}).get(name)
        entry = {"in": {"before": sb is not None, "after": sa is not None}, "fields": [], "pixels": None}
        if sb and sa:
            fa, fb = flatten(sb), flatten(sa)
            for key in sorted(set(fa) | set(fb)):
                va, vb = fa.get(key), fb.get(key)
                if va != vb:
                    entry["fields"].append({"field": key, "before": va, "after": vb})
            entry["fields"] = [f for f in entry["fields"] if f["field"] != "note"]
            png_a = os.path.join(before_dir, sb.get("png") or "")
            png_b = os.path.join(after_dir, sa.get("png") or "")
            if os.path.exists(png_a) and os.path.exists(png_b):
                try:
                    entry["pixels"] = png_diff(png_a, png_b)
                except Exception as err:  # noqa: BLE001 - a broken PNG must not stop the report
                    entry["pixels"] = {"error": str(err)}
                if entry["pixels"].get("changed"):
                    report["changedPixelTotal"] += entry["pixels"]["changed"]
        report["states"][name] = entry
        report["changedFieldCount"] += len(entry["fields"])
        if entry["fields"] or (entry["pixels"] or {}).get("changed"):
            report["movedStateCount"] += 1

    if verbose:
        print_report(report)
    return report


def print_report(report):
    b = report["before"]["source"] or {}
    a = report["after"]["source"] or {}
    print("dz-ui-harness compare")
    print("  before: %s %s  (%s bytes, sha %s)" % (b.get("mode"), (b.get("commit") or "")[:12],
                                                   b.get("sourceBytes"), (b.get("sourceSha256") or "")[:12]))
    print("  after:  %s %s  (%s bytes, sha %s)" % (a.get("mode"), (a.get("commit") or "")[:12],
                                                   a.get("sourceBytes"), (a.get("sourceSha256") or "")[:12]))
    print("  states: %d before, %d after%s" % (
        len(report["states"]) and sum(1 for s in report["states"].values() if s["in"]["before"]),
        sum(1 for s in report["states"].values() if s["in"]["after"]),
        "" if report["sameStateSet"] and report["sameElementSet"] else
        "  (WARNING: state or element set differs between runs)"))
    if report["sourceDiffs"]:
        print("  source differs in: %s" % ", ".join(d["field"] for d in report["sourceDiffs"]))
    print()
    if not report["movedStateCount"]:
        print("  no differences: geometry, styles, text and pixels are identical")
        return
    for name, entry in report["states"].items():
        if not entry["fields"] and not (entry["pixels"] or {}).get("changed"):
            continue
        print("  %s" % name)
        if entry["in"]["before"] and entry["in"]["after"] is False:
            print("    missing from the after run")
            continue
        if entry["in"]["after"] and entry["in"]["before"] is False:
            print("    new in the after run")
            continue
        pixels = entry["pixels"] or {}
        if pixels.get("changed"):
            print("    pixels: %d of %d differ (%.3f%%), max channel delta %d, bbox %s"
                  % (pixels["changed"], pixels["total"], pixels["percent"],
                     pixels["maxChannelDelta"], pixels["bbox"]))
        for item in entry["fields"]:
            print("    %-46s %s -> %s" % (item["field"], json.dumps(item["before"]),
                                          json.dumps(item["after"])))
        print()
    print("  %d field(s) changed across %d state(s); %d pixel(s) differ in total"
          % (report["changedFieldCount"], report["movedStateCount"], report["changedPixelTotal"]))


def main(argv):
    args = [a for a in argv[1:] if not a.startswith("-")]
    if len(args) != 2:
        sys.stderr.write("usage: compare.py <before-out-dir> <after-out-dir>\n")
        return 2
    report = compare(args[0], args[1])
    with open(os.path.join(args[1], "compare.json"), "w", encoding="utf-8") as fh:
        json.dump(report, fh, indent=1, sort_keys=True)
        fh.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
