// Reads one control the way a probe needs it: the computed properties that can
// change with :hover/:focus-visible/:active, plus whether each pseudo-class
// actually matched at the moment of reading. A style that is the same in every
// state is not evidence - the matched flags are what say the state was real.
// window.__DZSEL is the selector, set by the caller.
const num = v => Math.round(v * 100) / 100;
const el = document.querySelector(window.__DZSEL);
const PROPS = ['background-color','background-image','color','opacity','box-shadow',
               'outline-style','outline-width','outline-color','outline-offset',
               'border-top-color','border-top-width','border-bottom-color'];
if (!el) return JSON.stringify({ present: false, selector: window.__DZSEL });
const cs = getComputedStyle(el);
const styles = {};
for (const p of PROPS) styles[p] = cs.getPropertyValue(p);
const r = el.getBoundingClientRect();
return JSON.stringify({
  present: true,
  selector: window.__DZSEL,
  tag: el.tagName.toLowerCase(),
  label: (el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 40),
  disabled: !!el.disabled,
  rect: { x: num(r.left), y: num(r.top), w: num(r.width), h: num(r.height) },
  matched: { hover: el.matches(':hover'), focus: el.matches(':focus'),
             focusVisible: el.matches(':focus-visible'), active: el.matches(':active') },
  documentFocused: document.hasFocus(),
  styles: styles
});
