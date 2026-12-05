// The plane's pages' one script, and an optional one: the pages read, and switch theme and
// mode (radio inputs, read by themes.css with :has()), without it. With it, the choice is
// remembered from one page to the next. A file rather than inline, because this origin runs
// no inline script. Loaded right after the lighting board, so the remembered choice is in
// place before the rest of the page is drawn.
(function () {
  "use strict";

  var KEYS = { theme: "troupe.plane.theme", mode: "troupe.plane.mode" };

  function store(key, value) {
    try { localStorage.setItem(key, value); } catch (e) { /* private mode: not remembered */ }
  }
  function stored(key) {
    try { return localStorage.getItem(key); } catch (e) { return null; }
  }

  ["theme", "mode"].forEach(function (name) {
    var value = stored(KEYS[name]);
    var input = value && document.getElementById(name + "-" + value);
    if (input && input.name === name) input.checked = true;
    document.querySelectorAll('input[name="' + name + '"]').forEach(function (radio) {
      radio.addEventListener("change", function () { if (radio.checked) store(KEYS[name], radio.value); });
    });
  });
})();
