// What a person can do with a page taller than its window. Two separate facts:
// how much is below the fold, and whether the scroller is allowed to move. The
// tool's own scroll action is not evidence of the second - it moves a page whose
// overflow is hidden - so the overflow property decides, and the scroll action is
// recorded only as what the browser can do programmatically.
const num = v => Math.round(v * 100) / 100;
const doc = document.documentElement;
const before = { y: Math.round(window.scrollY * 100) / 100, top: Math.round(doc.scrollTop * 100) / 100 };
const overflowY = html => { const cs = getComputedStyle(html); return cs.overflowY; };
const content = doc.scrollHeight;
const client = doc.clientHeight;
const panel = document.querySelector('.panel:not([hidden])') || document.querySelector('.panel');
const rows = panel ? panel.querySelectorAll(':scope > *') : [];
const last = rows.length ? rows[rows.length - 1] : (panel || null);
const rect = el => { const r = el.getBoundingClientRect(); return { x: num(r.left), y: num(r.top), w: num(r.width), h: num(r.height) }; };
return JSON.stringify({
  document: { scrollHeight: content, clientHeight: client,
              maxScrollY: Math.max(0, content - client), scrollY: before.y,
              scrollingElement: document.scrollingElement ? document.scrollingElement.tagName : null },
  overflowY: { html: overflowY(doc), body: overflowY(document.body) },
  app: (() => { const a = document.querySelector('.app'); return a ? rect(a) : null; })(),
  panel: panel ? { id: panel.id, box: rect(panel), children: rows.length } : null,
  lastElement: last ? { tag: last.tagName.toLowerCase(), cls: last.className, box: rect(last) } : null
});
