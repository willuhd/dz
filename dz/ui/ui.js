// dz/ui/ui.js - the whole behaviour: everything that used to sit in the page's script block.
let state = null;
let lastSig = "";
// A state push that landed while the panel was in use, held for the release.
let deferredRender = false;
// The range input whose button is down, if any. WebKit gives a range no focus on
// mousedown (measured: activeElement stays BODY for the whole drag), so isTyping
// below cannot see it - which is why a refresh rebuilt the row under the pointer
// and the thumb froze where the rebuild caught it.
let sliderHeld = null;
let lastHeight = 0;
let inFlight = false;
let pendingRefresh = false;
let shareDisplays = [];
let editor = null;
let deleting = null;
// What the panel is showing and the host has not been told yet. `cap` is the
// number behind the Bitrate slider's Auto stop and outlives an Apply: it is the
// page's memory of the user's number, not a copy of the host's report.
const draft = { settings: {}, cap: 0, adaptive: false, anchor: null };
// What Apply did outlives the repaint that follows it; so does why it failed.
let applyNotice = null, applyError = '';
// And whether one is running. The confirmation loop polls the host for a couple
// of seconds, and a repaint inside that window rebuilds the row - so the state has
// to outlive the node. Held only by the button, a re-enabled replacement would take
// a second click and send the host a second time.
let applying = false;
const $ = id => document.getElementById(id);
const DEFAULT_PORT = 3060, portInForce = s => s.port || DEFAULT_PORT;
// applyError is the last Apply's verdict, so it lives exactly as long as that
// verdict: a new attempt retires it, and so does an edit to the draft.
function clearApplyError(){
  applyError = '';
  const note = $('apply-error');
  if (note) note.remove();
}
const setDraft = (key, value) => { draft.settings[key] = value; clearApplyError(); };

const uiHeaders = () => window.__DZ_UI_TOKEN ? {'X-Dz-UI-Token': window.__DZ_UI_TOKEN} : {};
async function postJSON(path, body, signal){
  const headers = {'Content-Type':'application/json', ...uiHeaders()};
  return fetch(path, {method:'POST', headers, body:JSON.stringify(body || {}), signal});
}
function el(tag, cls, text){
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text !== undefined) n.textContent = text;
  return n;
}
function button(label, cls, onClick){
  const b = el('button', cls, label);
  b.type = 'button';
  if (onClick) b.onclick = onClick;
  return b;
}
const iconImg = (b64, alt) => { const img = el('img'); img.src = 'data:image/png;base64,' + b64; if (alt) img.alt = alt; return img; };
const separator = () => el('span','sep','·');
const asCard = (...kids) => { const box = el('div','card'); box.append(...kids); return box; };
// Both lists are one shape, so the shape is written once.
function listRow(glyph, titleParts, sub, actions, cls){
  const copy = el('div','copy'), title = el('div','title');
  for (const p of titleParts) title.append(p);
  copy.append(title);
  if (sub) copy.append(el('div','sub', sub));
  const row = el('div', cls || 'row');
  row.append(glyph, copy);
  // A row that only states something has no action group; appending one that
  // is not there used to put the word "undefined" in the row.
  if (actions) row.append(actions);
  return row;
}
// Copy goes through the app: navigator.clipboard needs a user activation, and in
// a popover it can refuse without saying so, which makes a copy button a lie.
async function copyText(text){
  if (!text) return false;
  try {
    const r = await postJSON('/api/copy', {text});
    if (r.ok) return true;
  } catch (e) {}
  try { await navigator.clipboard.writeText(text); return true; } catch (e) { return false; }
}

// The prompt a person hands their agent so it can finish the job itself.
function setupPrompt(s){
  const url = s.url || ('http://127.0.0.1:' + portInForce(s) + '/mcp');
  return '<dz>This is the setup prompt copied from dz, a computer use tool with MCP available at ' + url
    + '. Help the user set it up the way they want. You can ask questions if available and if additional'
    + " context isn't given, like what their harness of choice is (this harness, others, their own loop?)"
    + ' or how they prefer agents to access this tool (MCP, skill, http?).</dz>';
}

// A value that copies itself on click. The overlay keeps the element's size, so
// a row of facts does not jump because one of them was copied.
function copyable(text, cls, copyValue){
  const span = el('span', 'copyable' + (cls ? ' ' + cls : ''));
  span.append(el('span','text', text));
  span.title = 'Copy';
  span.onclick = async () => {
    if (!(await copyText(copyValue === undefined ? text : copyValue))) return;
    if (span.querySelector('.overlay')) return;
    span.classList.add('copied');
    span.append(el('span','overlay','Copied'));
    setTimeout(() => {
      span.classList.remove('copied');
      const overlay = span.querySelector('.overlay');
      if (overlay) overlay.remove();
    }, 900);
  };
  return span;
}

function isTyping(){
  const a = document.activeElement;
  return !!a && (a.tagName === 'INPUT' || a.tagName === 'SELECT' || a.tagName === 'TEXTAREA');
}
// The two ways a person can have a hand on a control: a focused field (typing)
// and a slider being dragged. The drag is tracked from the pointer because the
// control it is on never becomes the active element; the press that starts it
// and the release that ends it are the only events needed.
function inUse(){ return !!sliderHeld || isTyping(); }
document.addEventListener('pointerdown', ev => {
  const t = ev.target;
  if (t && t.tagName === 'INPUT' && t.type === 'range') sliderHeld = t;
}, true);
// Release can happen outside the range (the drag does not stop at its edge), so
// the end is heard on the document; a window that goes away ends it too, or a
// release the page never sees would leave it holding the next repaint forever.
function flushDeferred(){
  if (!deferredRender || inUse() || aboutAnimating || !state) return;
  deferredRender = false;
  lastSig = signature(state);
  render(state);
}
function releaseSlider(){
  if (!sliderHeld) return;
  sliderHeld = null;
  flushDeferred();
}
document.addEventListener('pointerup', releaseSlider, true);
document.addEventListener('pointercancel', releaseSlider, true);
window.addEventListener('blur', releaseSlider);
document.addEventListener('focusout', () => {
  setTimeout(() => {
    if (inUse()) return;
    if (deferredRender) flushDeferred();
    else refresh(true);
  }, 0);
});
// Measured from the parts rather than from the whole document. Measuring the
// document made the size depend on the size of the view it was measured in,
// which is a loop: resize, measure, resize.
// The page is laid out at its own height now, independent of the window, so
// measuring it does not depend on what it was measured in.
function contentHeight(){
  const app = document.querySelector('.app');
  return Math.ceil(app ? app.getBoundingClientRect().height : 0);
}
function postHeight(){
  if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.dzHeight) return;
  const h = Math.ceil(contentHeight());
  if (Math.abs(h - lastHeight) < 1) return;
  lastHeight = h;
  window.webkit.messageHandlers.dzHeight.postMessage(h);
}
function sendPermRect(show, rect){
  if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.dzPermRect) return;
  if (!show || !rect) { window.webkit.messageHandlers.dzPermRect.postMessage({show:false}); return; }
  window.webkit.messageHandlers.dzPermRect.postMessage({show:true, x:rect.left, y:rect.top, width:rect.width, height:rect.height});
}
// The window draws its overlays in view-space, over the page as it is scrolled, and
// getBoundingClientRect is view-space too. So the rect is posted again on every
// scroll: D4 lets the panel scroll, and a frame reported once would keep drawing
// where the card used to be.
let permIcon = null;
function postPermRect(){ sendPermRect(!!permIcon, permIcon ? permIcon.getBoundingClientRect() : null); }
// Two panels, and one place that decides which is visible: while permissions are
// missing the permission card is the panel, and it comes back by itself when they
// return. There are no tabs: the head row is the controls, and the panel below is
// whatever the current state is.
const PANELS = {perms:'perms', main:'panel-main'};
const showPanel = name => { for (const k in PANELS) $(PANELS[k]).hidden = k !== name; };

