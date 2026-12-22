"""The stages each case runs, in the page's own world.

A case = one fresh document under one fixture, driven by a list of JS stages.
Each stage returns JSON; the probe prints the stage value and every native bridge
message that arrived during it, so a check can look at both the DOM and the
dzHeight / dzPermRect / dzAboutIcon traffic at a chosen instant.
"""

PRE = r"""
const R = (el) => { if (!el) return null; const r = el.getBoundingClientRect();
  return [r.left, r.top, r.width, r.height].map(v => Math.round(v*10)/10); };
const sty = (el, ps) => { if (!el) return null; const c = getComputedStyle(el); const o = {};
  for (const p of ps) o[p] = c.getPropertyValue(p); return o; };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const waitFor = async (fn, ms) => { const t0 = performance.now();
  while (performance.now() - t0 < (ms || 4000)) { try { if (fn()) return true; } catch (e) {}
    await sleep(25); } return false; };
const textRect = (el) => { if (!el) return null; const rg = document.createRange();
  rg.selectNodeContents(el); const r = rg.getBoundingClientRect();
  return [r.left, r.top, r.width, r.height].map(v => Math.round(v*10)/10); };
const hoverRules = (el) => { if (!el) return []; const out = [];
  for (const sheet of document.styleSheets) { let rules; try { rules = sheet.cssRules; } catch (e) { continue; }
    for (const r of rules) { const sel = r.selectorText || ''; if (sel.indexOf('hover') < 0) continue;
      for (const part of sel.split(',')) { const p = part.trim(); if (!p) continue;
        const stripped = p.replace(/:hover/g, '');
        try { if (el.matches(stripped)) out.push([p, (r.style.cssText || '').slice(0, 60)]); } catch (e) {} } } }
  return out; };
const countHover = () => { let n = 0;
  for (const sheet of document.styleSheets) { let rules; try { rules = sheet.cssRules; } catch (e) { continue; }
    for (const r of rules) if ((r.selectorText || '').indexOf('hover') >= 0) n++; } return n; };
const tokens = () => { const s = getComputedStyle(document.documentElement); const o = {};
  for (const k of ['--hairline','--muted','--fill','--fill-strong','--field']) o[k] = s.getPropertyValue(k).trim();
  return o; };
const freeze = (ms) => { let n = 0; for (const a of document.getAnimations()) {
  try { a.pause(); a.currentTime = ms; n++; } catch (e) {} } return n; };
const holdShortTimers = () => { const real = window.setTimeout; window.__realST = real;
  window.setTimeout = function (fn, ms) { const rest = [].slice.call(arguments, 2);
    if (typeof ms === 'number' && ms <= 400) return 0;
    return real.apply(window, [fn, ms].concat(rest)); }; };
const dbg = () => ({ bodyClass: document.body.className,
  panels: ['perms','panel-main'].map(n => [document.getElementById(n).hidden,
    document.getElementById(n).childElementCount]),
  tabs: document.querySelectorAll('.tabs').length,
  errors: (window.__PROBE_ERRORS || []).slice(0, 6) });
"""


def js(body):
    return PRE + body


def stages():
    return CASES


# --------------------------------------------------------------------------
CASES = []


def case(name, fixture, stages_list, queue=None, size=(380, 700), note=""):
    CASES.append({"name": name, "fixture": fixture, "stages": stages_list,
                  "queue": queue or [], "size": size, "note": note})


