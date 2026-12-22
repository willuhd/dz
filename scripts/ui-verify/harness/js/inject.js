// dz-ui-harness bootstrap. Injected before the page's own script.
// It stands in for the WKWebView user content controller: the same three
// message names the native side registers, recording instead of forwarding.
// It adds no elements and no styles, so it cannot move the layout.
(function () {
  var R = window.__DZREK = {
    t0: performance.now(),
    height: [],       // dzHeight postMessage values
    perm: [],         // dzPermRect
    about: [],        // dzAboutIcon
    errors: [],
    unhandled: []
  };
  function record(list) {
    return function (body) {
      var entry = { t: Math.round((performance.now() - R.t0) * 10) / 10, v: body };
      list.push(entry);
      return true;
    };
  }
  try {
    if (!window.webkit) window.webkit = {};
    window.webkit.messageHandlers = {
      dzHeight: { postMessage: record(R.height) },
      dzPermRect: { postMessage: record(R.perm) },
      dzAboutIcon: { postMessage: record(R.about) }
    };
    R.bridgeInstalled = true;
  } catch (e) {
    R.bridgeInstalled = false;
    R.errors.push('bridge: ' + String(e));
  }
  window.addEventListener('error', function (ev) {
    R.errors.push(String(ev.message) + ' @' + String(ev.filename) + ':' + String(ev.lineno));
  });
  window.addEventListener('unhandledrejection', function (ev) {
    R.unhandled.push(String(ev.reason));
  });
})();