function renderPerms(s){
  const P = $('perms');
  P.replaceChildren();
  if (s.ax && s.scr) { permIcon = null; sendPermRect(false); return; }
  const card = el('div','perm');
  const iconWrap = el('div');
  if (s.appIcon) iconWrap.append(iconImg(s.appIcon, 'dz'));
  const rows = el('div','perm-rows');
  for (const r of [{ok:s.scr,label:'Screen Recording'},{ok:s.ax,label:'Accessibility'}]) {
    const d = el('div','perm-row');
    d.append(el('span', r.ok ? 'ok' : 'bad', r.ok ? '✓' : '✕'), document.createTextNode(r.label));
    rows.append(d);
  }
  card.append(iconWrap, rows);
  P.append(card);
  const actions = el('div','perm-actions');
  actions.append(button('Open Settings','small',()=>postJSON('/api/open-settings',{})),
                 button('Grant','small',()=>postJSON('/api/grant',{}).then(()=>setTimeout(refresh,900))));
  P.append(actions);
  permIcon = s.appIcon ? iconWrap : null;
  requestAnimationFrame(postPermRect);
}

// What a display is, in the page's one vocabulary for it: the chooser's rows
// and the read-only row both say it, so the two cannot drift.
function displayDetail(d){
  return Math.round(d.width) + ' × ' + Math.round(d.height)
    + (d.scale && d.scale !== 1 ? '  ·  ' + d.scale + '×' : '');
}

// A display chooser: one row per panel, the current one marked. Rows are radio
// buttons because that is what they are - exactly one display is shared.
function displaysCard(displays, activeId, onPick){
  const box = el('div','displays'); box.setAttribute('role','radiogroup'); box.setAttribute('aria-label','Displays');
  for (const d of displays) {
    const selected = activeId !== null && d.id === activeId;
    const row = el('button','display'); row.type = 'button';
    row.setAttribute('role','radio');
    row.setAttribute('aria-checked', selected ? 'true' : 'false');
    const art = el('span','art', d.main ? '▣' : '▢');
    const copy = el('span','copy');
    copy.append(el('span','title', d.name || ('Display ' + d.id)));
    copy.append(el('span','sub', displayDetail(d)));
    row.append(art, copy, el('span','check','✓'));
    row.onclick = () => onPick(d.id);
    box.append(row);
  }
  return box;
}

// Which display is being viewed, from the client end. Not a chooser: the host
// owns what it shares, so there is one row, no radio and nothing to press. It
// says "Viewing" because that is the only thing a viewer can do with it.
function viewingRow(d){
  return listRow(el('div','glyph','▣'),
                 [el('span','name', d.name || ('Display ' + d.id))],
                 'Viewing · ' + displayDetail(d));
}

let aboutOpen = false;
let aboutGen = 0;   // a land() from an older flight must not land on this screen

function renderAbout(s){
  s = s || {};
  const P = $('about-inline');
  P.replaceChildren();
  // One horizontal row: the icon, the wordmark, then the version and GitHub
  // beside them as the same quiet weight, centred across the head.
  const box = el('div','about-row');
  const art = el('div','about-icon'); art.id = 'about-icon';
  const name = el('div','about-name','dz');
  name.id = 'about-name';
  const meta = el('div','about-meta');
  meta.id = 'about-meta';
  meta.append(el('span','', s.version || '0.1'), separator());
  const gh = el('button','linkish','GitHub');
  gh.type = 'button';
  gh.title = 'Open the repository';
  gh.onclick = () => postJSON('/api/open',{url:'https://github.com/willuhd/dz'});
  meta.append(gh);
  const text = el('div','about-text');
  text.append(name, meta);
  box.append(art, text);
  P.append(box);
  requestAnimationFrame(postAboutIcon);
}

// The icon and the version fade as the wordmark travels; the wordmark itself
// never fades, because a fade is what makes it look like two of them.
function fadeAboutContent(show, duration){
  const box = document.querySelector('#about-inline .about-row');
  if (!box) return;
  // The wordmark is the thing that travels, so it is the one thing that never
  // fades.
  for (const node of [box.querySelector('.about-icon'), box.querySelector('.about-meta')]) {
    if (!node) continue;
    node.style.transition = 'opacity ' + (duration === undefined ? 200 : duration) + 'ms ease-out';
    node.style.opacity = show ? '1' : '0';
  }
}

// Tells the window where the icon's hole is, in the page's own coordinates.
function postAboutIcon(){
  if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.dzAboutIcon) return;
  const slot = $('about-icon');
  if (!aboutOpen || !slot) { window.webkit.messageHandlers.dzAboutIcon.postMessage({show:false}); return; }
  const r = slot.getBoundingClientRect();
  if (r.width < 1 || r.height < 1) { window.webkit.messageHandlers.dzAboutIcon.postMessage({show:false}); return; }
  window.webkit.messageHandlers.dzAboutIcon.postMessage({show:true, x:r.left, y:r.top, width:r.width, height:r.height});
}

