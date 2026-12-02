/* LCP site: plays the hero demo and shows the floating download button.
   No dependencies, storage or network requests. Without this file the demo
   shows one step in its finished state and the floating button stays hidden. */
(() => {
  "use strict";

  // For each step: [milliseconds into the step, data-phase]. null is the
  // finished state, which is also the CSS default.
  const PHASES = {
    record: [[0, "idle"], [1400, null]],
    transcribe: [[0, "idle"], [900, "working"], [2800, null]],
    ask: [[0, "empty"], [500, "asked"], [1300, "thinking"], [2600, "typing"]],
    cite: [[0, "closed"], [1500, null]],
    share: [[0, "closed"], [600, null]],
  };
  const RECORD_START_MS = 1400;
  const TYPE_START_MS = 2600;
  const MS_PER_CHAR = 16;
  const FINISHED_TIMER_SECONDS = 8;
  const MAX_FRAME_MS = 100;

  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");

  function phaseAt(step, elapsed) {
    let phase = null;
    for (const [at, name] of PHASES[step] || []) {
      if (elapsed >= at) phase = name;
    }
    return phase;
  }

  function formatTimer(seconds) {
    const minutes = String(Math.floor(seconds / 60)).padStart(2, "0");
    return "Recording · " + minutes + ":" + String(seconds % 60).padStart(2, "0");
  }

  function initDemo(root) {
    const buttons = Array.from(root.querySelectorAll(".step[data-step]"));
    const toggle = root.querySelector(".demo-toggle");
    const captions = root.querySelector(".captions");
    const timer = root.querySelector("[data-timer]");
    const answer = root.querySelector("[data-type]");
    if (buttons.length === 0 || !toggle || !captions) return;

    const order = buttons.map((button) => button.dataset.step);
    const fullAnswer = answer ? answer.textContent : "";
    let index = 0;
    let elapsed = 0;
    let playing = !reducedMotion.matches;
    let onScreen = true;
    let frame = 0;
    let lastTime = 0;

    const durationOf = (i) => Number(buttons[i].dataset.duration) || 6000;

    function setText(element, text) {
      if (element && element.textContent !== text) element.textContent = text;
    }

    // finished: show the step's end state instead of the frame at `elapsed`.
    function render(finished) {
      const step = order[index];
      let phase = finished ? null : phaseAt(step, elapsed);

      let answerText = fullAnswer;
      if (step === "ask" && phase === "typing") {
        const chars = Math.max(0, Math.floor((elapsed - TYPE_START_MS) / MS_PER_CHAR));
        answerText = fullAnswer.slice(0, chars);
        if (chars >= fullAnswer.length) phase = null;
      }
      setText(answer, answerText);

      const seconds = step === "record" && !finished
        ? Math.max(0, Math.floor((elapsed - RECORD_START_MS) / 1000))
        : FINISHED_TIMER_SECONDS;
      setText(timer, formatTimer(seconds));

      if (phase) root.dataset.phase = phase;
      else delete root.dataset.phase;

      const progress = finished ? 1 : Math.min(1, elapsed / durationOf(index));
      buttons.forEach((button, i) => {
        button.setAttribute("aria-pressed", String(i === index));
        button.style.setProperty("--p", i === index ? progress.toFixed(3) : "0");
      });
    }

    function show(i, announce) {
      index = (i + order.length) % order.length;
      elapsed = 0;
      root.dataset.step = order[index];
      captions.setAttribute("aria-live", announce ? "polite" : "off");
      render(!playing);
    }

    function tick(now) {
      frame = 0;
      elapsed += lastTime ? Math.min(now - lastTime, MAX_FRAME_MS) : 0;
      lastTime = now;
      if (elapsed >= durationOf(index)) show(index + 1, false);
      else render(false);
      schedule();
    }

    function schedule() {
      if (playing && onScreen && !document.hidden && !frame) frame = requestAnimationFrame(tick);
    }

    function halt() {
      if (frame) cancelAnimationFrame(frame);
      frame = 0;
      lastTime = 0;
    }

    function setPlaying(next) {
      playing = next;
      toggle.textContent = playing ? "Pause" : "Play";
      toggle.setAttribute("aria-label", playing ? "Pause demo" : "Play demo");
      root.classList.toggle("is-paused", !playing);
      if (playing) schedule();
      else halt();
    }

    buttons.forEach((button, i) => {
      button.addEventListener("click", () => {
        show(i, true);
        schedule();
      });
    });

    toggle.addEventListener("click", () => setPlaying(!playing));

    document.addEventListener("visibilitychange", () => {
      if (document.hidden) halt();
      else schedule();
    });

    reducedMotion.addEventListener("change", (event) => {
      if (event.matches) setPlaying(false);
    });

    if ("IntersectionObserver" in window) {
      new IntersectionObserver(([entry]) => {
        onScreen = entry.isIntersecting;
        if (onScreen) schedule();
        else halt();
      }).observe(root);
    }

    root.classList.add("is-live");
    setPlaying(playing);
    show(0, false);
  }

  function initFloatingButton() {
    const button = document.querySelector(".float-cta");
    const anchor = document.getElementById("hero-cta");
    if (!button || !anchor || !("IntersectionObserver" in window)) return;
    new IntersectionObserver(([entry]) => {
      button.classList.toggle("is-shown", !entry.isIntersecting && entry.boundingClientRect.top < 0);
    }).observe(anchor);
  }

  const demo = document.getElementById("demo");
  if (demo) initDemo(demo);
  initFloatingButton();
})();
