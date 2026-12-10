// The fallback: set the found number input's value and fire the one event the
// page listens for. Recorded as a fallback, never as a keystroke.
window.__DZPANEL = window.__DZPANEL || '#panel-settings';
const key = String(window.__DZKEY || '');
const want = key.toLowerCase().replace(/[^a-z]/g, '');
const panel = document.querySelector(window.__DZPANEL);
if (!panel) return 0;
let number = panel.querySelector('input[type=number][data-key="' + key + '"]');
if (!number) {
  for (const field of panel.querySelectorAll('.field')) {
    const label = field.querySelector('.label');
    const text = String(label ? label.textContent : '').toLowerCase().replace(/[^a-z]/g, '');
    if (text && text === want) { number = field.querySelector('input[type=number]'); break; }
  }
}
if (!number) return 0;
number.value = String(window.__DZSET_VALUE);
number.dispatchEvent(new Event('input', { bubbles: true }));
return 1;