# 1. ---------- the shell, a lease row, tokens, hover rules, idle traffic -----
case("shell", "02-one-app-lease", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .row').length === 1);
const row = document.querySelector('#panel-main .row');
const name = document.querySelector('#panel-main .title .app');
const glyph = row ? row.querySelector('.glyph') : null;
const token = row ? row.querySelector('.title .copyable') : null;
return JSON.stringify({
  rows: document.querySelectorAll('#panel-main .row').length,
  rowRect: R(row), rowStyle: sty(row, ['padding','gap','display','align-items','min-width']),
  nameRect: R(name),
  nameStyle: sty(name, ['padding','width','box-sizing','height','font-size','white-space','overflow','text-overflow','display']),
  glyphRect: R(glyph), glyphStyle: sty(glyph, ['width','height','border-radius','background-color']),
  tokenText: token ? token.textContent : null,
  appRect: R(document.querySelector('.app')),
  appStyle: sty(document.querySelector('.app'), ['padding','width','box-sizing']),
  bodyStyle: sty(document.body, ['font-family','font-size','color','cursor','user-select','-webkit-user-select']),
  tokens: tokens(),
  colorMix: CSS.supports('color', 'color-mix(in srgb, black, white)'),
  headRect: R(document.querySelector('.head')),
  headStyle: sty(document.querySelector('.head'), ['display','align-items','gap','min-height','position']),
  markRect: R(document.getElementById('about')),
  markStyle: sty(document.getElementById('about'), ['height','min-width','padding','font-family','font-size','font-weight','line-height','letter-spacing','margin-right','border-radius','background-color','color']),
  actionsStyle: sty(document.getElementById('actions'), ['display','align-items','gap','transition','opacity']),
  actionStyle: sty(document.querySelectorAll('#actions button')[1], ['height','padding','font-size','border-radius','background-color','color']),
  headButtons: Array.from(document.querySelectorAll('#actions button')).map(b => [b.textContent, b.className, b.disabled]),
  structure: { tabs: document.querySelectorAll('.tabs').length,
    tabButtons: document.querySelectorAll('.tabs [data-tab]').length,
    oldPanels: ['panel-agents','panel-remote','panel-settings'].filter(id => !!document.getElementById(id)),
    panelMain: document.querySelectorAll('#panel-main').length,
    sections: document.querySelectorAll('section.panel').length },
  quitStyle: sty(document.getElementById('quit'), ['height','padding','font-size','border-radius','background-color','color','transition']),
  stopStyle: sty(row ? row.querySelector('button') : null, ['height','padding','border-radius','font-size','font-weight','background-color','color']),
  dbg: dbg()
});"""),
    js(r"""
const cp = document.querySelector('#panel-main .copyable');
const before = R(cp);
const cpStyle = sty(cp, ['transition']);
cp.click();
const shown = await waitFor(() => cp.querySelector('.overlay'), 2000);
const after = { cls: cp.className, overlay: !!cp.querySelector('.overlay'),
  overlayText: cp.querySelector('.overlay') ? cp.querySelector('.overlay').textContent : null,
  textVis: cp.querySelector('.text') ? getComputedStyle(cp.querySelector('.text')).visibility : null,
  rect: R(cp), sameWidth: before && R(cp) ? Math.abs(before[2] - R(cp)[2]) < 0.6 : null };
const gone = await waitFor(() => !cp.querySelector('.overlay'), 3000);
return JSON.stringify({ shown: shown, after: after, cpStyle: cpStyle,
  reset: { cls: cp.className, overlay: !!cp.querySelector('.overlay') } });"""),
    js(r"""
const action = document.querySelectorAll('#actions button')[1];
const quit = document.getElementById('quit');
const mark = document.getElementById('about');
const display = document.querySelector('.display');
const copyable = document.querySelector('.copyable');
const linkish = document.querySelector('.linkish');
const rules = { actions: hoverRules(action), quit: hoverRules(quit), mark: hoverRules(mark),
  display: hoverRules(display), copyable: hoverRules(copyable), linkish: hoverRules(linkish) };
const hoverRuleCount = countHover();
const before = (window.__PROBE_ERR || []).length;
await sleep(1200);
return JSON.stringify({ rules: rules, hoverRuleCount: hoverRuleCount, idleMs: 1200,
  idleChanges: document.querySelectorAll('#panel-main .row').length });"""),
], note="shell + lease row + copy + hover rules + 1.2 s of idle")

# 2. ---------- permissions lost then regained -------------------------------
case("perms", "00-no-permissions", [
    js(r"""
await waitFor(() => document.querySelector('#perms .perm'), 5000);
const perm = document.querySelector('#perms .perm');
const img = document.querySelector('#perms .perm img');
const wrap = img ? img.parentElement : null;
return JSON.stringify({
  appRect: R(document.querySelector('.app')),
  permRect: R(perm), permStyle: sty(perm, ['display','align-items','justify-content','gap','padding']),
  imgRect: R(img), wrapRect: R(wrap), wrapStyle: sty(wrap, ['display','height','padding','line-height']),
  imgStyle: sty(img, ['width','height','border-radius','display','vertical-align']),
  rowText: Array.from(document.querySelectorAll('.perm-row')).map(r => r.textContent),
  marks: Array.from(document.querySelectorAll('.perm-row .ok, .perm-row .bad')).map(e => [e.className, e.textContent]),
  buttons: Array.from(document.querySelectorAll('#perms button')).map(b => [b.textContent, b.className, b.disabled]),
  actionsDisabled: Array.from(document.querySelectorAll('#actions button')).map(b => b.disabled),
  panelMainHidden: document.getElementById('panel-main').hidden,
  panelMainChildren: document.getElementById('panel-main').childElementCount,
  headRect: R(document.querySelector('.head')),
  permsBox: { tag: document.getElementById('perms').tagName,
    cls: document.getElementById('perms').className,
    style: sty(document.getElementById('perms'), ['margin-top','margin-bottom','padding-bottom','display']),
    rect: R(document.getElementById('perms')) },
  mainPanelBox: { cls: document.getElementById('panel-main').className,
    style: sty(document.getElementById('panel-main'), ['margin-top','padding-bottom']),
    rect: R(document.getElementById('panel-main')) },
  appContent: (() => { const app = document.querySelector('.app');
    const cs = getComputedStyle(app); const ar = app.getBoundingClientRect();
    return { x: Math.round((ar.left + parseFloat(cs.paddingLeft)) * 10) / 10,
      width: Math.round((ar.width - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight)) * 10) / 10 }; })(),
  dbg: dbg()
});"""),
    js(r"""
await fetch('/api/promote', { method: 'POST' });
await refresh(true);
const asked = await waitFor(() => !document.getElementById('panel-main').hidden, 3000);
await sleep(150);
const P = document.getElementById('panel-main');
return JSON.stringify({
  panelHidden: P.hidden, panelChildren: P.childElementCount,
  panelRows: P.querySelectorAll('.row').length,
  panelText: (P.textContent || '').slice(0, 48),
  permsChildren: document.getElementById('perms').childElementCount,
  actionsDisabled: Array.from(document.querySelectorAll('#actions button')).map(b => b.disabled),
  appRect: R(document.querySelector('.app')),
  madeVisibleWithin3s: asked, dbg: dbg()
});"""),
], queue=["02-one-app-lease"], note="no permissions, then a permitted push with one lease")

# 3. ---------- about: open, then a close frozen just before it lands --------
case("about", "02-one-app-lease", [
    js(r"""
