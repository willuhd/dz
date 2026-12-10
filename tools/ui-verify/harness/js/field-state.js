// The slider/number pair D3 is about, plus the draft the Apply path reads.
//
// The pair is located by the row's own label, not by an attribute: the candidate
// rewrite dropped `data-key`, and a probe that silently measured nothing because
// an attribute disappeared would read as a page failure rather than a probe that
// could not find its control. `foundBy` says which route worked.
window.__DZPANEL = window.__DZPANEL || '#panel-settings';
const num = v => Math.round(v * 100) / 100;
const key = String(window.__DZKEY || '');
const want = key.toLowerCase().replace(/[^a-z]/g, '');
const panel = document.querySelector(window.__DZPANEL);
const out = { key: key, panel: window.__DZPANEL, foundBy: null, rowLabel: null,
              slider: { present: false }, number: { present: false },
              draft: { value: null }, documentFocused: document.hasFocus() };
if (panel) {
  let row = null;
  let range = panel.querySelector('input[type=range][data-key="' + key + '"]');
  let number = panel.querySelector('input[type=number][data-key="' + key + '"]');
  if (range && number) {
    row = range.closest('.field') || range.parentElement;
    out.foundBy = 'data-key';
  }
  if (!row) {
    for (const field of panel.querySelectorAll('.field')) {
      const label = field.querySelector('.label');
      const text = String(label ? label.textContent : '').toLowerCase().replace(/[^a-z]/g, '');
      if (text && text === want) { row = field; out.foundBy = 'label'; break; }
    }
  }
  if (row) {
    const label = row.querySelector('.label');
    out.rowLabel = String(label ? label.textContent : '').trim();
    range = row.querySelector('input[type=range]');
    number = row.querySelector('input[type=number]');
    const numbers = [...panel.querySelectorAll('input[type=number]')];
    const pick = (el, extra) => {
      if (!el) return { present: false };
      const base = { present: true, min: el.min, max: el.max, step: el.step, value: el.value,
                     disabled: el.disabled, focused: document.activeElement === el };
      return Object.assign(base, extra ? extra(el) : {});
    };
    out.slider = pick(range);
    out.number = pick(number, el => ({ indexAmongNumbers: numbers.indexOf(el) }));
  }
}
try {
  if (typeof draft !== 'undefined' && draft && draft.settings) {
    out.draft = { value: draft.settings[out.key] === undefined ? null : draft.settings[out.key] };
  }
} catch (e) {
  out.draft = { error: String(e) };
}
return JSON.stringify(out);