// The wordmark is the thing that travels.
//
// The dz in the panel starts in the corner's place and settles into its own,
// so there is only ever one dz on screen: the corner shows a chevron while it
// is away, and the chevron becomes the dz again when it lands. The box measured
// is the glyphs' own, because a button carries padding and a typed chevron sits
// above the box centre, both of which put the flight at the wrong size.
let aboutAnimating = false;
let aboutClosing = false;
function textRect(node){
  if (!node) return null;
  const range = document.createRange();
  range.selectNodeContents(node);
  const rect = range.getBoundingClientRect();
  return rect.height > 0 ? rect : node.getBoundingClientRect();
}
// Where the corner's glyphs would sit if it were showing dz rather than a
// chevron: the two have different ink, and the flight should land on the dz.
function cornerTextRect(){
  const mark = $('about');
  const saved = mark.innerHTML;
  mark.innerHTML = 'dz';
  const rect = textRect(mark);
  mark.innerHTML = saved;
  return rect;
}
function settleInto(node, from){
  const laid = node.getBoundingClientRect();
  if (!laid.height || !from || !from.height) return;
  node.style.transition = 'none';
  node.style.transform = 'translate(' + (from.left - laid.left) + 'px,' + (from.top - laid.top)
    + 'px) scale(' + (from.height / laid.height) + ')';
  void node.offsetWidth;
  requestAnimationFrame(()=>{
    node.style.transition = 'transform .24s cubic-bezier(.16,1,.3,1)';
    node.style.transform = 'none';
  });
}
// The chrome goes with the wordmark: fading the controls in after the flight had
// finished read as two separate events.
function fadeChrome(show){
  for (const node of [document.querySelector('.actions'), $('quit')]) {
    if (!node) continue;
    if (show) {
      // They are display:none in about mode, so they have to be laid out again
      // at zero before they can fade up.
      node.style.transition = 'none';
      node.style.opacity = '0';
      node.style.pointerEvents = '';
      void node.offsetWidth;
      requestAnimationFrame(() => {
        node.style.transition = 'opacity .2s ease-out';
        node.style.opacity = '1';
      });
    } else {
      node.style.transition = 'opacity .12s ease-out';
      node.style.opacity = '0';
      node.style.pointerEvents = 'none';
    }
  }
}

function toggleAbout(){
  const mark = $('about'), gen = ++aboutGen;
  if (!aboutOpen) {
    const from = textRect(mark);
    aboutOpen = true;
    // A close that was interrupted left the corner faded out.
    aboutClosing = false; mark.style.opacity = ''; mark.style.transition = '';
    document.body.classList.add('about');
    // The card is display:none from here on, and a frame nobody revokes would keep
    // drawing a drag view clipped by the panel that is no longer there.
    permIcon = null;
    sendPermRect(false);
    // The corner is empty while the wordmark is away; the back button arrives
    // once it has left, in the spot it left from.
    mark.style.visibility = 'hidden';
    mark.setAttribute('aria-label','Back');
    setTimeout(() => {
      if (gen !== aboutGen) return;
      mark.innerHTML = '<span class="chev"></span>';
      mark.classList.add('back');
      mark.style.visibility = '';
    }, 150);
    fadeChrome(false);
    render(state);
    aboutAnimating = true;
    const name = $('about-name');
    if (name && from) settleInto(name, from);
    fadeAboutContent(false, 0);
    requestAnimationFrame(() => fadeAboutContent(true, 220));
    requestAnimationFrame(postAboutIcon);
    setTimeout(()=>{
      if (gen !== aboutGen) return;
      aboutAnimating = false;
      flushDeferred();
    }, 400);
    return;
  }
  // Out: the back button goes first, then the wordmark slides home. Everything
  // else fades across the same window, in both directions.
  const name = $('about-name');
  const laid = name ? textRect(name) : null;
  const to = cornerTextRect();
  aboutOpen = false;
  aboutClosing = true;
  mark.style.transition = 'opacity .1s linear';
  mark.style.opacity = '0';
  document.body.classList.remove('about');
  fadeChrome(true);
  fadeAboutContent(false, 180);
  render(state);
  const incoming = $('panel-main');
  if (incoming) {
    incoming.style.opacity = '0';
    requestAnimationFrame(() => {
      incoming.style.transition = 'opacity .2s ease-out';
      incoming.style.opacity = '1';
    });
  }
  const land = () => {
    if (gen !== aboutGen) return;
    aboutClosing = false;
    aboutAnimating = false;
    $('about-inline').hidden = true;
    postAboutIcon();
    if (incoming) { incoming.style.transition = ''; incoming.style.opacity = ''; }
    mark.innerHTML = 'dz';
    mark.classList.remove('back');
    mark.style.transition = '';
    mark.style.opacity = '1';
    mark.style.visibility = '';
    mark.setAttribute('aria-label','About dz');
    render(state);
    flushDeferred();
  };
  if (name && laid && to) {
    requestAnimationFrame(()=>{
      name.style.transition = 'transform .24s cubic-bezier(.16,1,.3,1)';
      name.style.transform = 'translate(' + (to.left - laid.left) + 'px,' + (to.top - laid.top)
        + 'px) scale(' + (to.height / laid.height) + ')';
    });
    setTimeout(land, 250);
  } else {
    land();
  }
}

