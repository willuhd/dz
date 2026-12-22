// Records the about toggle frame by frame, in both directions.
// Sampling starts BEFORE the click, so frame 0 is the untouched panel and every
// later sample is that many milliseconds into the change.
// Wrapped in an async IIFE: evaluate_javascript awaits the returned promise.
return (async () => {
const num = v => Math.round(v * 10000) / 10000;
const norm = v => {
  if (!v) return v;
  const m = /^matrix(3d)?\(([^)]*)\)$/.exec(v);
  if (!m) return v;
  return (m[1] ? 'matrix3d(' : 'matrix(') + m[2].split(',').map(s => num(Number(s))).join(', ') + ')';
};
const docStart = window.__DZREK ? window.__DZREK.t0 : 0;
const inventory = () => document.getAnimations().map(a => ({
  kind: a.constructor.name,
  property: a.transitionProperty || null,
  target: a.effect && a.effect.target && a.effect.target.id ? '#' + a.effect.target.id
        : (a.effect && a.effect.target && a.effect.target.className ? String(a.effect.target.className).split(' ')[0] : null),
  duration: a.effect ? a.effect.getTiming().duration : null,
  delay: a.effect ? (a.effect.getTiming().delay || 0) : null,
  easing: a.effect ? a.effect.getTiming().easing : null,
  playState: a.playState
}));
const pick = () => {
  const n = document.getElementById('about-name');
  const a = document.querySelector('#actions');
  const i = document.querySelector('#about-inline .about-icon');
  const m = document.querySelector('#about-inline .about-meta');
  const r = n ? n.getBoundingClientRect() : null;
  const now = performance.now();
  return {
    tDoc: Math.round((now - docStart) * 10) / 10,
    name: n ? norm(getComputedStyle(n).transform) : null,
    nameRect: r ? { x: Math.round(r.left * 100) / 100, y: Math.round(r.top * 100) / 100,
                    w: Math.round(r.width * 100) / 100, h: Math.round(r.height * 100) / 100 } : null,
    actions: a ? getComputedStyle(a).opacity : null,
    quit: (() => { const q = document.querySelector('#quit'); return q ? getComputedStyle(q).opacity : null; })(),
    icon: i ? getComputedStyle(i).opacity : null,
    meta: m ? getComputedStyle(m).opacity : null,
    about: document.body.classList.contains('about')
  };
};
// The corner's glyph box as if it showed "dz": the flight's landing target,
// measured the way the page measures it (Range over the text, not the button).
const cornerTextBox = () => {
  const mark = document.getElementById('about');
  if (!mark) return null;
  const saved = mark.innerHTML;
  mark.innerHTML = 'dz';
  const range = document.createRange();
  range.selectNodeContents(mark);
  const r = range.getBoundingClientRect();
  mark.innerHTML = saved;
  return { x: Math.round(r.left * 100) / 100, y: Math.round(r.top * 100) / 100,
           w: Math.round(r.width * 100) / 100, h: Math.round(r.height * 100) / 100 };
};
const run = (bucket, ms, clickFirst) => new Promise(resolve => {
  const t0 = performance.now();
  let clicked = false;
  const tick = () => {
    if (clickFirst && !clicked) {
      clicked = true;
      bucket.clickAtDoc = Math.round((performance.now() - docStart) * 10) / 10;
      document.getElementById('about').click();
    }
    bucket.samples.push(pick());
    if (!bucket.animsFirstFrame && document.getAnimations().length > 0) {
      bucket.animsFirstFrame = inventory();
    }
    if (performance.now() - t0 < ms) requestAnimationFrame(tick);
    else { bucket.animsAtEnd = inventory(); resolve(); }
  };
  requestAnimationFrame(tick);
});
const R = {
  docStart: Math.round(docStart * 10) / 10,
  heightsBefore: (window.__DZREK ? window.__DZREK.height.slice() : []),
  beforeRect: pick(),
  cornerBoxBefore: cornerTextBox(),
  in: { samples: [] },
  out: { samples: [] }
};
await run(R.in, 640, true);
await new Promise(r => setTimeout(r, 200));
R.out.clickAtDoc = Math.round((performance.now() - docStart) * 10) / 10;
document.getElementById('about').click();
await run(R.out, 640, false);
R.cornerBoxAfter = cornerTextBox();
R.landedAt = pick();
R.heightsAfter = (window.__DZREK ? window.__DZREK.height.slice() : []);
R.errors = (window.__DZREK ? window.__DZREK.errors.slice() : []);
return JSON.stringify(R);
})();