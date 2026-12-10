// Scrolls as far as the page will go, then reports where the last element sits.
// Programmatic: it works even when overflow is hidden, so this measures the
// geometry of the bottom of the page, not whether a person could get there.
const num = v => Math.round(v * 100) / 100;
const doc = document.documentElement;
doc.scrollTop = doc.scrollHeight;
window.scrollTo(0, doc.scrollHeight);
const panel = document.querySelector('.panel:not([hidden])') || document.querySelector('.panel');
const rows = panel ? panel.querySelectorAll(':scope > *') : [];
const last = rows.length ? rows[rows.length - 1] : (panel || null);
const r = last ? last.getBoundingClientRect() : null;
return JSON.stringify({
  scrollY: num(window.scrollY), scrollTop: num(doc.scrollTop),
  maxScrollY: Math.max(0, doc.scrollHeight - doc.clientHeight),
  lastElement: r ? { tag: last.tagName.toLowerCase(), cls: last.className,
                     top: num(r.top), bottom: num(r.bottom), h: num(r.height) } : null,
  viewportHeight: doc.clientHeight,
  visible: r ? (r.top >= -1 && r.bottom <= doc.clientHeight + 1) : null
});