await waitFor(() => document.querySelector('#panel-main .row'), 5000);
const before = { mark: R(document.getElementById('about')), text: textRect(document.getElementById('about')),
  appRect: R(document.querySelector('.app')), headRect: R(document.querySelector('.head')) };
document.getElementById('about').click();
const icon = document.querySelector('#about-inline .about-icon');
const nameNow = document.getElementById('about-name');
const sync = { iconTransition: icon ? icon.style.transition : null,
  iconOpacity: icon ? icon.style.opacity : null,
  nameTransform: nameNow ? nameNow.style.transform : null,
  nameTransition: nameNow ? nameNow.style.transition : null,
  inlineHidden: document.getElementById('about-inline').hidden,
  bodyClass: document.body.className };
await sleep(600);
const row = document.querySelector('#about-inline .about-row');
const icon2 = document.getElementById('about-icon');
const name2 = document.getElementById('about-name');
const meta = document.getElementById('about-meta');
return JSON.stringify({ before: before, sync: sync, after: {
  bodyClass: document.body.className,
  rowRect: R(row), rowCentre: row ? Math.round((row.getBoundingClientRect().top + row.getBoundingClientRect().height / 2) * 10) / 10 : null,
  headRect: R(document.querySelector('.head')),
  headCentre: (() => { const h = document.querySelector('.head').getBoundingClientRect();
    return Math.round((h.top + h.height / 2) * 10) / 10; })(),
  iconRect: R(icon2), iconStyle: sty(icon2, ['width','height','border-radius','background-color']),
  nameRect: R(name2), nameText: name2 ? name2.textContent : null,
  nameStyle: sty(name2, ['font-family','font-size','font-weight','letter-spacing','line-height']),
  metaText: meta ? meta.textContent : null,
  metaStyle: sty(meta, ['font-size','color','display','gap']),
  link: sty(document.querySelector('#about-inline .linkish'), ['height','padding','font-size','color','border-bottom-width','border-radius','background-color']),
  chrome: { actions: sty(document.getElementById('actions'), ['display','opacity']),
    quit: sty(document.getElementById('quit'), ['display','opacity']),
    panel: sty(document.getElementById('panel-main'), ['display','opacity']) },
  markHTML: document.getElementById('about').innerHTML.slice(0, 40),
  appRect: R(document.querySelector('.app'))
}, dbg: dbg() });"""),
    js(r"""
holdShortTimers();
const mark = document.getElementById('about');
const name = document.getElementById('about-name');
mark.click();
for (let i = 0; i < 4; i++) await new Promise(r => requestAnimationFrame(r));
freeze(238);
for (let i = 0; i < 2; i++) await new Promise(r => requestAnimationFrame(r));
freeze(238);
const end = R(name);
const endText = textRect(name);
const laidBefore = { rect: null };
const trans = name ? name.style.transition : null;
const saved = mark.innerHTML;
mark.innerHTML = 'dz';
const target = textRect(mark);
mark.innerHTML = saved;
return JSON.stringify({ end: end, endText: endText, target: target, nameTransition: trans,
  bodyClass: document.body.className,
  inlineHidden: document.getElementById('about-inline').hidden,
  actionsStyle: sty(document.getElementById('actions'), ['opacity','display','transition']),
  quitStyle: sty(document.getElementById('quit'), ['opacity','display']),
  frozen: document.getAnimations().length, dbg: dbg() });"""),
], note="about opens; a close frozen at 238 of 240 ms")

# 4. ---------- about: a normal close, and a rapid close->open ----------------
case("about-rapid", "02-one-app-lease", [
    js(r"""
await waitFor(() => document.querySelector('#panel-main .row'), 5000);
document.getElementById('about').click();
await sleep(600);
const openMark = R(document.getElementById('about-name'));
return JSON.stringify({ opened: openMark, bodyClass: document.body.className,
  inlineHidden: document.getElementById('about-inline').hidden });"""),
    js(r"""
const mark = document.getElementById('about');
mark.click();
await sleep(70);
mark.click();
await sleep(700);
const name = document.getElementById('about-name');
return JSON.stringify({
  bodyClass: document.body.className,
  inlineHidden: document.getElementById('about-inline').hidden,
  nameRect: R(name), nameText: name ? name.textContent : null,
  markHTML: mark.innerHTML.slice(0, 48), markLabel: mark.getAttribute('aria-label'),
  appRect: R(document.querySelector('.app')),
  aboutText: (document.getElementById('about-inline').textContent || '').slice(0, 40),
  dbg: dbg() });"""),
], note="close and reopen inside 250 ms")

# 5. ---------- about while the permission card is showing -------------------
case("about-noperms", "00-no-permissions", [
    js(r"""
