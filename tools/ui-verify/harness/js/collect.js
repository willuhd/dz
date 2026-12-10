// Collector. Returns one JSON string; every number is rounded so two runs on the
// same source serialise identically.
//
// Panel-relative slots are resolved *within* the active panel element, not with
// a comma-joined selector: "#a:not([hidden]),#b:not([hidden]) .row" matches
// "#a" itself, because the descendant combinator only binds to the last item.
// That mistake makes every row slot silently report the panel's own box.
const num = v => Math.round(v * 100) / 100;
const mnum = v => Math.round(v * 10000) / 10000;
const normTransform = v => {
  if (!v) return v;
  const m = /^matrix(3d)?\(([^)]*)\)$/.exec(v);
  if (!m) return v;
  const parts = m[2].split(',').map(s => mnum(Number(s)));
  return (m[1] ? 'matrix3d(' : 'matrix(') + parts.join(', ') + ')';
};
const STYLES = ['display','visibility','opacity','color','background-color','font-family',
  'font-size','font-weight','letter-spacing','line-height','padding-top','padding-right',
  'padding-bottom','padding-left','margin-top','margin-bottom','border-radius',
  'transform','transition-property','transition-duration','transition-timing-function'];

// The active panel is the one that is actually laid out: in about mode all three
// are display:none through body.about, so the honest answer there is "none".
const PANEL_IDS = ['panel-agents', 'panel-remote', 'panel-settings'];
const panel = PANEL_IDS.map(id => document.getElementById(id))
  .find(n => n && !n.hidden && getComputedStyle(n).display !== 'none') || null;
const within = sel => (panel ? panel.querySelector(sel) : null);
const rows = () => (panel ? panel.querySelectorAll('.row') : []);

// [name, absolute selector] slots
const ABSOLUTE = [
  ['app', '.app'],
  ['head', '.head'],
  ['mark', '#about'],
  ['tabs', '.tabs'],
  ['quit', '#quit'],
  ['permsCard', '#perms .perm'],
  ['permsIcon', '#perms .perm img'],
  ['permsActions', '#perms .perm-actions'],
  ['panelAgents', '#panel-agents'],
  ['panelRemote', '#panel-remote'],
  ['panelSettings', '#panel-settings'],
  ['aboutInline', '#about-inline'],
  ['aboutRow', '#about-inline .about-row'],
  ['aboutIcon', '#about-icon'],
  ['aboutName', '#about-name'],
  ['aboutMeta', '#about-meta']
];
// [name, selector inside the active panel] slots
const INSIDE = [
  ['actionsRow', '.actions-row'],
  ['firstRow', '.row'],
  ['empty', '.empty'],
  ['card', '.card'],
  ['stat', '.stat'],
  ['field', '.field'],
  ['displays', '.displays'],
  ['editor', '.editor'],
  ['button', 'button'],
  ['primary', '.primary'],
  ['destructive', '.destructive'],
  ['leaseTitle', '.title'],
  ['leaseAppName', '.title .app'],
  ['leaseWindowTitle', '.row .sub'],
  ['paritySub', '.field .sub']
];

function grab(el) {
  if (!el) return { present: false };
  const r = el.getBoundingClientRect();
  const cs = getComputedStyle(el);
  const styles = {};
  for (const p of STYLES) {
    styles[p] = p === 'transform' ? normTransform(cs.getPropertyValue(p)) : cs.getPropertyValue(p);
  }
  return {
    present: true,
    rect: { x: num(r.left), y: num(r.top), w: num(r.width), h: num(r.height) },
    // scrollWidth > clientWidth is the page saying "this text is cut off", which
    // is the only honest way to judge a clipping decision like D10.
    overflow: { scrollW: el.scrollWidth, clientW: el.clientWidth,
                scrollH: el.scrollHeight, clientH: el.clientHeight,
                clipped: el.scrollWidth > el.clientWidth + 1 },
    styles: styles,
    text: (el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 80)
  };
}

const elements = {};
for (const [name, sel] of ABSOLUTE) elements[name] = grab(document.querySelector(sel));
for (const [name, sel] of INSIDE) elements[name] = grab(within(sel));
elements.lastRow = grab(rows().length ? rows()[rows().length - 1] : null);
elements.activePanel = grab(panel);

// A slot inside a panel must never resolve to the panel itself; if it ever does,
// the number is a lie and the run should say so rather than file it.
const panelBox = elements.activePanel.rect;
for (const [name] of INSIDE) {
  if (panel && panelBox && panelBox.w > 0 && elements[name].present
      && elements[name].rect.w === panelBox.w && elements[name].rect.h === panelBox.h
      && elements[name].rect.x === panelBox.x && elements[name].rect.y === panelBox.y) {
    elements[name].suspect = 'same box as the panel';
  }
}

const app = document.querySelector('.app');
const appRect = app ? app.getBoundingClientRect() : null;
const anims = document.getAnimations().map(a => ({
  kind: a.constructor.name,
  property: a.transitionProperty || null,
  target: a.effect && a.effect.target && a.effect.target.id ? '#' + a.effect.target.id
        : (a.effect && a.effect.target && a.effect.target.className ? String(a.effect.target.className).split(' ')[0] : null),
  duration: a.effect ? a.effect.getTiming().duration : null,
  delay: a.effect ? (a.effect.getTiming().delay || 0) : null,
  easing: a.effect ? a.effect.getTiming().easing : null,
  playState: a.playState
}));
const selectedTab = document.querySelector('.tabs [aria-selected="true"]');
return JSON.stringify({
  innerWidth: innerWidth,
  innerHeight: innerHeight,
  dpr: devicePixelRatio,
  colorScheme: matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light',
  app: appRect ? { x: num(appRect.left), y: num(appRect.top), w: num(appRect.width), h: num(appRect.height) } : null,
  appHeightCeil: appRect ? Math.ceil(appRect.height) : 0,
  docScrollHeight: document.documentElement.scrollHeight,
  activePanelId: panel ? panel.id : null,
  bodyClass: document.body.className,
  tabSelected: selectedTab ? selectedTab.getAttribute('data-tab') : null,
  rowCount: rows().length,
  elements: elements,
  animationsAtCapture: anims,
  pageErrors: (window.__DZREK ? window.__DZREK.errors : []).slice(0, 12)
});