// The head row is the whole set of controls: what used to be the actions row of
// the Remote tab, beside the wordmark and Quit. No tabs - the panel below is
// whatever the current state is, and the three buttons here say what can be
// done to it.
function renderActions(s){
  const A = $('actions'); A.replaceChildren();
  const sess = s.session || {role:'idle'};
  const remote = s.remote || {expose:false};
  const sharing = !!remote.expose;
  const hosting = sess.role === 'host';
  const remoting = sess.role === 'client';

  const post = (path, body) => async ev => {
    const btn = ev.target;
    btn.disabled = true;
    try {
      const r = await postJSON(path, body);
      if (r.ok) await refresh(true);
    } catch (e) {
    } finally {
      if (btn.isConnected) btn.disabled = false;
    }
  };
  const stopSession = () => postJSON('/api/session',{action:'stop'}).then(()=>refresh(true));
  // Picking a display is a mode of its own: the list is a question, and the
  // button that asked it is the way to withdraw it.
  const choosing = shareDisplays.length > 0;
  const thisMac = choosing
    ? button('Cancel','small', () => { shareDisplays = []; render(state); })
    : hosting
      ? button('Stop Sharing','small destructive', stopSession)
      : button('This Mac','small primary', async (ev) => {
          ev.target.disabled = true;
          const r = await postJSON('/api/session',{action:'host'});
          ev.target.disabled = false;
          if (!r.ok) return;
          const body = await r.json();
          if (body.needsDisplaySelection) { shareDisplays = body.displays || []; render(state); }
          else await refresh(true);
        });
  const computer = sharing ? button('Stop MCP','small destructive', post('/api/remote',{expose:false}))
                           : button('Computer','small', post('/api/remote',{expose:true}));
  const addHost = remoting ? button('Stop Remote','small destructive', stopSession)
                           : button('Add Host','small', () => { editor = {host:null}; render(state); });
  // Hosting and remoting are exclusive; serving MCP is not a session at all and
  // runs alongside either. A foreground grant takes the pointer, so the session
  // buttons stand aside while one is pending or held.
  const foregroundBusy = (s.foreground && s.foreground.mode !== 'idle');
  if (!hosting) thisMac.disabled = remoting || choosing || foregroundBusy;
  if (!remoting) addHost.disabled = hosting || choosing || foregroundBusy;
  if (choosing) thisMac.disabled = false;
  A.append(thisMac, computer, addHost);
}

function hostEditor(host){
  const box = el('div','editor');
  const inputs = el('div','editor-inputs');
  const alias = el('input'); alias.placeholder='Alias'; alias.value = host ? host.alias : '';
  const address = el('input'); address.placeholder='Host or 100.x address'; address.value = host ? host.address : '';
  inputs.append(alias, address);
  const buttons = el('div','editor-buttons');
  const cancel = button('Cancel','small', ()=>{ editor = null; render(state); });
  const commit = button(host ? 'Save' : 'Add','small primary', async (ev) => {
    ev.target.disabled = true;
    const body = {alias: alias.value.trim(), address: address.value.trim()};
    if (host) { body.action = 'update'; body.id = host.id; } else { body.action = 'add'; }
    const r = await postJSON('/api/hosts', body);
    if (r.ok) { editor = null; await refresh(true); } else { ev.target.disabled = false; }
  });
  // A form whose primary action cannot do anything should say so by being
  // unavailable, rather than by accepting a click and failing quietly.
  const usable = () => {
    const a = alias.value.trim(), d = address.value.trim();
    if (!a || !d) return false;
    if (!host) return true;
    return a !== (host.alias || '').trim() || d !== (host.address || '').trim();
  };
  const refreshCommit = () => { commit.disabled = !usable(); };
  alias.addEventListener('input', refreshCommit); address.addEventListener('input', refreshCommit);
  buttons.append(cancel, commit); box.append(inputs, buttons);
  refreshCommit();
  return box;
}

function renderMain(s){
  const P = $('panel-main'); P.replaceChildren();
  const sess = s.session || {role:'idle'};
  if (sess.role !== 'client') resetSessionDraft();
  const remote = s.remote || {expose:false};
  const sharing = !!remote.expose;
  const hosting = sess.role === 'host';
  const remoting = sess.role === 'client';

  // A foreground request is the one thing a person has to answer: it comes
  // first while it is pending or held.
  const fg = s.foreground || {mode:'idle'};
  if (fg.mode === 'pending') {
    const actions = el('div','perm-actions');
    actions.append(button('Deny','small',()=>postJSON('/api/foreground',{action:'deny',requestId:fg.requestId}).then(refresh)),
                   button('End Background & Allow','small primary',()=>postJSON('/api/foreground',{action:'approve',requestId:fg.requestId}).then(refresh)));
    P.append(asCard(el('div','note',(fg.agent||'An agent')+' wants full control of this Mac.'), actions));
  } else if (fg.mode === 'active') {
    P.append(asCard(el('div','note',(fg.agent||'An agent')+' is controlling this Mac.'),
                    button('Stop','small destructive',()=>postJSON('/api/foreground',{action:'stop'}).then(refresh))));
  }

  // One entry per lease, not per app: two agents can hold two windows of the
  // same app, and each is its own thing to stop.
  for (const lease of (s.sessions || [])) {
    const glyph = el('div','glyph');
    if (lease.icon) glyph.append(iconImg(lease.icon));
    else glyph.textContent = lease.app ? lease.app.charAt(0).toUpperCase() : '?';
    const actions = el('div','row-actions');
    const target = lease.scope === 'window' ? {pid: lease.pid, wid: lease.wid} : {pid: lease.pid};
    actions.append(button('Stop','small',()=>postJSON('/api/free', target).then(refresh)));
    P.append(listRow(glyph, [el('span','app', lease.app || 'App'), separator(), copyable(lease.token || '', 'token')],
      lease.scope === 'window' ? lease.windowTitle : '', actions));
  }

  if (sharing) {
    const card = asCard();
    const group = (heading, ...pairs) => {
      const box = el('div','mcp-group');
      box.append(el('div','mcp-head', heading));
      const line = el('div','mcp-line');
      pairs.forEach(([name, value, copyValue], i) => {
        if (i) line.append(separator());
        line.append(el('span','name', name));
        line.append(copyable(value, 'value', copyValue));
      });
      box.append(line);
      card.append(box);
    };
    group('Remote',
      ['Address', remote.address ? remote.address + ':' + portInForce(s) + '/mcp' : 'no tailnet address'],
      ['Token', remote.token || '']);
    group('Local',
      ['Address', '127.0.0.1:' + portInForce(s) + '/mcp'],
      ['Setup', 'copy prompt', setupPrompt(s)]);
    P.append(card);
  }

  // The saved list is only relevant when no session is running: while one is
  // live the panel is about that session. Serving MCP is not a session.
  if (!hosting && !remoting) {
    const list = s.hosts || [];
    for (const h of list) {
      if (editor && editor.host && editor.host.id === h.id) { P.append(hostEditor(h)); continue; }
      const actions = el('div','row-actions');
      if (deleting === h.id) {
        // The row asks for the confirmation itself. A destructive action does
        // not get to look like the others until it is the only one left.
        actions.append(button('Cancel','small',()=>{ deleting = null; render(state); }),
                       button('Delete','small destructive',async()=>{
                         await postJSON('/api/hosts',{action:'delete',id:h.id});
                         deleting = null; await refresh(true);
                       }));
      } else {
        actions.append(button('⋯','icon',()=>{ editor = {host: JSON.parse(JSON.stringify(h))}; render(state); }),
                       button('×','icon',()=>{ deleting = h.id; render(state); }),
                       button('Connect','small',()=>postJSON('/api/session',{action:'client',hostId:h.id}).then(()=>refresh(true))));
      }
      P.append(listRow(el('div','glyph','⌘'), [el('span','name', h.alias)], h.address, actions, deleting === h.id ? 'row confirming' : 'row'));
    }
    if (editor && !editor.host) P.append(hostEditor(null));
  }

  // Which display is being shared, and which one could be. The picker belongs
  // to the host that is doing the sharing; a viewer is told what it is looking
  // at and offered no choice, because the host owns that decision - both ends
  // able to switch was one owner too many.
  const localDisplays = s.displays || [];
  const remoteDisplays = (sess.hostState && sess.hostState.displays) || [];
  const activeId = (sess.hostState && sess.hostState.displayID) || null;
  // One display is not a choice. The picker only appears when there is
  // actually something to pick, and its list is the live one, so a display
  // attached mid-session turns up on the next refresh.
  if (shareDisplays.length > 1) {
    P.append(displaysCard(shareDisplays, null, async (id) => {
      await postJSON('/api/session',{action:'host',displayId:id});
      shareDisplays = []; await refresh(true);
    }));
  } else if (hosting && localDisplays.length > 1) {
    P.append(displaysCard(localDisplays, activeId, (id) => postJSON('/api/display',{id}).then(refresh)));
  } else if (remoting && remoteDisplays.length > 1) {
    // Read-only, and from the host's own report: the row follows the host if
    // it switches, and there is nothing here to press. One display is not a
    // list, so it is not shown at all.
    const showing = remoteDisplays.find(d => d.id === activeId) || remoteDisplays[0] || null;
    if (showing) P.append(viewingRow(showing));
  }

  if (hosting || remoting) {
    if (!hosting) {
      const card = el('div','card live'), identity = el('div','copy'), name = el('div','title');
      name.append(el('span','name', sess.profileName || 'Connected'));
      identity.append(name);
      const machine = sess.hostState && sess.hostState.hostName ? sess.hostState.hostName : '';
      if (machine) identity.append(el('div','sub', machine));
      card.append(identity); P.append(card);
    }
    for (const [k,v] of statRows(sess)) {
      const line = el('div','stat'), value = el('div','v', v);
      value.id = statId(k);
      line.append(el('div','k', k), value); P.append(line);
    }
    if (sess.error) P.append(el('div','hint error', sess.error));
  }

  // The settings live in the same panel now, where they apply: the session's rows
  // while remoting, the MCP port while the computer is exposed. Idle is the row.
  if (remoting || sharing) renderSettings(s, P);
}