await waitFor(() => document.querySelector('#perms .perm'), 5000);
document.getElementById('about').click();
await sleep(600);
const row = document.querySelector('#about-inline .about-row');
const head = document.querySelector('.head');
const rr = row ? row.getBoundingClientRect() : null;
const hr = head.getBoundingClientRect();
return JSON.stringify({
  rowRect: R(row),
  rowCentre: rr ? Math.round((rr.top + rr.height / 2) * 10) / 10 : null,
  headCentre: Math.round((hr.top + hr.height / 2) * 10) / 10,
  permDisplay: document.querySelector('.perm') ? getComputedStyle(document.querySelector('.perm')).display : 'gone',
  permsDisplay: getComputedStyle(document.getElementById('perms')).display,
  permRect: R(document.querySelector('.perm')),
  permOnScreen: (() => { const p = document.querySelector('.perm');
    if (!p) return false; const r = p.getBoundingClientRect();
    return r.width > 0 && r.height > 0 && p.offsetParent !== null; })(),
  permsChildren: document.getElementById('perms').childElementCount,
  permText: (document.getElementById('perms').textContent || '').slice(0, 32),
  iconRect: R(document.querySelector('#about-inline .about-icon')),
  appRect: R(document.querySelector('.app')),
  bodyClass: document.body.className, dbg: dbg() });"""),
], note="about over the permission card")

# 6. ---------- settings on a client --------------------------------------
case("settings-client", "11-settings-client", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .field').length >= 6, 5000);
const fields = Array.from(document.querySelectorAll('#panel-main .field'));
const parity = fields.find(f => (f.querySelector('.label') || {}).textContent === 'Parity');
const sub = parity ? parity.querySelector('.sub') : null;
const bitrate = fields.find(f => (f.querySelector('.label') || {}).textContent === 'Bitrate');
const number = bitrate ? bitrate.querySelector('input[type=number]') : null;
const range = bitrate ? bitrate.querySelector('input[type=range]') : null;
let typed = null;
if (number && range) {
  number.value = '50'; number.dispatchEvent(new Event('input'));
  await sleep(60);
  typed = { typed: 50, rangeValue: range.value, rangeMax: range.max, numberValue: number.value };
  number.value = String(range.getAttribute('data-orig') || 8);
  number.dispatchEvent(new Event('input'));
  await sleep(30);
}
return JSON.stringify({
  fieldCount: fields.length,
  labels: fields.map(f => (f.querySelector('.label') || {}).textContent),
  fieldStyle: sty(fields[0], ['display','grid-template-columns','gap','padding']),
  parity: parity ? { label: parity.querySelector('.label').textContent,
    subText: sub.textContent, subRect: R(sub), clientWidth: sub.clientWidth, scrollWidth: sub.scrollWidth,
    subStyle: sty(sub, ['font-size','white-space','overflow','text-overflow','display','line-height','visibility','opacity']),
    subVisible: sub ? (sub.offsetParent !== null && sub.getBoundingClientRect().width > 0
      && sub.getBoundingClientRect().height > 0 && getComputedStyle(sub).visibility === 'visible') : false,
    fieldStyle: sty(parity, ['grid-template-columns','gap']), value: parity.querySelector('.value').textContent } : null,
  resolution: (() => { const f = fields.find(x => (x.querySelector('.label') || {}).textContent === 'Resolution');
    return f ? { value: f.querySelector('.value').textContent,
      min: f.querySelector('input').min, max: f.querySelector('input').max,
      step: f.querySelector('input').step, rangeValue: f.querySelector('input').value } : null; })(),
  audio: (() => { const f = fields.find(x => (x.querySelector('.label') || {}).textContent === 'Audio rate');
    return f ? f.querySelector('.value').textContent : null; })(),
  typed: typed,
  inputStyle: sty(document.querySelector('#panel-main input[type=number]'), ['height','padding','border-radius','border-width','font-size','text-align']),
  dbg: dbg() });"""),
    js(r"""
const applyBtn = () => Array.from(document.querySelectorAll('#panel-main button')).find(b => ['Apply','Applying','Applied','Failed'].indexOf(b.textContent) >= 0);
const b = applyBtn();
b.click();
const at0 = { text: b.textContent, disabled: b.disabled, cls: b.className };
await sleep(500);
const panel = document.getElementById('panel-main');
const at500 = { panelText: (panel.textContent || '').replace(/\s+/g, ' ').slice(0, 120),
  buttonTexts: Array.from(panel.querySelectorAll('button')).map(x => x.textContent) };
await sleep(2600);
const b2 = applyBtn();
return JSON.stringify({ at0: at0, at500: at500,
  settled: b2 ? { text: b2.textContent, disabled: b2.disabled, cls: b2.className } : 'no button',
  requests: null, dbg: dbg() });"""),
], note="remoting client: six settings rows, parity line, typed range, Apply")

