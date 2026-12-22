// Records a control's computed styles at the instant a real press lands, and on
// every frame after it. :active exists only between mousedown and mouseup, so a
// screenshot cannot catch it - the mousedown itself has to do the measuring.
// window.__DZSEL is the selector, set by the caller.
const el = document.querySelector(window.__DZSEL);
window.__DZPRESS = { selector: window.__DZSEL, present: !!el, samples: [], frames: 0, errors: [] };
if (!el) return JSON.stringify(window.__DZPRESS);
const PROPS = ['background-color','background-image','color','opacity','box-shadow',
               'outline-style','outline-width','outline-color','outline-offset',
               'border-top-color','border-top-width','border-bottom-color'];
const snap = when => {
  try {
    const cs = getComputedStyle(el);
    const styles = {};
    for (const p of PROPS) styles[p] = cs.getPropertyValue(p);
    window.__DZPRESS.samples.push({
      when: when,
      matched: { hover: el.matches(':hover'), focus: el.matches(':focus'),
                 focusVisible: el.matches(':focus-visible'), active: el.matches(':active') },
      styles: styles
    });
  } catch (e) { window.__DZPRESS.errors.push(String(e)); }
};
for (const t of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
  document.addEventListener(t, () => snap('event:' + t), true);
}
snap('before');
let n = 0;
const tick = () => { snap('frame'); if (++n < 20) requestAnimationFrame(tick); };
requestAnimationFrame(tick);
return JSON.stringify({ installed: true, selector: window.__DZSEL });
