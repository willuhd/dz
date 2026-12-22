// Every border the stylesheet asks to be half a pixel, with where it lands.
//
// The computed style cannot be used to find these: at devicePixelRatio 1 a
// 0.5 px border is already computed as 1 px, which is the whole point of the
// measurement. So the rules themselves are read - the declared 0.5 is the
// claim, the PNG is the answer - and each matching element is reported at the
// position the picture can be sampled at.
const num = v => Math.round(v * 100) / 100;
const HALF = /(^|[^\d.])\.5px/;
const out = [];
const skipped = [];
const seen = {};
// A border can only be measured against a flat backdrop: if the element paints
// its own background the pixel run below the edge is the background, not the
// border, and the thickness would come out as whatever the box is tall.
const transparent = c => /^rgba\(0, 0, 0, 0\)$/.test(c) || /\/\s*0\)$/.test(c) ||
                         /transparent/.test(c);

function scan(rules) {
  for (const rule of rules) {
    if (out.length >= 6) return;
    if (rule.cssRules && rule.cssRules.length) { scan(rule.cssRules); continue; }
    const style = rule.style;
    if (!style) continue;
    const longhand = style.getPropertyValue('border-top-width') || '';
    const shorthand = style.getPropertyValue('border-top') || style.getPropertyValue('border') || '';
    if (!HALF.test(longhand) && !HALF.test(shorthand)) continue;
    const styleName = style.getPropertyValue('border-top-style') ||
                      style.getPropertyValue('border-style') || '';
    if (styleName === 'none') continue;
    let nodes = [];
    try { nodes = [...document.querySelectorAll(rule.selectorText || '')]; } catch (e) { continue; }
    for (const el of nodes) {
      if (out.length >= 6) return;
      const r = el.getBoundingClientRect();
      if (r.width < 8 || r.height < 2 || r.top < 0) continue;
      const key = (rule.selectorText || '?') + '|' + Math.round(r.top) + '|' + Math.round(r.left);
      if (seen[key]) continue;
      seen[key] = 1;
      const cs = getComputedStyle(el);
      if (!transparent(cs.backgroundColor) && cs.borderTopColor === cs.backgroundColor) {
        skipped.push({ selector: rule.selectorText, cls: el.className,
                       why: "the border colour equals the element's own background, so there " +
                            "is nothing to see in the PNG" });
        continue;
      }
      out.push({
        selector: rule.selectorText,
        declared: (HALF.exec(longhand) || HALF.exec(shorthand) || ['', '', '0.5px'])[0].trim(),
        declaredPx: parseFloat((HALF.exec(longhand) || HALF.exec(shorthand) || ['', '', '0.5px'])[2] || 0.5),
        computedBorderTop: cs.borderTopWidth,
        color: cs.borderTopColor,
        tag: el.tagName.toLowerCase(),
        cls: String(el.className || '').split(' ').filter(Boolean).slice(0, 2).join('.'),
        cssTop: num(r.top),
        cssLeft: num(r.left),
        cssWidth: num(r.width)
      });
    }
  }
}

for (const sheet of document.styleSheets) {
  try { scan(sheet.cssRules); } catch (e) { /* cross-origin sheet: not ours */ }
}
return JSON.stringify({ count: out.length, items: out, skipped: skipped });