# 7. ---------- settings with no session -----------------------------------
case("settings-idle", "10-settings-idle", [
    js(r"""
await waitFor(() => Array.from(document.querySelectorAll('#actions button')).map(b => b.textContent).join('/') === 'This Mac/Computer/Add Host', 5000);
const panel = document.getElementById('panel-main');
const fields = Array.from(panel.querySelectorAll('.field'));
return JSON.stringify({
  fieldCount: fields.length,
  labels: fields.map(f => (f.querySelector('.label') || {}).textContent),
  inputCount: panel.querySelectorAll('input').length,
  panelChildren: panel.childElementCount,
  panelText: (panel.textContent || '').slice(0, 80),
  buttons: Array.from(document.querySelectorAll('#actions button')).map(b => [b.textContent, b.className, b.disabled]),
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
], note="idle with no session: no settings rows at all")

# 8. ---------- remote: tabs, delete confirm, editor ----------------------
case("remote-idle", "07-remote-idle-hosts", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .row').length === 2, 4000);
const panel = document.getElementById('panel-main');
return JSON.stringify({
  rows: Array.from(panel.querySelectorAll('.row')).map(r => r.textContent.slice(0, 24)),
  actionsRow: sty(document.getElementById('actions'), ['display','align-items','gap']),
  headButtons: Array.from(document.querySelectorAll('#actions button')).map(b => [b.textContent, b.className, b.disabled]),
  buttons: Array.from(document.querySelectorAll('#actions button')).map(b => [b.textContent, b.className, b.disabled]),
  rowButtons: Array.from(panel.querySelectorAll('.row')).map(r => Array.from(r.querySelectorAll('button')).map(b => b.textContent)),
  smallBtn: sty(panel.querySelector('.row button:nth-child(3)'), ['height','padding','font-size','border-radius','background-color','color']),
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
    js(r"""
const del = document.querySelectorAll('#panel-main .row')[0].querySelectorAll('button')[1];
del.click();
await sleep(80);
const rows = Array.from(document.querySelectorAll('#panel-main .row'));
const row = rows.find(r => r.classList.contains('confirming'));
const btns = row ? Array.from(row.querySelectorAll('button')) : [];
return JSON.stringify({
  confirming: rows.filter(r => r.classList.contains('confirming')).length,
  rowClasses: rows.map(r => r.className),
  buttons: btns.map(b => [b.textContent, b.className, b.disabled,
    sty(b, ['background-color','color'])]),
  glyphOpacity: row ? getComputedStyle(row.querySelector('.glyph')).opacity : null,
  copyOpacity: row ? getComputedStyle(row.querySelector('.copy')).opacity : null,
  dbg: dbg() });"""),
    js(r"""
const cancel = Array.from(document.querySelectorAll('#panel-main .row button')).find(b => b.textContent === 'Cancel');
if (cancel) cancel.click();
await sleep(80);
const addHost = Array.from(document.querySelectorAll('#actions button')).find(b => b.textContent === 'Add Host');
const midEditor = () => { const e = document.querySelector('#panel-main .editor');
  return e ? { padding: sty(e, ['padding']).padding, isLast: e === e.parentElement.lastElementChild,
    index: Array.from(e.parentElement.children).indexOf(e), total: e.parentElement.childElementCount,
    rect: R(e), buttons: Array.from(e.querySelectorAll('button')).map(b => [b.textContent, b.disabled]) } : null; };
// mid-list: edit the first saved host through the row's ...
const dots = document.querySelectorAll('#panel-main .row')[0].querySelectorAll('button')[0];
dots.click();
await sleep(80);
const mid = midEditor();
const inputs = mid ? Array.from(document.querySelectorAll('#panel-main .editor input')) : [];
if (inputs.length) { inputs[0].dispatchEvent(new Event('input')); }
const saveStates = inputs.length ? Array.from(document.querySelectorAll('#panel-main .editor button')).map(b => [b.textContent, b.disabled]) : null;
const c2 = Array.from(document.querySelectorAll('#panel-main .editor button')).find(b => b.textContent === 'Cancel');
if (c2) c2.click();
await sleep(80);
const a2 = Array.from(document.querySelectorAll('#actions button')).find(b => b.textContent === 'Add Host');
a2.click();
await sleep(80);
const last = midEditor();
const ins = last ? Array.from(document.querySelectorAll('#panel-main .editor input')) : [];
let validation = null;
if (ins.length === 2) {
  ins[0].value = 'Home'; ins[0].dispatchEvent(new Event('input'));
  const one = Array.from(document.querySelectorAll('#panel-main .editor button')).map(b => [b.textContent, b.disabled]);
  ins[1].value = '100.64.0.11'; ins[1].dispatchEvent(new Event('input'));
  const two = Array.from(document.querySelectorAll('#panel-main .editor button')).map(b => [b.textContent, b.disabled]);
  validation = { one: one, two: two };
}
return JSON.stringify({ mid: mid, last: last, saveStates: saveStates, validation: validation,
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
], note="remote idle: saved hosts, delete confirm, editor in both positions")

# 9. ---------- remote hosting -------------------------------------------
case("hosting", "08-hosting", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .stat').length === 4, 4000);
const stats = Array.from(document.querySelectorAll('#panel-main .stat'));
return JSON.stringify({
  buttons: Array.from(document.querySelectorAll('#actions button')).map(b => [b.textContent, b.className, b.disabled]),
  stats: stats.map(s => [s.querySelector('.k').textContent, s.querySelector('.v').textContent, s.querySelector('.v').id,
    R(s.querySelector('.v'))[0]]),
  statStyle: sty(stats[0], ['display','grid-template-columns','gap','font-size','padding']),
  displays: Array.from(document.querySelectorAll('.displays .display')).map(d => [d.getAttribute('role'),
    d.getAttribute('aria-checked'), (d.querySelector('.title') || {}).textContent, (d.querySelector('.sub') || {}).textContent,
    getComputedStyle(d.querySelector('.check')).opacity]),
  displaySubStyle: sty(document.querySelector('.displays .display .sub'), ['white-space','overflow','text-overflow','display']),
  displayGroup: (() => { const g = document.querySelector('.displays');
    return g ? { role: g.getAttribute('role'), label: g.getAttribute('aria-label'),
      border: sty(g, ['border-top-width','border-top-color','border-radius','overflow','display']).border } : null; })(),
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
], note="hosting: Stop Sharing in the head, the display picker, four stat rows")

# 10. ---------- remote: connected as a client ----------------------------
case("remoting", "09-remoting", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .stat').length === 4, 4000);
const card = document.querySelector('#panel-main .card.live');
const stats = Array.from(document.querySelectorAll('#panel-main .stat'));
const rows = Array.from(document.querySelectorAll('#panel-main .row'));
return JSON.stringify({
  buttons: Array.from(document.querySelectorAll('#actions button')).map(b => [b.textContent, b.className, b.disabled]),
  card: card ? { cls: card.className, text: card.textContent,
    title: (card.querySelector('.title') || {}).textContent,
    sub: (card.querySelector('.sub') || {}).textContent,
    style: sty(card, ['display','align-items','gap','background-color','padding','border-radius']) } : null,
  stats: stats.map(s => [s.querySelector('.k').textContent, s.querySelector('.v').textContent, s.querySelector('.v').id]),
  rowCount: rows.length,
  viewing: rows.filter(r => ((r.querySelector('.sub') || {}).textContent || '').startsWith('Viewing')).map(r => ({
    text: (r.textContent || '').slice(0, 80),
    name: (r.querySelector('.name') || {}).textContent || null,
    sub: (r.querySelector('.sub') || {}).textContent || null,
    buttons: r.querySelectorAll('button').length,
    role: r.getAttribute('role') })),
  displays: document.querySelectorAll('#panel-main .displays .display').length,
  fieldCount: document.querySelectorAll('#panel-main .field').length,
  fieldLabels: Array.from(document.querySelectorAll('#panel-main .field .label')).map(l => l.textContent),
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
], note="remoting client: identity card, Stop Remote in the head, Viewing row, four stats, six fields")

# 10b. ---------- remoting with a single host display: no Viewing row -----
def _remoting_single():
    import probes
    state = probes.fx("09-remoting")
    host = state["session"]["hostState"]
    host["displays"] = [d for d in host["displays"] if d.get("id") == host.get("displayID")]
    return state


case("remoting-single", _remoting_single, [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .stat').length === 4, 4000);
const panel = document.getElementById('panel-main');
const rows = Array.from(panel.querySelectorAll('.row'));
return JSON.stringify({
  rowCount: rows.length,
  viewing: rows.filter(r => ((r.querySelector('.sub') || {}).textContent || '').startsWith('Viewing')).map(r => ({
    text: (r.textContent || '').slice(0, 80),
    name: (r.querySelector('.name') || {}).textContent || null,
    sub: (r.querySelector('.sub') || {}).textContent || null,
    buttons: r.querySelectorAll('button').length })),
  displays: document.querySelectorAll('#panel-main .displays .display').length,
  fieldCount: document.querySelectorAll('#panel-main .field').length,
  fieldLabels: Array.from(document.querySelectorAll('#panel-main .field .label')).map(l => l.textContent),
  statCount: panel.querySelectorAll('.stat').length,
  card: !!panel.querySelector('.card.live'),
  dbg: dbg() });"""),
], note="remoting with a single host display: no Viewing row")

# 11. ---------- a /api/state that never answers -------------------------
case("hang", "02-one-app-lease", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .row').length === 1, 5000);
const before = { html: document.getElementById('panel-main').innerHTML,
  appH: Math.round(document.querySelector('.app').getBoundingClientRect().height * 10) / 10 };
await fetch('/api/hang', { method: 'POST' });
refresh(true);
await sleep(700);
return JSON.stringify({ before: before, inFlight: inFlight,
  sameHTML: document.getElementById('panel-main').innerHTML === before.html,
  appH: Math.round(document.querySelector('.app').getBoundingClientRect().height * 10) / 10 });"""),
    js(r"""
// Well past the page's own 4 s deadline: the invariant is that the deadline
// releases inFlight, not that it does so within a few hundred ms of firing.
await sleep(6200);
return JSON.stringify({ inFlight: inFlight,
  text: (document.getElementById('panel-main').textContent || '').slice(0, 40),
  appH: Math.round(document.querySelector('.app').getBoundingClientRect().height * 10) / 10 });"""),
    js(r"""
await fetch('/api/unhang', { method: 'POST' });
await fetch('/api/promote', { method: 'POST' });
await refresh(true);
const came = await waitFor(() => document.querySelectorAll('#panel-main .row').length === 2, 4000);
return JSON.stringify({ inFlight: inFlight, recoveredWithin4s: came,
  rows: document.querySelectorAll('#panel-main .row').length,
  text: (document.getElementById('panel-main').textContent || '').slice(0, 40),
  appH: Math.round(document.querySelector('.app').getBoundingClientRect().height * 10) / 10,
  error: (window.__PROBE_ERRORS || []).slice(0, 3) });"""),
], queue=["03-two-window-leases"], note="a state request that never answers, then recovery to two leases")

# 12. ---------- signature(): foreground.agent ---------------------------
case("sig-agent", "05-foreground-pending", [
    js(r"""
await waitFor(() => document.querySelector('#panel-main .card .note'), 5000);
const card = document.querySelector('#panel-main .card');
const text = () => (document.querySelector('#panel-main .card') || document.getElementById('panel-main')).textContent;
const before = text();
const buttons = Array.from(card.querySelectorAll('button')).map(b => [b.textContent, b.className, b.disabled]);
await fetch('/api/promote', { method: 'POST' });
await refresh(true);
await sleep(250);
const after = text();
return JSON.stringify({ before: before, after: after, changed: before !== after,
  cardText: card.textContent, buttons: buttons,
  cardRect: R(card) });"""),
], queue=[{"fixture": "05-foreground-pending",
             "over": {"foreground": {"mode": "pending", "requestId": "fg-7f3a",
                                     "agent": "h2", "reason": "h2 wants the real pointer and keyboard",
                                     "app": "This Mac", "requestedAt": 0, "approval": "ask",
                                     "requiresHuman": True, "timeoutMs": 120000}}}],
   note="a push that changes only foreground.agent")

# 13. ---------- signature(): displays[].name / scale -------------------
case("sig-displays", "08-hosting", [
    js(r"""
await waitFor(() => document.querySelectorAll('.displays .display').length === 2, 4000);
const names = () => Array.from(document.querySelectorAll('#panel-main .displays .display .title')).map(t => t.textContent);
const subs = () => Array.from(document.querySelectorAll('#panel-main .displays .display .sub')).map(t => t.textContent);
const before = { names: names(), subs: subs() };
await fetch('/api/promote', { method: 'POST' });
await refresh(true);
await sleep(250);
return JSON.stringify({ before: before, after: { names: names(), subs: subs() } });"""),
], queue=[{"fixture": "08-hosting", "over": {"displays": [
    {"id": 1, "name": "The Renamed Built-in", "width": 1512, "height": 982, "scale": 1, "main": True},
    {"id": 2, "name": "The Renamed Studio", "width": 2560, "height": 1440, "scale": 1, "main": False}]}}],
   note="a push that changes only displays[].name and displays[].scale")

# 14. ---------- a page taller than a clamped window --------------------
case("clamped", "04-long-list-12", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .row').length === 12, 5000);
const app = document.querySelector('.app').getBoundingClientRect();
const de = document.documentElement;
const before = window.scrollY;
window.scrollTo(0, 200);
await sleep(120);
return JSON.stringify({
  appH: Math.round(app.height * 10) / 10,
  innerHeight: window.innerHeight,
  scrollHeight: de.scrollHeight, clientHeight: de.clientHeight,
  htmlOverflow: [getComputedStyle(de).overflowY, getComputedStyle(document.body).overflowY],
  scrolledTo: window.scrollY, before: before,
  rows: document.querySelectorAll('#panel-main .row').length });"""),
], size=(380, 420), note="12 leases in a 420pt window")

# 99. ---------- instrument self-check: is the real bridge wired? ----------
case("bridge", "01-no-leases", [
    js(r"""
await waitFor(() => Array.from(document.querySelectorAll('#actions button')).map(b => b.textContent).join('/') === 'This Mac/Computer/Add Host', 5000);
const handlers = window.webkit && window.webkit.messageHandlers
  ? Object.keys(window.webkit.messageHandlers).join(',') : 'none';
let posted = null;
try {
  window.webkit.messageHandlers.dzHeight.postMessage(Math.ceil(document.querySelector('.app').getBoundingClientRect().height));
  posted = 'posted';
} catch (e) { posted = 'threw ' + e.message; }
await sleep(120);
return JSON.stringify({ handlers: handlers, posted: posted,
  webkit: typeof window.webkit, appH: Math.ceil(document.querySelector('.app').getBoundingClientRect().height),
  lastHeight: (typeof lastHeight === 'undefined') ? 'undef' : lastHeight });"""),
], note="does the real WKWebView bridge reach the probe")

# 15. ---------- two window leases: the row itself ----------------------
case("leases", "03-two-window-leases", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .row').length === 2, 5000);
const rows = Array.from(document.querySelectorAll('#panel-main .row'));
const first = rows[0];
const name = first.querySelector('.title .app');
const glyph = first.querySelector('.glyph');
const token = first.querySelector('.title .copyable');
return JSON.stringify({
  rowCount: rows.length,
  rowRects: rows.map(r => R(r)),
  rowStyle: sty(first, ['padding','gap','display','align-items']),
  isLast: [rows.map(r => r === r.parentElement.lastElementChild)],
  nameRect: R(name),
  nameStyle: sty(name, ['padding','width','box-sizing','height','font-size','white-space','overflow','text-overflow','display']),
  glyphRect: R(glyph), glyphStyle: sty(glyph, ['width','height','border-radius','background-color']),
  tokenText: token ? token.textContent : null,
  tokenRect: R(token),
  subs: rows.map(r => (r.querySelector('.sub') || {}).textContent || null),
  subStyle: sty(first.querySelector('.sub'), ['white-space','overflow','text-overflow','display']),
  actions: rows.map(r => Array.from(r.querySelectorAll('button')).map(b => [b.textContent, b.className])),
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
], note="two window leases")

# 16. ---------- a held foreground grant --------------------------------
case("foreground", "06-foreground-active", [
    js(r"""
await waitFor(() => document.querySelector('#panel-main .card'), 5000);
const card = document.querySelector('#panel-main .card');
// The sentence is whatever element in the card carries it, not a class name:
// a rewrite may rename .sub, and the probe must still see the line.
const sentence = Array.from(card.querySelectorAll('div,span,p'))
  .find(n => !n.querySelector('button') && (n.textContent || '').trim().length > 8);
return JSON.stringify({
  cardText: card.textContent,
  sentenceTag: sentence ? sentence.tagName + '.' + sentence.className : null,
  sentenceStyle: sty(sentence, ['white-space','overflow','text-overflow','display','line-height','font-size']),
  sub: (card.querySelector('.sub') || {}).textContent || card.textContent,
  buttons: Array.from(card.querySelectorAll('button')).map(b => [b.textContent, b.className, b.disabled]),
  cardRect: R(card), cardStyle: sty(card, ['padding','border-radius','background-color','margin-bottom']),
  subStyle: sty(card.querySelector('.sub'), ['white-space','overflow','text-overflow','display']),
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
], note="a held foreground grant")

# 17. ---------- two APP leases: a one-line row ------------------------
def _app_leases():
    import probes
    state = probes.fx("02-one-app-lease")
    twin = dict(state["sessions"][0])
    twin.update({"id": "acq-9x", "pid": 777, "app": "Finder", "token": "F1NDER", "agent": "u4"})
    state["sessions"] = [state["sessions"][0], twin]
    return state


case("app-leases", _app_leases, [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .row').length === 2, 5000);
const rows = Array.from(document.querySelectorAll('#panel-main .row'));
const first = rows[0];
const name = first.querySelector('.title .app');
const copy = first.querySelector('.copy');
return JSON.stringify({
  rowCount: rows.length,
  rowRects: rows.map(r => R(r)),
  rowStyle: sty(first, ['padding','gap','display','align-items']),
  nameRect: R(name),
  nameStyle: sty(name, ['padding','width','box-sizing','height','font-size','white-space','overflow','text-overflow','display']),
  copyRect: R(copy), copyLines: first.querySelectorAll('.sub').length,
  glyphRect: R(first.querySelector('.glyph')),
  tokens: rows.map(r => (r.querySelector('.title .copyable') || {}).textContent || null),
  appRect: R(document.querySelector('.app')), dbg: dbg() });"""),
], note="two app leases: one line per row")


# 18. ---------- about: one plain close, no reopen ---------------------
case("close", "02-one-app-lease", [
    js(r"""
await waitFor(() => document.querySelector('#panel-main .row'), 5000);
document.getElementById('about').click();
await sleep(600);
return JSON.stringify({ opened: R(document.getElementById('about-name')),
  bodyClass: document.body.className,
  inlineHidden: document.getElementById('about-inline').hidden });"""),
    js(r"""
// The anchor: the height post the app expects, posted in the click's own task, so
// the native logtime of the click is known without trusting a page clock.
// 57 is not a height this page ever posts: padding-bottom only moves the bottom
// edge, so the marker cannot move the head or the wordmark.
document.querySelector('.app').style.paddingBottom = '8px';
lastHeight = 0;
postHeight();
document.getElementById('about').click();
await sleep(520);
const name = document.getElementById('about-name');
return JSON.stringify({
  bodyClass: document.body.className,
  inlineHidden: document.getElementById('about-inline').hidden,
  nameRect: R(name),
  markHTML: document.getElementById('about').innerHTML.slice(0, 40),
  markLabel: document.getElementById('about').getAttribute('aria-label'),
  appRect: R(document.querySelector('.app')) });"""),
], note="about: a plain close, watched to the end")

# 19. ---------- Apply against a server that refuses -------------------
case("apply-fail", "11-settings-client", [
    js(r"""
await waitFor(() => document.querySelectorAll('#panel-main .field').length >= 6, 5000);
await fetch('/api/fail-settings', { method: 'POST' });
const b = Array.from(document.querySelectorAll('#panel-main button')).find(x => x.textContent === 'Apply');
b.click();
await sleep(500);
const panel = document.getElementById('panel-main');
const colours = Array.from(panel.querySelectorAll('*')).map(n => ({
  cls: String(n.className || ''), tag: n.tagName,
  text: (n.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 60),
  colour: getComputedStyle(n).color }));
return JSON.stringify({
  buttons: Array.from(panel.querySelectorAll('button')).map(x => [x.textContent, x.className, x.disabled]),
  panelText: (panel.textContent || '').replace(/\s+/g, ' ').slice(0, 200),
  colours: colours.filter(c => c.text),
  dbg: dbg() });"""),
    js(r"""
await fetch('/api/unfail-settings', { method: 'POST' });
await sleep(1400);
const panel = document.getElementById('panel-main');
const b = Array.from(panel.querySelectorAll('button')).find(x => x.textContent === 'Apply');
return JSON.stringify({
  buttons: Array.from(panel.querySelectorAll('button')).map(x => [x.textContent, x.className, x.disabled]),
  button: b ? { text: b.textContent, disabled: b.disabled, cls: b.className } : 'none',
  panelText: (panel.textContent || '').replace(/\s+/g, ' ').slice(0, 120) });"""),
], note="Apply with the server refusing the change")

# 20. ---------- the MCP line, when it is showing ----------------------
case("sharing", {"fixture": "01-no-leases",
                 "over": {"remote": {"expose": True, "address": "100.64.0.2", "token": "tok-xyz"}}}, [
    js(r"""
await waitFor(() => document.querySelector('#panel-main .mcp-line'), 4000);
const panel = document.getElementById('panel-main');
const line = panel.querySelector('.mcp-line');
const seps = Array.from(line.querySelectorAll('*'))
  .filter(n => (n.textContent || '').trim().length === 1 && !n.querySelector('*'));
const fields = Array.from(panel.querySelectorAll('.field'));
const port = panel.querySelector('input[type=number]');
return JSON.stringify({
  mcpLine: (line.textContent || ''),
  separators: seps.map(n => ({ cls: String(n.className || ''), text: n.textContent,
    code: n.textContent.charCodeAt(0) })),
  pairs: Array.from(line.querySelectorAll('.copyable .text')).map(t => t.textContent),
  fieldCount: fields.length,
  labels: fields.map(f => (f.querySelector('.label') || {}).textContent),
  port: port ? { value: port.value, min: port.min, max: port.max } : null,
  inputStyle: sty(port, ['height','padding','border-radius','border-width','border-color','background-color','font-size','text-align','font-variant-numeric']),
  apply: (() => { const b = document.getElementById('apply-settings'); return b ? [b.textContent, b.className, b.disabled] : null; })(),
  buttons: Array.from(document.querySelectorAll('#actions button')).map(b => [b.textContent, b.className, b.disabled]),
  panelChildren: panel.childElementCount,
  dbg: dbg() });"""),
], note="sharing only: Stop MCP in the head, the MCP line, the MCP port field and Apply")

