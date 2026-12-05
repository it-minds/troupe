// The home page's script, all of it optional: the page reads, switches theme and mode
// (radio inputs, read by themes.css with :has()) and shows its paused replay without it.
// With it: the choice of theme and mode is remembered, the copy buttons work, and the
// replay plays once unless the reader asked for reduced motion.
//
// Loaded right after the lighting board, so the remembered choice is in place before the
// rest of the page is drawn.
(function () {
  var KEYS = { theme: "troupe.home.theme", mode: "troupe.home.mode" };

  function store(key, value) {
    try { localStorage.setItem(key, value); } catch (e) { /* private mode: not remembered */ }
  }
  function stored(key) {
    try { return localStorage.getItem(key); } catch (e) { return null; }
  }

  ["theme", "mode"].forEach(function (name) {
    var value = stored(KEYS[name]);
    var input = value && document.getElementById(name + "-" + value);
    if (input) input.checked = true;
    document.querySelectorAll('input[name="' + name + '"]').forEach(function (radio) {
      radio.addEventListener("change", function () { if (radio.checked) store(KEYS[name], radio.value); });
    });
  });

  document.addEventListener("DOMContentLoaded", function () {
    // Copy: the command exactly as the quick start has it.
    document.querySelectorAll(".copy").forEach(function (button) {
      var code = button.closest(".cmd-head").nextElementSibling.querySelector("code");
      if (!code || !navigator.clipboard) return;
      button.hidden = false;
      button.addEventListener("click", function () {
        navigator.clipboard.writeText(code.textContent).then(function () {
          button.textContent = "Copied";
          setTimeout(function () { button.textContent = "Copy"; }, 1600);
        });
      });
    });

    // The replay: each played event in log order, then the pause (the refusal, or an
    // approval in a recording without one), which stays.
    var stage = document.getElementById("stage");
    var steps = stage ? Array.prototype.slice.call(stage.querySelectorAll("[data-step]")) : [];
    var button = stage && stage.querySelector(".replay");
    var still = window.matchMedia("(prefers-reduced-motion: reduce)");
    if (!steps.length || !button || still.matches) return;

    var beat = parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--dur-wake")) || 700;
    var timers = [];
    function play() {
      timers.forEach(clearTimeout);
      timers = [];
      stage.classList.add("replaying");
      steps.forEach(function (step) { step.classList.remove("shown"); });
      steps.forEach(function (step, i) {
        timers.push(setTimeout(function () { step.classList.add("shown"); }, beat * (i + 1)));
      });
    }
    button.hidden = false;
    button.addEventListener("click", play);
    still.addEventListener("change", function () {
      if (!still.matches) return;
      timers.forEach(clearTimeout);
      steps.forEach(function (step) { step.classList.add("shown"); });
    });
    play();
  });
})();