function lossPercent(sess){
  const sent = sess.sent || 0, received = sess.received || 0;
  if (!sent) return '—';
  const loss = Math.max(0, (sent - received) / sent) * 100;
  return loss.toFixed(loss < 1 ? 2 : 1) + '%';
}
// One formatter per number, shared by the row that paints it and the tick that updates it.
const mbpsText = n => (n || 0).toFixed(1) + ' Mbps', fpsText = n => Math.round(n || 0) + ' fps',
      mbText = n => ((n || 0) / 1048576).toFixed(1) + ' MB';
const dropsText = s => (s.skippedIdentical||0) + ' same, ' + (s.skippedBusy||0) + ' busy, ' + (s.skippedCadence||0) + ' cadence';
function statRows(sess){
  if (sess.role === 'host') return [['Bitrate', mbpsText(sess.mbps)], ['Encode rate', fpsText(sess.fps)],
    ['Dropped', dropsText(sess)], ['Sent', mbText(sess.bytes)]];
  if (sess.role === 'client') return [['Bitrate', mbpsText(sess.mbps)], ['Received', fpsText(sess.receivedFps)],
    ['Packet loss', lossPercent(sess)], ['Video resets', String(sess.videoResets||0)]];
  return [];
}
const statId = k => 'stat-' + k.toLowerCase().replace(/[^a-z]/g,'');

// One control for every range: label, slider, value - a number input where it can be
// typed, a painted div where it cannot. Every row reads the draft first.
//
// `zero` names a bottom stop that is a mode rather than a number (the Bitrate
// slider's Adaptive): the box says the word there and shows the figure
// everywhere else, and the two are one grid cell, so nothing moves when it
// changes. `onSet` hears the new value where a row needs to remember it.
function rangeRow(o){
  const key = o.key, paint = o.format || String;
  // The stop this row is on: the draft first, the state's number otherwise.
  const inForce = () => draft.settings[key] !== undefined ? draft.settings[key] : o.value;
  const shown = inForce();
  const range = el('input'); range.type='range';
  const minAllowed = Math.min(o.min, shown);
  const maxAllowed = o.typed === undefined ? undefined : Math.max(o.typed, shown);
  range.min=String(minAllowed); range.max=String(Math.max(o.max, shown));
  range.step=String(o.step); range.value=String(shown);
  const set = v => { setDraft(key, v); if (o.onSet) o.onSet(v); };
  // What this row can express at all: a typed number below its floor is not a
  // smaller stop, it is no stop - and the floor is the one the host accepts.
  const canExpress = v => Number.isFinite(v) && v >= minAllowed
    && (maxAllowed === undefined || v <= maxAllowed);
  const snap = v => {
    let s = snapToStep(v, o.step);
    if (o.min === 0 && v > 0 && s === 0) s = o.step;
    if (s < minAllowed) s = minAllowed;
    if (maxAllowed !== undefined && s > maxAllowed) s = maxAllowed;
    return s;
  };
  // A zero stop is the mode of a number that can be typed, so it only exists
  // where there is a box to put the word in.
  const word = o.typed === undefined || o.zero === undefined ? null : el('div','value', o.zero);
  let field;
  const settle = v => { if (word) { field.hidden = v === 0; word.hidden = v !== 0; } };
  if (o.typed === undefined) {
    field = el('div','value', paint(shown));
  } else {
    field = el('input'); field.type='number'; field.className='value';
    field.min=String(minAllowed); field.max=String(maxAllowed); field.step=String(o.step); field.value=String(shown);
    const commit = () => {
      const v = field.valueAsNumber;
      if (!canExpress(v)) {
        const on = snap(inForce());
        if (draft.settings[key] !== undefined && draft.settings[key] !== on) set(on);
        field.value = String(on);
        range.value = String(on);
        settle(on);
        return;
      }
      const snapped = snap(v);
      if (draft.settings[key] !== snapped) set(snapped);
      range.max = String(Math.max(o.max, snapped));
      field.max = String(Math.max(o.typed, snapped));
      field.value = String(snapped);
      range.value = String(snapped);
      settle(snapped);
    };
    // valueAsNumber, not Number(value): an emptied box is NaN here and 0 there,
    // and a box with no number in it must not read as the zero stop.
    field.addEventListener('input', ()=>{
      const v = field.valueAsNumber;
      if (!canExpress(v)) return;
      set(v);
      // Typed above the slider's max, the range moves to the value: clamping what
      // someone typed would throw their number away without saying so. There is no
      // smaller stop below the floor to move to, so a value under it is not admitted
      // instead (and the box is put back on blur, below).
      range.max = String(Math.max(o.max, v));
      field.max = String(Math.max(o.typed, v));
      range.value = String(snap(v));
      // Settled on every admitted value, the zero stop included: 0 IS the mode, so
      // the row has to say the word from the first digit rather than from the blur.
      settle(v);
    });
    // A box left holding something this row will not send - empty, not a number, or
    // under the floor - is put back on the stop that is in force: what it shows is
    // then exactly what Apply sends. A value off the step grid is snapped here so
    // the box and the thumb cannot disagree.
    field.addEventListener('change', commit);
    field.addEventListener('blur', commit);
  }
  settle(shown);
  range.addEventListener('input', ()=>{
    const v = Number(range.value);
    set(v);
    if (o.typed === undefined) field.textContent = paint(v); else field.value = String(v);
    settle(v);
  });
  const row = el('div','field');
  row.append(el('div','label', o.label), range, field);
  if (word) row.append(word);
  return row;
}

