/* UseUI site — motion and interactions. No dependencies. */
(() => {
  document.documentElement.classList.remove("no-js");
  const reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  const $ = (s, el = document) => el.querySelector(s);
  const $$ = (s, el = document) => [...el.querySelectorAll(s)];
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  /* ─── Nav state ─── */
  const nav = $("[data-nav]");
  const onScroll = () => nav.classList.toggle("is-scrolled", window.scrollY > 12);
  onScroll();
  window.addEventListener("scroll", onScroll, { passive: true });

  /* ─── Reveal on scroll ─── */
  const revealIO = new IntersectionObserver(
    (entries) => entries.forEach((e) => {
      if (e.isIntersecting) { e.target.classList.add("is-in"); revealIO.unobserve(e.target); }
    }),
    { rootMargin: "0px 0px -8% 0px", threshold: 0.12 }
  );
  $$("[data-reveal]").forEach((el) => revealIO.observe(el));

  /* Visibility helper: resolves `await gate()` only while the element is on screen. */
  function visibilityGate(el) {
    let visible = false;
    let waiters = [];
    new IntersectionObserver(([e]) => {
      visible = e.isIntersecting;
      if (visible) { waiters.forEach((w) => w()); waiters = []; }
    }, { threshold: 0.2 }).observe(el);
    return () => (visible ? Promise.resolve() : new Promise((r) => waiters.push(r)));
  }

  /* ─── Hero stage ─── */
  const wrap = $("[data-stage-wrap]");
  const stage = $("[data-stage]");
  const fit = () => stage.style.setProperty("--s", wrap.clientWidth / 1120);
  new ResizeObserver(fit).observe(wrap);
  fit();

  const agent = $("[data-agent]");
  const intent = $("[data-intent]");
  const ripple = $("[data-ripple]");
  const island = $("[data-island]");
  const islandLabel = $("[data-island-label]");
  const receipt = $("[data-receipt]");
  const okBanner = $("[data-ok]");
  const submit = $('[data-fld="submit"]');
  const fields = {
    client: ["Kora Logistics", "Setting client"],
    no: ["INV-2041", "Setting invoice number"],
    due: ["15 Dec 2026", "Setting due date"],
    amount: ["4,800.00", "Setting amount"],
  };
  const pos = { x: 260, y: 420 };

  // Position in stage coordinates, independent of the current scale.
  function stagePoint(el, fx = 0.5, fy = 0.5) {
    const s = wrap.clientWidth / 1120;
    const a = stage.getBoundingClientRect();
    const b = el.getBoundingClientRect();
    return { x: (b.left - a.left + b.width * fx) / s, y: (b.top - a.top + b.height * fy) / s };
  }

  function setPointer(p) {
    pos.x = p.x; pos.y = p.y;
    agent.style.transform = `translate(${p.x}px, ${p.y}px)`;
  }

  // Curved "signature arc" between two points, mirroring the runtime's cursor physics.
  function moveTo(to) {
    const from = { ...pos };
    const dx = to.x - from.x, dy = to.y - from.y;
    const dist = Math.hypot(dx, dy);
    const dur = Math.min(820, 380 + dist * 0.9);
    const bend = Math.min(80, dist * 0.22);
    const nx = -dy / (dist || 1), ny = dx / (dist || 1);
    const c1 = { x: from.x + dx * 0.25 + nx * bend, y: from.y + dy * 0.25 + ny * bend };
    const c2 = { x: from.x + dx * 0.75 + nx * bend * 0.6, y: from.y + dy * 0.75 + ny * bend * 0.6 };
    const ease = (t) => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);
    return new Promise((resolve) => {
      const t0 = performance.now();
      const step = (now) => {
        const t = ease(Math.min(1, (now - t0) / dur));
        const u = 1 - t;
        setPointer({
          x: u * u * u * from.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * to.x,
          y: u * u * u * from.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * to.y,
        });
        if (t < 1) requestAnimationFrame(step); else resolve();
      };
      requestAnimationFrame(step);
    });
  }

  function swapText(el, text) {
    if (el.textContent === text) return;
    el.textContent = text;
    el.classList.remove("swap"); void el.offsetWidth; el.classList.add("swap");
  }
  function setIsland(text, state) {
    swapText(islandLabel, text);
    island.classList.toggle("is-active", state === "active");
    island.classList.toggle("is-done", state === "done");
  }
  function click(p) {
    ripple.style.left = p.x + "px"; ripple.style.top = p.y + "px";
    ripple.classList.remove("go"); void ripple.offsetWidth; ripple.classList.add("go");
  }

  function resetStage() {
    Object.keys(fields).forEach((k) => {
      const f = $(`[data-fld="${k}"]`);
      f.classList.remove("is-focus");
      $("[data-val]", f).textContent = "";
    });
    submit.classList.remove("is-done", "is-press");
    submit.firstChild.textContent = "Create invoice";
    okBanner.classList.remove("is-on");
    receipt.classList.remove("is-on");
    stage.classList.remove("is-observing");
    agent.classList.remove("is-on");
    setIsland("Idle", "idle");
  }

  function finalStage() {
    Object.entries(fields).forEach(([k, [v]]) => ($(`[data-val]`, $(`[data-fld="${k}"]`)).textContent = v));
    submit.classList.add("is-done");
    submit.firstChild.textContent = "Created";
    okBanner.classList.add("is-on");
    receipt.classList.add("is-on");
    setIsland("Invoice created", "done");
  }

  $$(".receipt li").forEach((li, i) => li.style.setProperty("--i", i));

  const heroGate = visibilityGate(wrap);

  async function heroLoop() {
    for (;;) {
      await heroGate();
      resetStage();
      await sleep(900);
      setPointer({ x: 250, y: 440 });
      agent.classList.add("is-on");
      swapText(intent, "Observing the page");
      setIsland("Observing Billing", "active");
      stage.classList.add("is-observing");
      await sleep(1500);
      stage.classList.remove("is-observing");
      setIsland("Filling invoice", "active");

      for (const [k, [value, label]] of Object.entries(fields)) {
        const f = $(`[data-fld="${k}"]`);
        const box = $(".fld__box", f);
        swapText(intent, label);
        await moveTo(stagePoint(box, 0.18, 0.6));
        f.classList.add("is-focus");
        await sleep(160);
        $("[data-val]", f).textContent = value; // setValue replaces the whole value at once
        await sleep(360);
        f.classList.remove("is-focus");
      }

      swapText(intent, "Creating invoice");
      setIsland("Creating invoice", "active");
      const p = stagePoint(submit, 0.4, 0.55);
      await moveTo(p);
      submit.classList.add("is-press");
      click(p);
      await sleep(150);
      submit.classList.remove("is-press");
      await sleep(350);
      submit.classList.add("is-done");
      submit.firstChild.textContent = "Created";
      okBanner.classList.add("is-on");
      swapText(intent, "Verified");
      await sleep(500);
      receipt.classList.add("is-on");
      setIsland("Invoice created", "done");
      await sleep(900);
      agent.classList.remove("is-on");
      await sleep(4200);
    }
  }

  /* The person keeps typing in Notes the whole time. */
  const notes = $("[data-notes]");
  const noteText =
    "Hiring\n• Two backend engineers by February\n• Close the design role\n\nLaunch\n• Draft the announcement email\n• Book the venue for the offsite\n• Send Q4 numbers to the board";
  async function notesLoop() {
    notes.innerHTML = '<h4>Q4 planning</h4><span data-typed></span><i class="caret"></i>';
    const typed = $("[data-typed]", notes);
    if (reduce) { typed.textContent = noteText; return; }
    for (;;) {
      typed.textContent = "";
      for (const ch of noteText) {
        await heroGate();
        typed.textContent += ch;
        await sleep(ch === "\n" ? 420 : 38 + Math.random() * 70);
      }
      await sleep(5000);
    }
  }

  if (reduce) { finalStage(); notesLoop(); }
  else { heroLoop(); notesLoop(); }

  /* ─── How it works: autoplaying steps ─── */
  const how = $("[data-how]");
  const tabs = $$(".how__step", how);
  const panels = $$("[data-panel]", how);
  const consoleTitle = $("[data-console-title]");
  const titles = ["observe", "act", "receipt"];
  let current = 0;
  function show(i) {
    current = i;
    tabs.forEach((t, j) => { t.classList.toggle("is-on", j === i); t.setAttribute("aria-selected", j === i); });
    panels.forEach((p, j) => p.classList.toggle("is-on", j === i));
    consoleTitle.textContent = titles[i];
  }
  tabs.forEach((t, i) => {
    t.addEventListener("click", () => show(i));
    $(".how__bar i", t).addEventListener("animationend", () => { if (current === i) show((i + 1) % tabs.length); });
  });
  how.addEventListener("pointerenter", () => how.classList.add("is-paused"));
  how.addEventListener("pointerleave", () => how.classList.remove("is-paused"));
  new IntersectionObserver(([e]) => how.classList.toggle("is-paused", !e.isIntersecting), { threshold: 0.3 }).observe(how);
  if (reduce) how.classList.add("is-paused");

  /* ─── Browser: batchRead loop ─── */
  const bx = $("[data-batch]");
  const rows = $$("[data-rows] li", bx);
  const mini = $("[data-mini]", bx);
  const foot = $("[data-batch-foot]", bx);
  const batchState = $("[data-batch-state]", bx);
  const words = ["3.1k words", "1.8k words", "6.4k words", "920 words", "4.2k words", "2.7k words"];
  const bxGate = visibilityGate(bx);

  function bxFinal() {
    rows.forEach((r, i) => { $("b", r).style.transform = "scaleX(1)"; $("em", r).textContent = words[i]; r.classList.add("done"); });
    foot.classList.add("is-on");
    batchState.textContent = "done";
  }
  async function batchLoop() {
    for (;;) {
      await bxGate();
      rows.forEach((r) => { $("b", r).style.transform = "scaleX(0)"; $("em", r).textContent = "queued"; r.classList.remove("done"); });
      foot.classList.remove("is-on");
      bx.classList.remove("is-run");
      mini.innerHTML = "";
      batchState.textContent = "6 URLs · background";
      await sleep(900);
      bx.classList.add("is-run");
      mini.innerHTML = rows.map((_, i) => `<i style="--i:${i}"></i>`).join("");
      batchState.textContent = "reading in parallel";
      await Promise.all(rows.map(async (r, i) => {
        const dur = 900 + Math.random() * 1500;
        $("em", r).textContent = "loading";
        await $("b", r).animate([{ transform: "scaleX(0)" }, { transform: "scaleX(1)" }], { duration: dur, easing: "cubic-bezier(0.23, 1, 0.32, 1)", fill: "forwards" }).finished;
        $("b", r).style.transform = "scaleX(1)";
        $("em", r).textContent = words[i];
        r.classList.add("done");
      }));
      batchState.textContent = "done";
      foot.classList.add("is-on");
      await sleep(700);
      $$("i", mini).forEach((t) => t.classList.add("out"));
      await sleep(600);
      bx.classList.remove("is-run");
      await sleep(3200);
    }
  }
  if (reduce) { bx.classList.add("is-run"); bxFinal(); } else batchLoop();

  /* ─── Visibility: Menu Bar Live Island feed ─── */
  const icons = {
    browser: '<svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="6.2" fill="none" stroke="currentColor" stroke-width="1.3"/><path d="M1.8 8h12.4M8 1.8c2 2 2 10.4 0 12.4M8 1.8c-2 2-2 10.4 0 12.4" fill="none" stroke="currentColor" stroke-width="1.3"/></svg>',
    native: '<svg viewBox="0 0 16 16"><rect x="1.8" y="2.8" width="12.4" height="10.4" rx="2" fill="none" stroke="currentColor" stroke-width="1.3"/><path d="M1.8 5.8h12.4" stroke="currentColor" stroke-width="1.3"/></svg>',
  };
  const feed = [
    ["browser", "Reading 6 pages", "batchRead · Chrome", "active"],
    ["browser", "Opening invoice form", "Background tab · Chrome", "active"],
    ["browser", "Filling invoice", "4 fields · one turn", "active"],
    ["browser", "Creating invoice", "press · expect “created”", "active"],
    ["native", "Exporting PDF", "Preview · File › Export as PDF…", "active"],
    ["native", "Choosing a folder", "Save panel · focus restored", "fg"],
    ["native", "Checking Downloads", "Finder · waitFor elementExists", "active"],
    ["native", "Session complete", "All steps confirmed", "done"],
  ];
  const statusText = { active: "running", done: "done", fg: "foreground", error: "error" };
  const list = $("[data-isl-list]");
  const islNow = $("[data-isl-now]");
  const islGate = visibilityGate($("[data-isl]"));
  function itemHTML([src, label, detail, st]) {
    return `<li><span class="pop__ico">${icons[src]}</span><span class="pop__t"><b>${label}</b><small>${detail}</small></span><span class="st st--${st}">${statusText[st]}</span></li>`;
  }
  function settle(li) {
    const tag = $(".st", li);
    if (tag.classList.contains("st--active")) { tag.className = "st st--done"; tag.textContent = "done"; }
  }
  async function islandLoop() {
    for (;;) {
      list.innerHTML = "";
      for (const entry of feed) {
        await islGate();
        if (list.firstElementChild) settle(list.firstElementChild);
        list.insertAdjacentHTML("afterbegin", itemHTML(entry));
        while (list.children.length > 6) list.lastElementChild.remove();
        swapText(islNow, entry[1]);
        await sleep(entry[3] === "done" ? 4200 : 1700);
      }
    }
  }
  if (reduce) { list.innerHTML = feed.slice(2).reverse().map((e, i) => itemHTML(i ? [e[0], e[1], e[2], e[3] === "active" ? "done" : e[3]] : e)).join(""); islNow.textContent = "Session complete"; }
  else islandLoop();

  /* ─── Evidence count-up ─── */
  const countIO = new IntersectionObserver((entries) => entries.forEach((e) => {
    if (!e.isIntersecting) return;
    countIO.unobserve(e.target);
    const el = e.target, to = +el.dataset.count;
    if (reduce || to === 0) { el.textContent = to; return; }
    const t0 = performance.now(), dur = 1400;
    const tick = (now) => {
      const t = Math.min(1, (now - t0) / dur);
      el.textContent = Math.round(to * (1 - Math.pow(1 - t, 4)));
      if (t < 1) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  }), { threshold: 0.6 });
  $$("[data-count]").forEach((el) => countIO.observe(el));

  /* ─── Install: config toggle + copy ─── */
  const cfg = $("[data-cfg]");
  const seg = $(".seg2", cfg);
  const codeEl = $("[data-cfg-code]", cfg);
  const note = $("[data-cfg-note]", cfg);
  const configs = {
    bg: { args: null, note: "Background-only authority. Every action goes through Accessibility or the browser bridge; foreground requests are refused." },
    fg: { args: ["--allow-foreground"], note: "The agent may request foreground input per call, for file pickers or canvas. UseUI checks for your input first and restores focus afterwards." },
  };
  const s = (v) => `<span class="s">"${v}"</span>`;
  function renderCfg(mode) {
    const { args, note: n } = configs[mode];
    const lines = [
      "{",
      `  ${s("mcpServers")}: {`,
      `    ${s("useui")}: {`,
      `      ${s("command")}: ${s("/Applications/UseUI.app/Contents/MacOS/useui")},`,
      ...(args ? [`<span class="hl">      ${s("args")}: [${s(args[0])}],</span>`] : []),
      `      ${s("env")}: {`,
      `        ${s("USEUI_VISUAL_FEEDBACK")}: ${s("1")},`,
      `        ${s("USEUI_LIVE_PREVIEW")}: ${s("1")}`,
      "      }",
      "    }",
      "  }",
      "}",
    ];
    codeEl.innerHTML = lines.join("\n");
    note.textContent = n;
    cfg.dataset.mode = mode;
  }
  function moveSeg(btn) {
    seg.style.setProperty("--x", btn.offsetLeft + "px");
    seg.style.setProperty("--w", btn.offsetWidth + "px");
  }
  $$("button", seg).forEach((b) => b.addEventListener("click", () => {
    $$("button", seg).forEach((o) => { o.classList.toggle("is-on", o === b); o.setAttribute("aria-checked", o === b); });
    moveSeg(b);
    renderCfg(b.dataset.mode);
  }));
  renderCfg("bg");
  const fitSeg = () => moveSeg($("button.is-on", seg));
  document.fonts?.ready.then(fitSeg);
  window.addEventListener("resize", fitSeg);
  fitSeg();

  const copyBtn = $("[data-copy]", cfg);
  const copyLabel = $("[data-copy-label]", cfg);
  let copyTimer;
  copyBtn.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(codeEl.textContent);
      copyLabel.textContent = "Copied";
    } catch {
      copyLabel.textContent = "Select and copy";
    }
    copyBtn.classList.add("is-done");
    clearTimeout(copyTimer);
    copyTimer = setTimeout(() => { copyLabel.textContent = "Copy"; copyBtn.classList.remove("is-done"); }, 1800);
  });
})();
