// Freezes the about toggle at a fixed point in time.
//
// Two clocks have to stop, not one:
//  - CSS transitions, through WebKit's own animation objects (pause + currentTime),
//    so the recorded value and the pixels are the same frame of the real animation;
//  - the page's own timers, because toggleAbout() swaps the corner wordmark for a
//    chevron on a 150 ms setTimeout. A screenshot takes longer than that to
//    arrive, so without this the picture would show a frame that never existed.
// Only short timers are held, and the page is discarded after the shot.
// __DZFREEZE_MS is prepended by harness.py.
return (async () => {
const FROZEN_AT = window.__DZFREEZE_MS || 120;
const num = v => Math.round(v * 10000) / 10000;
const norm = v => {
  if (!v) return v;
  const m = /^matrix(3d)?\(([^)]*)\)$/.exec(v);
  if (!m) return v;
  return (m[1] ? 'matrix3d(' : 'matrix(') + m[2].split(',').map(s => num(Number(s))).join(', ') + ')';
};
const R = { frozenAtMs: FROZEN_AT, attempts: 0, holdFrames: 0, heldTimers: 0, found: [] };
const realSetTimeout = window.setTimeout;
window.setTimeout = function (fn, ms) {
  const args = Array.prototype.slice.call(arguments, 2);
  if (typeof ms === 'number' && ms <= 400) { R.heldTimers += 1; return 0; }
  return realSetTimeout.apply(window, [fn, ms].concat(args));
};
const nextFrame = () => new Promise(r => requestAnimationFrame(r));
const freezeAll = () => {
  // A transition born on a later frame would otherwise keep running while the
  // earlier ones sit still, so re-pause for a few frames and seek them all to
  // the same instant.
  for (const a of document.getAnimations()) {
    try {
      a.pause();
      a.currentTime = FROZEN_AT;
    } catch (e) {
      R.found.push({ error: String(e) });
    }
  }
};
document.getElementById('about').click();
for (let i = 0; i < 10; i++) {
  R.attempts += 1;
  if (document.getAnimations().length > 0) break;
  await nextFrame();
}
for (let i = 0; i < 3; i++) {
  freezeAll();
  R.holdFrames += 1;
  await nextFrame();
}
freezeAll();
R.found = document.getAnimations().map(a => ({
  kind: a.constructor.name,
  property: a.transitionProperty || null,
  target: a.effect && a.effect.target && a.effect.target.id ? '#' + a.effect.target.id
        : (a.effect && a.effect.target && a.effect.target.className ? String(a.effect.target.className).split(' ')[0] : null),
  duration: a.effect ? a.effect.getTiming().duration : null,
  easing: a.effect ? a.effect.getTiming().easing : null,
  currentTime: a.currentTime,
  playState: a.playState
}));
const n = document.getElementById('about-name');
const mark = document.getElementById('about');
R.nameTransform = n ? norm(getComputedStyle(n).transform) : null;
R.nameRect = n ? (() => { const r = n.getBoundingClientRect(); return { x: Math.round(r.left*100)/100, y: Math.round(r.top*100)/100, w: Math.round(r.width*100)/100, h: Math.round(r.height*100)/100 }; })() : null;
R.markVisibility = mark ? getComputedStyle(mark).visibility : null;
R.markInnerHTML = mark ? mark.innerHTML : null;
R.chrome = {
  actions: (() => { const a = document.querySelector('#actions'); return a ? getComputedStyle(a).opacity : null; })(),
  quit: (() => { const q = document.querySelector('#quit'); return q ? getComputedStyle(q).opacity : null; })(),
  icon: (() => { const i = document.querySelector('#about-inline .about-icon'); return i ? getComputedStyle(i).opacity : null; })(),
  meta: (() => { const m = document.querySelector('#about-inline .about-meta'); return m ? getComputedStyle(m).opacity : null; })()
};
R.height = (window.__DZREK ? window.__DZREK.height.slice() : []);
R.errors = (window.__DZREK ? window.__DZREK.errors.slice() : []);
return JSON.stringify(R);
})();