"""The wide sweep: one edit per remaining invariant, all applied to one page.

Every named probe must notice its own edit, and a control set must stay green -
which is what proves the page is still alive and the failures are the edits, not
a crash. Used by selftest.py; never by the gate itself.
"""

SWEEP_TARGETS = [
    # D10's second half: one wrap rule too wide and every ellipsis is gone.
    ("A13", "  .sub{font-size:10.5px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}",
     "  .sub{font-size:10.5px;color:var(--muted);white-space:normal}"),
    # C8: hide the icon hole at the click instead of at the landing.
    ("B108", "  .note{line-height:1.35}", "  .note{line-height:1.35;white-space:nowrap}"),
    ("C8", "  aboutClosing = true;", "  aboutClosing = true;\n  postAboutIcon();"),
    ("A2", "  body{font:13px -apple-system,", "  body{font:13.5px -apple-system,"),
    ("A4", "  .head{display:flex;align-items:center;gap:6px;min-height:40px;position:relative}",
     "  .head{display:flex;align-items:center;gap:7px;min-height:40px;position:relative}"),
    ("A5", "  .mark{height:28px;min-width:28px;padding:0 4px;",
     "  .mark{height:26px;min-width:26px;padding:0 4px;"),
    ("A6", "  .tabs{display:flex;gap:1px;padding:2px;border-radius:7px;background:var(--fill)}",
     "  .tabs{display:flex;gap:2px;padding:2px;border-radius:7px;background:var(--fill)}"),
    ("A14", "line.append(document.createTextNode('No apps owned / '));",
     "line.append(document.createTextNode('No apps held / '));"),
    ("A8", "  .small{height:23px;", "  .small{height:22px;"),
    ("A9", "  input,select{height:25px;padding:0 7px;", "  input,select{height:26px;padding:0 7px;"),
    # A7 gets its own target: the quit colour lives on the line the K12 fix extends.
    ("A7", "border-radius:6px;background:transparent;color:#ff453a}",
     "border-radius:6px;background:transparent;color:#ff453b}"),
    ("B2", "    name.style.transition = 'transform .24s cubic-bezier(.16,1,.3,1)';",
     "    name.style.transition = 'transform .3s cubic-bezier(.16,1,.3,1)';"),
    ("B3", "        node.style.opacity = '1';", "        node.style.opacity = '0.4';"),
    ("B5", "  node.style.transform = 'translate(' + (from.left - laid.left) + 'px,' + (from.top - laid.top)"
     "\n    + 'px) scale(' + (from.height / laid.height) + ')';",
     "  node.style.transform = 'none';"),
    ("B6", "switchTab('agents');\nrefresh(true);",
     "let __beat = 0;\n"
     "setInterval(() => { document.querySelector('.app').style.paddingBottom ="
     " (++__beat % 2 ? '6px' : '7px'); postHeight(); }, 120);\n"
     "switchTab('agents');\nrefresh(true);"),
    ("C2", "  window.webkit.messageHandlers.dzHeight.postMessage(h);",
     "  window.webkit.messageHandlers.dzHeight.postMessage(h);\n"
     "  window.webkit.messageHandlers.dzHeight.postMessage(h);"),
    ("C3", "  if (s.ax && s.scr) { sendPermRect(false); return; }",
     "  if (s.ax && s.scr) { sendPermRect(true, {left:0, top:0, width:1, height:1}); return; }"),
    ("C4", "postMessage({show:true, x:rect.left, y:rect.top, width:rect.width, height:rect.height});",
     "postMessage({show:true, x:0, y:rect.top, width:rect.width, height:rect.height});"),
    ("C5", "postMessage({show:true, x:r.left, y:r.top, width:r.width, height:r.height});",
     "postMessage({show:true, x:r.left, y:r.top, width:0, height:r.height});"),
    ("C6", "  window.webkit.messageHandlers.dzAboutIcon.postMessage({show:true, x:r.left, y:r.top,",
     "  window.webkit.messageHandlers.dzAboutIcon.postMessage({show:true, x:'left', y:r.top,"),
    ("C7", "  return Math.ceil(app ? app.getBoundingClientRect().height : 0);",
     "  return Math.ceil(app ? app.getBoundingClientRect().height : 0) + 5;"),
    ("D2", "  .row.confirming .glyph,.row.confirming .copy{opacity:.45}",
     "  .row.confirming .glyph,.row.confirming .copy{opacity:.6}"),
    ("D5", "      if (editor && editor.host && editor.host.id === h.id) { P.append(hostEditor(h)); continue; }",
     "      if (editor && editor.host && editor.host.id === h.id) { P.prepend(hostEditor(h)); continue; }"),
    ("D6", "const apply = button('Apply','small primary', async () => { await applySettings(); });",
     "const apply = button('Apply','small', async () => { await applySettings(); });"),
    ("D7", "    row.setAttribute('aria-checked', selected ? 'true' : 'false');",
     "    row.setAttribute('aria-checked', 'true');"),
    ("D8", "button('End Background & Allow','small primary'", "button('Allow','small primary'"),
    ("E1", "    d.append(el('span', r.ok ? 'ok' : 'bad', r.ok ? '\\u2713' : '\\u2715'));",
     "    d.append(el('span', 'ok', '\\u2713'));"),
    ("E2", "  for (const button of document.querySelectorAll('.tabs button')) button.disabled = !permsOk;",
     "  for (const button of document.querySelectorAll('.tabs button')) button.disabled = true;"),
    ("E3", "    actions.append(button('Stop','small',()=>postJSON('/api/free', target).then(refresh)));",
     "    actions.append(button('Halt','small',()=>postJSON('/api/free', target).then(refresh)));"),
    ("E4", "         ['Encode rate', Math.round(sess.fps||0) + ' fps'],",
     "         ['Encode', Math.round(sess.fps||0) + ' fps'],"),
    ("E5", "         ['Packet loss', lossPercent(sess)],", "         ['Loss', lossPercent(sess)],"),
    ("E6", "  const port = el('input'); port.type='number'; port.min='1024'; port.max='65535';",
     "  const port = el('input'); port.type='number'; port.min='1025'; port.max='65535';"),
    ("E7", "    audioRow.append(el('div','label','Audio rate'), arange, avalue);",
     "    audioRow.append(el('div','label','Audio'), arange, avalue);"),
    ("E8", "  const gh = el('button','linkish','GitHub');", "  const gh = el('button','linkish','Source');"),
    ("E9", "  const deadline = setTimeout(() => stop.abort(), 4000);",
     "  const deadline = setTimeout(() => stop.abort(), 40000);"),
    ("E10", "switchTab('agents');", "setTimeout(() => { throw new Error('selftest'); }, 5);\nswitchTab('agents');"),
]

# Probes the sweep must leave green: if these pass, the page still works and the
# red lines are the edits rather than a broken document.
SWEEP_CONTROLS = ["A1", "A3", "B1", "B4", "D4", "K12"]