// Bitrate is the user's number, and Adaptive is the far-left stop of the same
// slider: 0 means the host may scale the encoder below the cap, and every other
// stop IS the cap. That floor is fixed - a typed number may only grow the top,
// never move the bottom - so no stop this row can express is one the host would
// have to refuse. The control shows the mode and never the live rate - the
// Remote tab's own Bitrate row reports that, from the host's counters - so
// nothing the host reports can move this thumb.
const BITRATE = { min: 0, max: 10, step: 0.5 };
// bits/s -> the Mbps the slider counts in. Named for the unit it converts: the
// row's grid is a separate fact, put on the number by snapToStep below.
const mbps = bits => (bits || 0) / 1000000;
// The row's own grid. A number off it would leave the box and the thumb a step
// apart, so anything seeded onto the control is snapped to it first.
const snapToStep = (v, step) => Math.round(v / step) * step;
// The settings a session owns. The MCP port is this machine's own, not the
// host's, so it is not one of them and survives the sessions.
const SESSION_KEYS = ['resolutionScale', 'bitrate', 'frameRate', 'audioKbps'];
function resetSessionDraft(){
  for (const k of SESSION_KEYS) delete draft.settings[k];
  draft.anchor = null;
  draft.cap = 0;
  draft.adaptive = false;
}
// One session's profile seeds the control, once. After that the control is the
// page's: a repaint, a retune, or a host that steps its own encoder down may
// not move it.
function seedBitrate(sess, stream){
  const anchor = (sess.hostId || (sess.hostState && sess.hostState.hostName) || '')
    + '|' + (sess.profileName || '');
  if (draft.anchor === anchor) return;
  // A different session is a different host's profile: a number dragged or typed
  // against the last one is not this one's, and it would be applied here if it
  // stayed. The draft is the page's, the session is the anchor.
  for (const k of SESSION_KEYS) delete draft.settings[k];
  // On the control's own grid, so the box and the thumb cannot disagree about a
  // number the row has no stop for.
  const cap = snapToStep(mbps(stream.bitrate), BITRATE.step);
  draft.anchor = anchor;
  // A profile with no number in it has no cap, and the smallest honest one is
  // the slider's own first step - not a default invented above it.
  draft.cap = cap > 0 ? cap : BITRATE.step;
  draft.adaptive = !!stream.adaptive;
}
// Where the thumb stands: what the draft says while it is being moved, and the
// policy the page last had in between.
const bitrateStop = () => draft.settings.bitrate !== undefined
  ? Number(draft.settings.bitrate)
  : (draft.adaptive ? 0 : draft.cap);

function renderSettings(s, P){
  const sess = s.session || {role:'idle'};
  const client = sess.role === 'client';

  const stream = sess.settings || s.stream || {};
  const hostState = sess.hostState || null;
  const displays = (hostState && hostState.displays) || s.displays || [];
  const display = displays.find(d => d.id === (hostState && hostState.displayID)) || displays[0] || null;
  const nativeWidth = display ? display.width : (stream.width || 1920);
  const nativeHeight = display ? display.height : (stream.height || 1080);
  // A fraction of the host's display, which is the only reading that means the
  // same thing on two different panels.
  const savedScale = (stream.resolutionScale || 1) * 100;
  const scaleNow = draft.settings.resolutionScale !== undefined
    ? draft.settings.resolutionScale
    : Math.round(savedScale / 5) * 5;

  const atScale = n => Math.round(nativeWidth*n/100/2)*2 + ' × ' + Math.round(nativeHeight*n/100/2)*2;
  if (client && display) P.append(rangeRow({label:'Resolution', min:10, max:100, step:5,
    key:'resolutionScale', value:scaleNow, format:atScale}));

  let fps = 0, audio = 0;
  if (client) {
    seedBitrate(sess, stream);
    fps = stream.frameRate || 60;
    audio = stream.audioKbps === 0 ? 0 : (stream.audioKbps || 96);
    // The min is 0 because 0 is Adaptive; the cap rides behind the stop so a
    // user who leaves the slider there still has a number to send.
    P.append(rangeRow({label:'Bitrate', min:BITRATE.min, max:BITRATE.max, step:BITRATE.step,
                       key:'bitrate', value:bitrateStop(), typed:200, zero:'Auto',
                       onSet: v => { if (v > 0) draft.cap = v; }}),
             rangeRow({label:'Frame rate', min:5, max:240, step:1, key:'frameRate', value:fps, typed:240}),
             rangeRow({label:'Audio rate', min:0, max:512, step:16, key:'audioKbps', value:audio,
                       format:n => n === 0 ? 'off' : n + ' kbps'}));
    const loss = lossPercent(sess);
    const fec = el('div','field');
    const fecValue = sess.effectiveFec !== undefined && sess.effectiveFec !== null
      ? sess.effectiveFec
      : (stream.fecOverhead !== undefined && stream.fecOverhead !== null ? stream.fecOverhead : 0.05);
    const fvalue = el('div','value', 'auto · ' + Math.round(fecValue*100) + '%');
    const link = 'lost ' + loss
      + ' · dropped ' + (sess.dropped || 0)
      + ' · repaired ' + (sess.repaired || 0)
      + ' · gated ' + (sess.gated || 0)
      + ' · resets ' + (sess.videoResets || 0);
    fec.append(el('div','label','Parity'), el('div','sub', link), fvalue);
    P.append(fec);
  }

  // The port is part of the same Apply, and what it did is state: this button is
  // built from applyNotice, so a repaint cannot throw the outcome away.
  const portRow = el('div','field');
  const port = el('input'); port.type='number'; port.min='1024'; port.max='65535';
  port.value = String(draft.settings.port !== undefined ? draft.settings.port : portInForce(s));
  const validPort = v => Number.isInteger(v) && v >= 1024 && v <= 65535;
  port.addEventListener('input', ()=>{
    const v = port.valueAsNumber;
    if (validPort(v)) setDraft('port', v);
    else { delete draft.settings.port; clearApplyError(); }
  });
  // Built from that shared state, not from the node that started it: a repaint in
  // the middle of the loop rebuilds this row, and the replacement has to say the
  // same thing and stay inoperable.
  const applyLabel = applying ? 'Applying' : (applyNotice ? applyNotice.text : 'Apply');
  const applyTint = applyNotice && !applyNotice.ok ? ' destructive'
    : (applying || applyNotice ? '' : ' primary');
  const apply = button(applyLabel, 'small' + applyTint, () => applySettings());
  apply.id = 'apply-settings'; apply.disabled = applying || !!applyNotice;
  portRow.append(el('div','label','MCP port'), port, apply); P.append(portRow);
  if (applyError) { const note = el('div','hint error', applyError); note.id = 'apply-error'; P.append(note); }

  function restoreHostBitrate(){
    const hostStream = (state && state.session && state.session.settings) || stream || {};
    const cap = snapToStep(mbps(hostStream.bitrate), BITRATE.step);
    draft.cap = cap > 0 ? cap : BITRATE.step;
    draft.adaptive = !!hostStream.adaptive;
  }

  async function applySettings(){
    // Not `apply.disabled`: that is one node's, and a rebuild has already replaced
    // it. One Apply at a time is the page's state.
    if (applying) return;
    applying = true;
    clearApplyError();
    apply.disabled = true;
    apply.classList.remove('primary');
    apply.textContent = 'Applying';
    const stop = new AbortController();
    const deadline = setTimeout(() => stop.abort(), 12000);
    let ok = true;
    let navigated = false;
    let wantedPort = null;
    let failure = '';

    try {
      const portValue = port.valueAsNumber;
      if (!validPort(portValue)) {
        failure = 'Port must be a whole number from 1024 to 65535.';
        throw new Error(failure);
      }
      wantedPort = portValue;

      if (client) {
        // The stop is the mode; the cap is a number either way, so a user sitting
        // on Auto still sends the ceiling they meant.
        const rawScale = Number(draft.settings.resolutionScale !== undefined ? draft.settings.resolutionScale : scaleNow);
        const scale = Math.min(100, Math.max(10, snapToStep(Number.isFinite(rawScale) ? rawScale : scaleNow, 5)));
        const rawFps = Number(draft.settings.frameRate !== undefined ? draft.settings.frameRate : fps);
        const frameRate = Math.min(240, Math.max(1, Math.round(Number.isFinite(rawFps) ? rawFps : fps)));
        const rawAudio = Number(draft.settings.audioKbps !== undefined ? draft.settings.audioKbps : audio);
        const audioKbps = Math.min(512, Math.max(0,
          Math.round((Number.isFinite(rawAudio) ? rawAudio : audio) / 16) * 16));
        const stopValue = bitrateStop();
        const adaptive = stopValue === 0;
        const cap = Math.min(200, Math.max(BITRATE.step,
          snapToStep(adaptive ? draft.cap : stopValue, BITRATE.step)));
        const patch = {
          resolutionScale: scale / 100,
          width: Math.round(nativeWidth * scale / 100 / 2) * 2,
          height: Math.round(nativeHeight * scale / 100 / 2) * 2,
          bitrate: Math.round(cap * 1000000),
          adaptive: adaptive,
          frameRate: frameRate,
          audioKbps: audioKbps
        };
        const sent = await postJSON('/api/settings', patch, stop.signal);
        ok = sent.ok;
        // The host is authoritative, so wait for it to report the change back
        // rather than assuming the click did anything.
        if (ok) {
          let confirmed = false;
          for (let i = 0; i < 12; i++) {
            await new Promise(r => setTimeout(r, 200));
            const res = await fetch('/api/state', {cache:'no-store', headers:uiHeaders(), signal:stop.signal});
            if (!res.ok) continue;
            const fresh = await res.json();
            state = fresh;
            const now = (fresh.session && fresh.session.settings) || {};
            if (now.width === patch.width && now.height === patch.height
                && Math.abs((now.resolutionScale === undefined ? 1 : now.resolutionScale)
                            - patch.resolutionScale) <= 0.005
                && now.frameRate === patch.frameRate
                && !!now.adaptive === adaptive
                && Math.round((now.bitrate||0)/10000) === Math.round(patch.bitrate/10000)
                && now.audioKbps === patch.audioKbps) {
              confirmed = true; break;
            }
          }
          ok = confirmed;
        }
        // What the host took is the page's policy from here on. A refusal leaves
        // it alone, so the control goes back to the number that is in force.
        if (ok) { draft.adaptive = adaptive; draft.cap = cap; }
      }

      if (ok && wantedPort !== portInForce(s)) {
        const moved = await postJSON('/api/port',{port:wantedPort}, stop.signal);
        if (!moved.ok) ok = false;
        else navigated = true;
      }
    } catch (err) {
      ok = false;
      if (!failure) failure = (err && err.name === 'AbortError')
        ? 'The settings were not applied (timed out).'
        : 'The settings were not applied.';
    } finally {
      clearTimeout(deadline);
      applying = false;
    }

    if (navigated) {
      // A navigation that does not happen must not leave the row saying Applying.
      const btn = $('apply-settings');
      if (btn) {
        btn.textContent = 'Apply'; btn.classList.remove('destructive');
        btn.classList.add('primary'); btn.disabled = false;
      }
      location.replace('http://127.0.0.1:' + wantedPort + '/');
      return;
    }

    if (!ok) restoreHostBitrate();
    // The outcome has to outlive the repaint that reports it - and there may be no
    // repaint at all: refresh() paints only a changed signature, which a refusal
    // never produces and a success produces only when something really changed. So
    // the label is read back from applyNotice whenever this row is built, and the
    // render below is what a refusal gets instead of a repaint: without it the note
    // would wait for the next unrelated one. The timer looks the button up by id, so
    // it resets whichever node is on screen.
    applyNotice = {ok, text: ok ? 'Applied' : 'Failed'};
    applyError = ok ? '' : (failure || 'The settings were not applied.');
    draft.settings = {};
    await refresh(true);
    if (inUse() || aboutAnimating) {
      deferredRender = true;
    } else if (state) {
      lastSig = signature(state);
      render(state);   // a failure repainted nothing: this is what puts the note on screen
    }
    setTimeout(() => {
      applyNotice = null;
      const btn = $('apply-settings');
      if (!btn) return;
      btn.textContent = 'Apply'; btn.classList.remove('destructive');
      btn.classList.add('primary'); btn.disabled = false;
    }, ok ? 900 : 1200);
  }

  requestAnimationFrame(postHeight);
}

function updateStats(s){
  const sess = s.session || {role:'idle'};
  // The panel is not rebuilt for a counter that moves, so the rows that count
  // something are re-read here - otherwise they freeze at the instant they were built.
  for (const [k, v] of statRows(sess)) {
    const n = document.getElementById(statId(k));
    if (n) n.textContent = v;
  }
}

function signature(s){
  return JSON.stringify({
    ax:s.ax, scr:s.scr, port:s.port, appIcon:s.appIcon, version:s.version,
    hosts:(s.hosts||[]).map(h=>[h.id,h.alias,h.address]),
    displays:(s.displays||[]).map(d=>[d.id,d.width,d.height,d.name,d.scale,d.main]),
    remote:s.remote?[s.remote.expose, s.remote.address, s.remote.token]:null,
    session:s.session?{role:s.session.role,hostId:s.session.hostId,profileName:s.session.profileName,
                       settings:s.session.settings,configured:s.session.configured,
                       hostState:s.session.hostState,error:s.session.error}:null,
    // The rows and cards are painted from the leases, so a repaint is keyed
    // on the leases. Keying on apps instead flipped the signature once a second
    // on lastActivity alone, rebuilding every row under the pointer while a real
    // change of leases could go unpainted.
    sessions:(s.sessions||[]).map(x=>[x.id,x.pid,x.wid,x.scope,x.token,x.agent,x.app,x.windowTitle,x.icon]),
    fg:s.foreground?[s.foreground.mode,s.foreground.requestId,s.foreground.agent]:null
  });
}
function render(s){
  // On the way in the panel is the animation; rebuilding it underneath loses the
  // element that is moving. On the way out the element that moves is in the head,
  // so the panel underneath is laid out immediately - which is what lets the
  // popover resize while the wordmark travels, the same way it does going in.
  if (aboutAnimating) { deferredRender = true; return; }
  deferredRender = false;
  // The about panel is a mode, not a panel: while it is open nothing else is
  // laid out, so the morph has a stable target to land on.
  if (aboutOpen) {
    renderAbout(s);
    $('about-inline').hidden = false;
    requestAnimationFrame(postHeight);
    return;
  }
  if (!s) return;
  if (!aboutClosing) $('about-inline').hidden = true;
  renderPerms(s);
  renderActions(s);
  // Without permissions there is nothing to do, so the actions are greyed and
  // no content is built: the panel is the permission card.
  const permsOk = !!(s.ax && s.scr);
  if (!permsOk) for (const b of document.querySelectorAll('#actions button')) b.disabled = true;
  // Laid out on every paint: while permissions are missing the card is the panel.
  showPanel(permsOk ? 'main' : 'perms');
  if (!permsOk) { requestAnimationFrame(postHeight); return; }
  renderMain(s);
  requestAnimationFrame(postHeight);
}
async function refresh(force){
  if (document.hidden && !force) return;
  if (inFlight) { pendingRefresh = true; return; }
  inFlight = true;
  // A state request that never answers would hold inFlight for good, and every
  // later refresh would queue behind it: the panel would stop updating with no
  // error and no way back. So the request gets a deadline, and inFlight is
  // released whether an answer arrives or not.
  const stop = new AbortController();
  const deadline = setTimeout(() => stop.abort(), 4000);
  let s;
  try {
    const res = await fetch('/api/state', {cache:'no-store', headers:uiHeaders(), signal:stop.signal});
    if (res.ok) s = await res.json();
  } catch (err) {
    // A poll that failed or ran out of time is not news: the page keeps showing
    // what it last knew rather than blanking itself.
  }
  finally { clearTimeout(deadline); inFlight = false; }
  if (s) {
    state = s;
    const sig = signature(s);
    if (sig !== lastSig) {
      // Never rebuild a panel underneath someone who is typing or dragging, but
      // do not record it as drawn either: the next refresh has to try again, or a
      // pending approval card can stay invisible for ever. A render held back
      // here is painted as soon as the control is released (releaseSlider and
      // focusout above).
      if (!inUse() && !aboutAnimating) {
        lastSig = sig;
        render(s);
      } else {
        deferredRender = true;
      }
    } else if (deferredRender && !inUse() && !aboutAnimating) {
      deferredRender = false;
      lastSig = sig;
      render(s);
    } else {
      updateStats(s);
    }
  }
  if (pendingRefresh) { pendingRefresh = false; refresh(); }
}

$('about').onclick = () => toggleAbout();
$('quit').onclick = () => postJSON('/api/quit', {});
window.addEventListener('focus', () => refresh(true));
window.addEventListener('scroll', () => { postPermRect(); postAboutIcon(); }, {passive:true});
document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(true); });
refresh(true);
