// UseUI In-Page Closed Shadow DOM Stage
// Renders UseUI's Mint (#66E9BC) / Ink (#101C2C) / Paper (#F2F7F5) choreography
// inside watched browser tabs with zero CSS leakage and zero DOM snapshot pollution.
(() => {
  const STAGE_VERSION = "1.7.0";
  if (window.__useuiStage && window.__useuiStage.version === STAGE_VERSION) {
    return;
  }

  const HOST_ID = "__useui_stage_host";
  const BRAND = {
    ink: "#101C2C",
    mint: "#66E9BC",
    paper: "#F2F7F5",
    slate: "#506173",
    amber: "#F5A623",
    coral: "#F25F5C",
  };

  const STATIONARY_TO_THINKING_MS = 680;
  const THINKING_IDLE_HIDE_MS = 300000;
  const TRAIL_POOL_SIZE = 5;

  function prefersReducedMotion() {
    return Boolean(window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches);
  }

  function isVisible() {
    return document.visibilityState === "visible";
  }

  function clamp(v, min, max) {
    return Math.max(min, Math.min(max, v));
  }

  function trimPrompt(text, maxLen = 46) {
    if (typeof text !== "string") return "";
    const clean = text.replace(/\s+/g, " ").trim();
    if (!clean) return "";
    return clean.length > maxLen ? clean.slice(0, maxLen - 1) + "…" : clean;
  }

  // Cubic Bezier evaluation for organic curved cursor paths.
  function bezierPoint(p0, p1, p2, p3, t) {
    const u = 1 - t;
    const tt = t * t;
    const uu = u * u;
    const uuu = uu * u;
    const ttt = tt * t;
    return {
      x: uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x,
      y: uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y,
    };
  }

  function bezierTangent(p0, p1, p2, p3, t) {
    const u = 1 - t;
    return {
      x: 3 * u * u * (p1.x - p0.x) + 6 * u * t * (p2.x - p1.x) + 3 * t * t * (p3.x - p2.x),
      y: 3 * u * u * (p1.y - p0.y) + 6 * u * t * (p2.y - p1.y) + 3 * t * t * (p3.y - p2.y),
    };
  }

  function easeInOutCubic(t) {
    return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
  }

  // Fitts's Law inspired adaptive duration: fast on short hops, trackable on long sweeps.
  function fittsDuration(from, to) {
    const dist = Math.hypot(to.x - from.x, to.y - from.y);
    if (dist < 14) return 75;
    return Math.round(clamp(95 + 34 * Math.log2(1 + dist / 40), 110, 240));
  }

  function createStageDom() {
    const existing = document.getElementById(HOST_ID);
    if (existing) existing.remove();

    const host = document.createElement("div");
    host.id = HOST_ID;
    host.setAttribute("data-useui-ignore", "true");
    host.setAttribute("aria-hidden", "true");
    host.style.cssText =
      "position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;" +
      "pointer-events:none!important;z-index:2147483647!important;contain:layout style!important;" +
      "margin:0!important;padding:0!important;border:0!important;background:transparent!important;";

    const shadow = host.attachShadow({ mode: "closed" });
    shadow.innerHTML = `
      <style>
        :host { all: initial; --accent: ${BRAND.mint}; }
        * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Inter", system-ui, sans-serif; }

        .stage {
          position: fixed;
          inset: 0;
          pointer-events: none;
          opacity: 0;
          transition: opacity 200ms cubic-bezier(0.22, 1, 0.36, 1);
        }
        .stage.visible { opacity: 1; }

        /* Open Frame viewport border & subtle breathing edge aura */
        .frame {
          position: fixed;
          inset: 0;
          border: 1.5px solid var(--accent);
          box-shadow: inset 0 0 18px color-mix(in srgb, var(--accent) 18%, transparent), inset 0 0 0 1px rgba(16, 28, 44, 0.38);
          border-radius: 2px;
          transition: border-color 180ms ease, box-shadow 180ms ease;
        }
        .stage[data-state="paused"] .frame {
          border-color: rgba(80, 97, 115, 0.7);
          box-shadow: inset 0 0 14px rgba(80, 97, 115, 0.14);
        }
        .stage[data-state="error"] .frame {
          border-color: rgba(242, 95, 92, 0.85);
          box-shadow: inset 0 0 22px rgba(242, 95, 92, 0.22);
        }
        .stage[data-state="warning"] .frame {
          border-color: rgba(245, 166, 35, 0.85);
          box-shadow: inset 0 0 20px rgba(245, 166, 35, 0.20);
        }

        /* Signature corner brackets mirroring UseUI app-icon.svg */
        .corner {
          position: fixed;
          width: 18px;
          height: 18px;
          border-color: var(--accent);
          border-style: solid;
          border-width: 0;
          filter: drop-shadow(0 0 4px rgba(16, 28, 44, 0.55));
          transition: border-color 180ms ease, opacity 180ms ease;
        }
        .stage[data-state="paused"] .corner { border-color: ${BRAND.slate}; }
        .stage[data-state="error"] .corner { border-color: ${BRAND.coral}; }
        .stage[data-state="warning"] .corner { border-color: ${BRAND.amber}; }
        .c-tl { top: 8px; left: 8px; border-top-width: 2.5px; border-left-width: 2.5px; border-top-left-radius: 5px; }
        .c-tr { top: 8px; right: 8px; border-top-width: 2.5px; border-right-width: 2.5px; border-top-right-radius: 5px; }
        .c-bl { bottom: 8px; left: 8px; border-bottom-width: 2.5px; border-left-width: 2.5px; border-bottom-left-radius: 5px; }
        .c-br { bottom: 8px; right: 8px; border-bottom-width: 2.5px; border-right-width: 2.5px; border-bottom-right-radius: 5px; }

        /* Target element lock-on spotlight brackets */
        .lock {
          position: fixed;
          left: 0;
          top: 0;
          width: 0;
          height: 0;
          opacity: 0;
          border-radius: 6px;
          background: color-mix(in srgb, var(--accent) 9%, transparent);
          box-shadow: 0 0 0 1.5px color-mix(in srgb, var(--accent) 88%, transparent), 0 0 0 3px rgba(16, 28, 44, 0.32), 0 0 16px color-mix(in srgb, var(--accent) 26%, transparent);
          transition: opacity 150ms ease, transform 140ms cubic-bezier(0.22, 1, 0.36, 1);
          overflow: hidden;
        }
        .lock.show { opacity: 1; }
        .lock.shimmer::after {
          content: "";
          position: absolute;
          inset: 0;
          background: linear-gradient(105deg, transparent 20%, color-mix(in srgb, var(--accent) 38%, transparent) 50%, transparent 80%);
          transform: translateX(-100%);
          animation: useuiShimmer 420ms ease-out forwards;
        }
        @keyframes useuiShimmer {
          to { transform: translateX(120%); }
        }

        /* Luminous comet wake pearls along Bezier flight curve */
        .trail-dot {
          position: fixed;
          left: 0;
          top: 0;
          width: 7px;
          height: 7px;
          margin-left: -3.5px;
          margin-top: -3.5px;
          border-radius: 999px;
          background: var(--accent);
          box-shadow: 0 0 10px color-mix(in srgb, var(--accent) 75%, transparent);
          opacity: 0;
          pointer-events: none;
          will-change: transform, opacity;
        }

        /* Animated UseUI Cursor Container (anchored with pointer tip at (0,0)) */
        .cursor {
          position: fixed;
          left: 0;
          top: 0;
          width: 0;
          height: 0;
          margin: 0;
          opacity: 0;
          transform-origin: 0 0;
          will-change: transform, opacity;
          transition: opacity 180ms cubic-bezier(0.22, 1, 0.36, 1);
        }
        .cursor.show { opacity: 1; }

        /* Inner cursor body handles serene stationary float independently of WAAPI glide */
        .cursor-body {
          position: relative;
          width: 32px;
          height: 32px;
          transform: translate(-3px, -3px);
          filter: drop-shadow(0 3px 8px rgba(16, 28, 44, 0.45));
          will-change: transform;
        }
        .cursor[data-mode="thinking"] .cursor-body {
          animation: useuiFloat 2.6s ease-in-out infinite;
        }
        @keyframes useuiFloat {
          0%, 100% { transform: translate(-3px, -3px); }
          50% { transform: translate(-3px, -6px); }
        }

        /* Radiant thinking halo + luminous orbital ring around cursor tip */
        .thinking-halo {
          position: absolute;
          left: -13px;
          top: -13px;
          width: 32px;
          height: 32px;
          border-radius: 999px;
          background: radial-gradient(circle, color-mix(in srgb, var(--accent) 34%, transparent) 0%, color-mix(in srgb, var(--accent) 10%, transparent) 52%, transparent 74%);
          opacity: 0;
          transform: scale(0.7);
          transition: opacity 220ms ease, transform 220ms ease;
          pointer-events: none;
        }
        .cursor[data-mode="thinking"] .thinking-halo {
          opacity: 1;
          animation: useuiHaloBreath 2.4s ease-in-out infinite;
        }
        @keyframes useuiHaloBreath {
          0%, 100% { transform: scale(0.88); opacity: 0.72; }
          50% { transform: scale(1.22); opacity: 1; }
        }

        .thinking-orbit {
          position: absolute;
          left: -11px;
          top: -11px;
          width: 28px;
          height: 28px;
          opacity: 0;
          transition: opacity 220ms ease;
          pointer-events: none;
        }
        .cursor[data-mode="thinking"] .thinking-orbit {
          opacity: 1;
          animation: useuiOrbitSpin 1.9s linear infinite;
        }
        @keyframes useuiOrbitSpin {
          from { transform: rotate(0deg); }
          to { transform: rotate(360deg); }
        }

        .cursor-svg {
          display: block;
          width: 30px;
          height: 30px;
          overflow: visible;
        }
        .cursor .pointer-shape,
        .cursor .caret-shape,
        .cursor .scroll-shape {
          transition: opacity 140ms ease;
        }
        .cursor .caret-shape { opacity: 0; }
        .cursor .scroll-shape { opacity: 0; }

        .cursor[data-mode="type"] .pointer-shape { opacity: 0; }
        .cursor[data-mode="type"] .caret-shape {
          opacity: 1;
          animation: useuiCaretPulse 1.1s ease-in-out infinite;
        }
        @keyframes useuiCaretPulse {
          0%, 100% { opacity: 1; }
          50% { opacity: 0.45; }
        }

        .cursor[data-mode="scroll-up"] .pointer-shape,
        .cursor[data-mode="scroll-down"] .pointer-shape,
        .cursor[data-mode="scroll-left"] .pointer-shape,
        .cursor[data-mode="scroll-right"] .pointer-shape {
          opacity: 0;
        }
        .cursor[data-mode="scroll-up"] .scroll-shape,
        .cursor[data-mode="scroll-down"] .scroll-shape,
        .cursor[data-mode="scroll-left"] .scroll-shape,
        .cursor[data-mode="scroll-right"] .scroll-shape {
          opacity: 1;
        }

        /* Animated rolling scroll wheel + directional chevrons */
        .scroll-wheel-pill {
          transform-box: fill-box;
          transform-origin: center;
        }
        .cursor[data-mode="scroll-down"] .scroll-wheel-pill {
          animation: useuiWheelDown 720ms cubic-bezier(0.4, 0, 0.2, 1) infinite;
        }
        .cursor[data-mode="scroll-up"] .scroll-wheel-pill {
          animation: useuiWheelUp 720ms cubic-bezier(0.4, 0, 0.2, 1) infinite;
        }
        .cursor[data-mode="scroll-down"] .scroll-chev-down {
          opacity: 1;
          animation: useuiChevDown 720ms ease-in-out infinite;
        }
        .cursor[data-mode="scroll-down"] .scroll-chev-up { opacity: 0.24; }
        .cursor[data-mode="scroll-up"] .scroll-chev-up {
          opacity: 1;
          animation: useuiChevUp 720ms ease-in-out infinite;
        }
        .cursor[data-mode="scroll-up"] .scroll-chev-down { opacity: 0.24; }

        @keyframes useuiWheelDown {
          0% { transform: translateY(-2.4px); opacity: 0.45; }
          45% { transform: translateY(2.8px); opacity: 1; }
          100% { transform: translateY(-2.4px); opacity: 0.45; }
        }
        @keyframes useuiWheelUp {
          0% { transform: translateY(2.4px); opacity: 0.45; }
          45% { transform: translateY(-2.8px); opacity: 1; }
          100% { transform: translateY(2.4px); opacity: 0.45; }
        }
        @keyframes useuiChevDown {
          0%, 100% { transform: translateY(0); opacity: 0.55; }
          50% { transform: translateY(2.6px); opacity: 1; }
        }
        @keyframes useuiChevUp {
          0%, 100% { transform: translateY(0); opacity: 0.55; }
          50% { transform: translateY(-2.6px); opacity: 1; }
        }

        /* Cursor-Attached Dynamic Prompt Capsule (Primary Intent Carrier) */
        .cursor-capsule {
          position: absolute;
          left: 20px;
          top: 19px;
          display: inline-flex;
          align-items: center;
          gap: 7px;
          max-width: 276px;
          padding: 5px 11px 5px 9px;
          border-radius: 999px;
          background: rgba(16, 28, 44, 0.94);
          -webkit-backdrop-filter: blur(14px) saturate(150%);
          backdrop-filter: blur(14px) saturate(150%);
          color: ${BRAND.paper};
          border: 1px solid color-mix(in srgb, var(--accent) 56%, transparent);
          box-shadow: 0 10px 26px rgba(16, 28, 44, 0.42), 0 0 0 1px rgba(242, 247, 245, 0.08) inset;
          white-space: nowrap;
          overflow: hidden;
          transition: transform 180ms cubic-bezier(0.22, 1, 0.36, 1), border-color 180ms ease, box-shadow 180ms ease;
        }
        .cursor-capsule::after {
          content: "";
          position: absolute;
          inset: 0;
          background: linear-gradient(105deg, transparent 22%, rgba(255, 255, 255, 0.14) 50%, transparent 78%);
          transform: translateX(-120%);
          pointer-events: none;
          opacity: 0;
        }
        .cursor[data-mode="thinking"] .cursor-capsule::after {
          opacity: 1;
          animation: useuiCapsuleSheen 2.4s ease-in-out infinite;
        }
        @keyframes useuiCapsuleSheen {
          0% { transform: translateX(-120%); }
          60%, 100% { transform: translateX(140%); }
        }
        .cursor-capsule.flip-left {
          left: auto;
          right: 12px;
        }
        .cursor-capsule.flip-up {
          top: auto;
          bottom: 12px;
        }
        .cursor[data-mode="thinking"] .cursor-capsule {
          border-color: color-mix(in srgb, var(--accent) 76%, transparent);
          box-shadow: 0 10px 28px rgba(16, 28, 44, 0.46), 0 0 18px color-mix(in srgb, var(--accent) 26%, transparent);
        }
        .cursor[data-mode="error"] .cursor-capsule {
          border-color: rgba(242, 95, 92, 0.78);
        }

        /* Capsule state micro-icon */
        .cap-icon {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          flex-shrink: 0;
          min-width: 12px;
          height: 12px;
        }
        .cap-icon > * { display: none; }

        .cap-dot {
          width: 6.5px;
          height: 6.5px;
          border-radius: 999px;
          background: var(--accent);
          box-shadow: 0 0 8px color-mix(in srgb, var(--accent) 85%, transparent);
        }
        .cursor[data-mode="pointer"] .cap-dot,
        .cursor[data-mode="active"] .cap-dot { display: block; }
        .cursor[data-mode="error"] .cap-dot {
          display: block;
          background: ${BRAND.coral};
          box-shadow: 0 0 8px rgba(242, 95, 92, 0.8);
        }

        .cap-wave {
          align-items: center;
          gap: 2.5px;
          height: 10px;
        }
        .cursor[data-mode="thinking"] .cap-wave { display: inline-flex; }
        .cap-wave span {
          width: 3.5px;
          height: 3.5px;
          border-radius: 999px;
          background: var(--accent);
          animation: useuiThinkWave 1.15s ease-in-out infinite;
        }
        .cap-wave span:nth-child(2) { animation-delay: 140ms; }
        .cap-wave span:nth-child(3) { animation-delay: 280ms; }
        @keyframes useuiThinkWave {
          0%, 80%, 100% { transform: translateY(0) scale(0.82); opacity: 0.45; }
          40% { transform: translateY(-2.4px) scale(1.1); opacity: 1; }
        }

        .cap-scroll-icon {
          width: 12px;
          height: 12px;
          color: var(--accent);
        }
        .cursor[data-mode="scroll-up"] .cap-scroll-icon,
        .cursor[data-mode="scroll-down"] .cap-scroll-icon,
        .cursor[data-mode="scroll-left"] .cap-scroll-icon,
        .cursor[data-mode="scroll-right"] .cap-scroll-icon {
          display: block;
        }
        .cursor[data-mode="scroll-up"] .cap-scroll-icon { transform: rotate(180deg); }

        .cap-caret-bar {
          width: 2px;
          height: 11px;
          border-radius: 1px;
          background: var(--accent);
          animation: useuiCaretPulse 900ms ease-in-out infinite;
        }
        .cursor[data-mode="type"] .cap-caret-bar { display: block; }

        .cap-done-icon {
          width: 12px;
          height: 12px;
          color: var(--accent);
        }
        .cursor[data-mode="done"] .cap-done-icon { display: block; }

        .cap-session {
          display: none;
          padding: 1px 5px;
          border-radius: 999px;
          background: color-mix(in srgb, var(--accent) 18%, transparent);
          color: var(--accent);
          font-size: 9.5px;
          font-weight: 700;
          letter-spacing: 0.02em;
          flex-shrink: 0;
        }
        .cap-session.show { display: inline-block; }

        .cap-prompt {
          font-size: 11.5px;
          font-weight: 600;
          letter-spacing: 0.005em;
          color: ${BRAND.paper};
          overflow: hidden;
          text-overflow: ellipsis;
          max-width: 224px;
          line-height: 1.3;
        }

        /* Dual concentric Mint click ripples */
        .ripple {
          position: fixed;
          left: 0;
          top: 0;
          width: 14px;
          height: 14px;
          margin-left: -7px;
          margin-top: -7px;
          border-radius: 999px;
          border: 2px solid var(--accent);
          box-shadow: 0 0 0 1px rgba(16, 28, 44, 0.35);
          opacity: 0;
          pointer-events: none;
        }
        .ripple.animate {
          animation: useuiRipple 420ms cubic-bezier(0.16, 1, 0.3, 1) forwards;
        }
        .ripple.ring2.animate {
          animation: useuiRippleOuter 500ms cubic-bezier(0.16, 1, 0.3, 1) 55ms forwards;
        }
        @keyframes useuiRipple {
          0% { transform: scale(0.5); opacity: 0.95; }
          100% { transform: scale(3.1); opacity: 0; }
        }
        @keyframes useuiRippleOuter {
          0% { transform: scale(0.45); opacity: 0.65; }
          100% { transform: scale(4.2); opacity: 0; }
        }

        /* Compact Bottom Control Island (human takeover + pause) */
        .pill-wrap {
          position: fixed;
          left: 50%;
          bottom: 16px;
          transform: translateX(-50%) translateY(10px);
          opacity: 0;
          transition: opacity 180ms ease, transform 220ms cubic-bezier(0.22, 1, 0.36, 1);
          pointer-events: none;
        }
        .stage.visible .pill-wrap {
          opacity: 1;
          transform: translateX(-50%) translateY(0);
        }
        .pill {
          display: inline-flex;
          align-items: center;
          gap: 9px;
          max-width: min(460px, calc(100vw - 32px));
          padding: 6px 9px 6px 11px;
          border-radius: 999px;
          background: rgba(16, 28, 44, 0.86);
          -webkit-backdrop-filter: blur(14px) saturate(140%);
          backdrop-filter: blur(14px) saturate(140%);
          color: ${BRAND.paper};
          border: 1px solid color-mix(in srgb, var(--accent) 32%, transparent);
          box-shadow: 0 10px 28px rgba(16, 28, 44, 0.34), 0 1px 0 rgba(242, 247, 245, 0.08) inset;
          pointer-events: auto;
        }
        .stage[data-state="paused"] .pill { border-color: rgba(245, 166, 35, 0.55); }
        .stage[data-state="error"] .pill { border-color: rgba(242, 95, 92, 0.65); }

        .dot {
          width: 7.5px;
          height: 7.5px;
          border-radius: 999px;
          background: var(--accent);
          box-shadow: 0 0 10px color-mix(in srgb, var(--accent) 85%, transparent);
          flex-shrink: 0;
          animation: useuiPulse 1.6s ease-in-out infinite;
        }
        .stage[data-state="paused"] .dot { background: ${BRAND.amber}; box-shadow: 0 0 8px rgba(245, 166, 35, 0.7); animation: none; }
        .stage[data-state="error"] .dot { background: ${BRAND.coral}; box-shadow: 0 0 8px rgba(242, 95, 92, 0.75); animation: none; }
        @keyframes useuiPulse {
          0%, 100% { transform: scale(1); opacity: 1; }
          50% { transform: scale(0.75); opacity: 0.65; }
        }

        .brand {
          font-size: 11px;
          font-weight: 700;
          color: var(--accent);
          letter-spacing: 0.02em;
          flex-shrink: 0;
        }
        .sep {
          display: none;
          width: 1px;
          height: 11px;
          background: rgba(242, 247, 245, 0.18);
          flex-shrink: 0;
        }
        .label {
          display: none;
          font-size: 11.5px;
          font-weight: 500;
          color: rgba(242, 247, 245, 0.88);
          white-space: nowrap;
          overflow: hidden;
          text-overflow: ellipsis;
          max-width: 220px;
        }
        /* Keep bottom pill strictly a compact Pause/Resume control while live intent rides on the cursor. */
        .stage[data-state="paused"] .sep,
        .stage[data-state="paused"] .label,
        .stage[data-state="warning"] .sep,
        .stage[data-state="warning"] .label {
          display: inline-block;
        }
        .btn {
          appearance: none;
          border: 1px solid rgba(242, 247, 245, 0.16);
          background: rgba(242, 247, 245, 0.08);
          color: ${BRAND.paper};
          font-size: 11px;
          font-weight: 600;
          padding: 3.5px 10px;
          border-radius: 999px;
          cursor: pointer;
          transition: background 120ms ease, border-color 120ms ease, transform 80ms ease;
          flex-shrink: 0;
        }
        .btn:hover { background: color-mix(in srgb, var(--accent) 20%, transparent); border-color: color-mix(in srgb, var(--accent) 55%, transparent); }
        .btn:active { transform: scale(0.95); }
        .btn.resume {
          background: var(--accent);
          color: ${BRAND.ink};
          border-color: var(--accent);
        }
        .btn.resume:hover { filter: brightness(1.08); }

        @media (prefers-reduced-motion: reduce) {
          .dot, .ripple.animate, .lock.shimmer::after,
          .cursor-body, .thinking-halo, .thinking-orbit,
          .cap-wave span, .cursor-capsule::after, .scroll-wheel-pill,
          .scroll-chev-up, .scroll-chev-down, .caret-shape, .cap-caret-bar {
            animation: none !important;
          }
          .stage, .pill-wrap, .lock, .cursor, .cursor-capsule { transition: none !important; }
        }
        @media (prefers-contrast: more) {
          .frame { border-width: 3px; }
          .pill, .cursor-capsule { border-width: 2px; background: ${BRAND.ink}; }
        }
      </style>

      <div class="stage" data-state="active">
        <div class="frame"></div>
        <div class="corner c-tl"></div>
        <div class="corner c-tr"></div>
        <div class="corner c-bl"></div>
        <div class="corner c-br"></div>
        <div class="lock"></div>
        <div class="trail-dot"></div>
        <div class="trail-dot"></div>
        <div class="trail-dot"></div>
        <div class="trail-dot"></div>
        <div class="trail-dot"></div>
        <div class="ripple ring1"></div>
        <div class="ripple ring2"></div>
        <div class="cursor" data-mode="pointer">
          <div class="cursor-body">
            <div class="thinking-halo"></div>
            <svg class="thinking-orbit" viewBox="0 0 28 28" fill="none" xmlns="http://www.w3.org/2000/svg">
              <circle cx="14" cy="14" r="11.5" stroke="var(--accent)" stroke-width="1.6" stroke-linecap="round"
                      stroke-dasharray="20 52" stroke-opacity="0.92"/>
              <circle cx="14" cy="14" r="11.5" stroke="var(--accent)" stroke-width="1.0" stroke-linecap="round"
                      stroke-dasharray="6 66" stroke-dashoffset="-36" stroke-opacity="0.45"/>
            </svg>
            <svg class="cursor-svg" viewBox="0 0 30 30" fill="none" xmlns="http://www.w3.org/2000/svg">
              <g class="pointer-shape">
                <path class="arrow-path" d="M3.2 2.8a1.4 1.4 0 0 1 2-.1.1 0 0 1 .1.1l18.2 9.1a1.4 1.4 0 0 1-.3 2.6l-7.7 1.8-4.1 7.2a1.4 1.4 0 0 1-2.6-.3L3.2 2.8Z"
                      fill="${BRAND.mint}" stroke="${BRAND.ink}" stroke-width="2.1" stroke-linejoin="round"/>
                <path class="arrow-rim" d="M4.9 4.7l15.4 7.7-6.4 1.5-3.4 6L4.9 4.7Z"
                      fill="none" stroke="${BRAND.paper}" stroke-opacity="0.45" stroke-width="0.9" stroke-linejoin="round"/>
              </g>
              <g class="caret-shape">
                <rect x="2" y="2" width="3.2" height="20" rx="1.6" fill="${BRAND.mint}" stroke="${BRAND.ink}" stroke-width="1.2"/>
                <rect x="-1.5" y="1" width="10" height="2.4" rx="1.2" fill="${BRAND.mint}" stroke="${BRAND.ink}" stroke-width="0.9"/>
                <rect x="-1.5" y="20.5" width="10" height="2.4" rx="1.2" fill="${BRAND.mint}" stroke="${BRAND.ink}" stroke-width="0.9"/>
              </g>
              <g class="scroll-shape">
                <!-- Up chevron -->
                <path class="scroll-chev-up" d="M10 4.5L13 1.5L16 4.5" stroke="var(--accent)" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>
                <!-- Rounded scroll mouse body -->
                <rect x="7" y="6.8" width="12" height="16.4" rx="6" fill="${BRAND.ink}" stroke="var(--accent)" stroke-width="1.9"/>
                <!-- Animated inner scroll wheel pill -->
                <rect class="scroll-wheel-pill" x="11.6" y="12.2" width="2.8" height="5.4" rx="1.4" fill="var(--accent)"/>
                <!-- Down chevron -->
                <path class="scroll-chev-down" d="M10 25.5L13 28.5L16 25.5" stroke="var(--accent)" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>
              </g>
            </svg>
          </div>
          <div class="cursor-capsule">
            <span class="cap-icon">
              <span class="cap-dot"></span>
              <span class="cap-wave"><span></span><span></span><span></span></span>
              <svg class="cap-scroll-icon" viewBox="0 0 12 12" fill="none">
                <path d="M6 2.2v7.6M3.2 7.1L6 9.9l2.8-2.8" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>
              </svg>
              <span class="cap-caret-bar"></span>
              <svg class="cap-done-icon" viewBox="0 0 12 12" fill="none">
                <path d="M2.4 6.4l2.4 2.4 4.8-5.2" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>
              </svg>
            </span>
            <span class="cap-session"></span>
            <span class="cap-prompt">Thinking…</span>
          </div>
        </div>
        <div class="pill-wrap">
          <div class="pill">
            <span class="dot"></span>
            <span class="brand">UseUI</span>
            <span class="sep"></span>
            <span class="label">Thinking…</span>
            <button class="btn pause-btn" type="button">Pause</button>
          </div>
        </div>
      </div>
    `;

    (document.documentElement || document.body).appendChild(host);
    return { host, shadow };
  }

  let refs = null;
  let idleTimer = null;
  let thinkingTimer = null;
  let lockTimer = null;
  let activeAnimation = null;
  let hasPlacedCursor = false;
  let cursorPos = { x: Math.round(window.innerWidth * 0.54), y: Math.round(window.innerHeight * 0.42) };
  let isPaused = false;
  let stageActive = false;
  let userNudgeTimer = null;
  let currentMode = "pointer";

  function ensureStage() {
    if (refs && refs.host.isConnected) return refs;
    const { host, shadow } = createStageDom();
    const stage = shadow.querySelector(".stage");
    const lock = shadow.querySelector(".lock");
    const cursor = shadow.querySelector(".cursor");
    const arrowPath = shadow.querySelector(".arrow-path");
    const caretRects = Array.from(shadow.querySelectorAll(".caret-shape rect"));
    const capsule = shadow.querySelector(".cursor-capsule");
    const capSession = shadow.querySelector(".cap-session");
    const capPrompt = shadow.querySelector(".cap-prompt");
    const trailDots = Array.from(shadow.querySelectorAll(".trail-dot"));
    const ring1 = shadow.querySelector(".ring1");
    const ring2 = shadow.querySelector(".ring2");
    const brandEl = shadow.querySelector(".brand");
    const dotEl = shadow.querySelector(".dot");
    const label = shadow.querySelector(".label");
    const pauseBtn = shadow.querySelector(".pause-btn");

    pauseBtn.addEventListener("click", (ev) => {
      ev.stopPropagation();
      ev.preventDefault();
      try {
        chrome.runtime.sendMessage({ type: "useui_toggle_pause" }, (res) => {
          if (chrome.runtime.lastError) return;
          applyPauseVisual(Boolean(res?.paused));
        });
      } catch {
        // Ignore if extension context reloaded.
      }
    });

    refs = {
      host, shadow, stage, lock, cursor, arrowPath, caretRects,
      capsule, capSession, capPrompt, trailDots, ring1, ring2,
      brandEl, dotEl, label, pauseBtn,
    };
    return refs;
  }

  function applyAccentAndIdentity(opts = {}) {
    const r = ensureStage();
    if (opts.tag) {
      const cleanTag = String(opts.tag).trim();
      r.brandEl.textContent = cleanTag || "UseUI";
      if (cleanTag && cleanTag !== "UseUI") {
        r.capSession.textContent = cleanTag.replace(/^UseUI\s*·\s*/i, "");
        r.capSession.classList.add("show");
      } else {
        r.capSession.classList.remove("show");
      }
    }
    if (opts.accent && /^#[0-9a-fA-F]{6}$/.test(opts.accent)) {
      r.host.style.setProperty("--accent", opts.accent);
      r.arrowPath.setAttribute("fill", opts.accent);
      for (const rect of r.caretRects) rect.setAttribute("fill", opts.accent);
    }
  }

  function updateCapsulePlacement(x, y) {
    const r = ensureStage();
    const flipLeft = x > window.innerWidth - 286;
    const flipUp = y > window.innerHeight - 86;
    r.capsule.classList.toggle("flip-left", flipLeft);
    r.capsule.classList.toggle("flip-up", flipUp);
  }

  function setCursorMode(mode, promptText) {
    const r = ensureStage();
    currentMode = mode;
    r.cursor.dataset.mode = mode;
    if (promptText !== undefined && promptText !== null) {
      const clean = trimPrompt(promptText);
      if (clean) r.capPrompt.textContent = clean;
    }
  }

  function placeCursor(x, y, angleDeg = 0, scale = 1) {
    const r = ensureStage();
    hasPlacedCursor = true;
    cursorPos = { x, y };
    r.cursor.style.transform = `translate3d(${x.toFixed(1)}px, ${y.toFixed(1)}px, 0) rotate(${angleDeg.toFixed(2)}deg) scale(${scale.toFixed(3)})`;
    updateCapsulePlacement(x, y);
  }

  function clearThinkingTimer() {
    clearTimeout(thinkingTimer);
    thinkingTimer = null;
  }

  function enterThinking(promptText = "Thinking…", idleMs = THINKING_IDLE_HIDE_MS) {
    if (isPaused) return;
    const r = ensureStage();
    clearThinkingTimer();
    stageActive = true;
    const text = trimPrompt(promptText) || "Thinking…";
    if (!hasPlacedCursor) {
      placeCursor(
        clamp(Math.round(window.innerWidth * 0.54), 60, Math.max(80, window.innerWidth - 160)),
        clamp(Math.round(window.innerHeight * 0.42), 60, Math.max(80, window.innerHeight - 100)),
        0,
        1
      );
    }
    setCursorMode("thinking", text);
    r.stage.dataset.state = "active";
    r.stage.classList.add("visible");
    r.cursor.classList.add("show");
    r.label.textContent = text;
    scheduleIdleHide(idleMs);
  }

  function scheduleThinkingTransition(promptText = "Thinking…", delayMs = STATIONARY_TO_THINKING_MS) {
    clearThinkingTimer();
    if (isPaused) return;
    thinkingTimer = setTimeout(() => {
      thinkingTimer = null;
      if (isPaused || !stageActive || activeAnimation) return;
      enterThinking(promptText, THINKING_IDLE_HIDE_MS);
    }, delayMs);
  }

  function applyPauseVisual(paused) {
    isPaused = paused;
    const r = ensureStage();
    clearThinkingTimer();
    if (paused) {
      clearTimeout(idleTimer);
      r.stage.dataset.state = "paused";
      r.stage.classList.add("visible");
      r.label.textContent = "Paused · You're in control";
      r.capPrompt.textContent = "Paused";
      r.pauseBtn.textContent = "Resume";
      r.pauseBtn.classList.add("resume");
    } else {
      r.stage.dataset.state = "active";
      r.pauseBtn.textContent = "Pause";
      r.pauseBtn.classList.remove("resume");
      r.label.textContent = "Resuming…";
      enterThinking("Resuming…", THINKING_IDLE_HIDE_MS);
    }
  }

  // Graceful auto-yield: detect real human clicks while UseUI is actively driving this tab.
  window.addEventListener(
    "pointerdown",
    (ev) => {
      if (!ev.isTrusted || !stageActive || isPaused) return;
      if (refs && ev.target === refs.host) return;
      const r = ensureStage();
      r.label.textContent = "You're interacting · Pause UseUI?";
      r.stage.dataset.state = "warning";
      clearTimeout(userNudgeTimer);
      userNudgeTimer = setTimeout(() => {
        if (!isPaused && refs) refs.stage.dataset.state = "active";
      }, 2400);
    },
    { capture: true, passive: true }
  );

  function scheduleIdleHide(ms = THINKING_IDLE_HIDE_MS) {
    clearTimeout(idleTimer);
    if (isPaused) return;
    idleTimer = setTimeout(() => {
      if (isPaused || !refs) return;
      clearThinkingTimer();
      stageActive = false;
      refs.stage.classList.remove("visible");
      refs.cursor.classList.remove("show");
      refs.lock.classList.remove("show");
    }, ms);
  }

  function showLockOn(rect, shimmer = false) {
    if (!rect || rect.width <= 0 || rect.height <= 0) return;
    const r = ensureStage();
    const pad = 4;
    r.lock.style.left = `${Math.max(2, rect.left - pad)}px`;
    r.lock.style.top = `${Math.max(2, rect.top - pad)}px`;
    r.lock.style.width = `${Math.min(window.innerWidth - 4, rect.width + pad * 2)}px`;
    r.lock.style.height = `${Math.min(window.innerHeight - 4, rect.height + pad * 2)}px`;
    r.lock.classList.remove("shimmer");
    if (shimmer) {
      void r.lock.offsetWidth;
      r.lock.classList.add("shimmer");
    }
    r.lock.classList.add("show");
    clearTimeout(lockTimer);
    lockTimer = setTimeout(() => {
      if (refs) refs.lock.classList.remove("show", "shimmer");
    }, 900);
  }

  function fireRipple(x, y) {
    if (prefersReducedMotion()) return;
    const r = ensureStage();
    for (const ring of [r.ring1, r.ring2]) {
      ring.classList.remove("animate");
      ring.style.left = `${x}px`;
      ring.style.top = `${y}px`;
      void ring.offsetWidth;
      ring.classList.add("animate");
    }
  }

  function emitGlideWake(p0, p1, p2, p3, duration) {
    if (prefersReducedMotion() || duration < 115) return;
    const r = ensureStage();
    for (let i = 0; i < TRAIL_POOL_SIZE; i++) {
      const dot = r.trailDots[i];
      if (!dot || typeof dot.animate !== "function") continue;
      const t = (i + 1) / (TRAIL_POOL_SIZE + 1);
      const pt = bezierPoint(p0, p1, p2, p3, easeInOutCubic(t));
      const delay = Math.round(duration * t * 0.72);
      dot.style.left = `${pt.x.toFixed(1)}px`;
      dot.style.top = `${pt.y.toFixed(1)}px`;
      dot.animate(
        [
          { opacity: 0, transform: "scale(0.35)" },
          { opacity: 0.58, transform: "scale(1.0)", offset: 0.25 },
          { opacity: 0, transform: "scale(0.15)" },
        ],
        { duration: 290, delay, easing: "ease-out", fill: "none" }
      );
    }
  }

  function glideTo(targetX, targetY, opts = {}) {
    const r = ensureStage();
    clearThinkingTimer();
    if (activeAnimation) {
      activeAnimation.cancel();
      activeAnimation = null;
    }
    const tx = clamp(targetX, 6, Math.max(12, window.innerWidth - 8));
    const ty = clamp(targetY, 6, Math.max(12, window.innerHeight - 8));
    r.cursor.classList.add("show");
    updateCapsulePlacement(tx, ty);

    // When the window is occluded/hidden, snap immediately with 0ms delay so the cursor + prompt
    // are still rendered and visible the moment the window is viewed or captured.
    if (!isVisible() || prefersReducedMotion() || opts.instant || typeof r.cursor.animate !== "function") {
      placeCursor(tx, ty, 0, 1);
      return Promise.resolve();
    }

    const p0 = hasPlacedCursor
      ? { ...cursorPos }
      : {
          x: clamp(tx - 64, 24, window.innerWidth - 24),
          y: clamp(ty - 42, 24, window.innerHeight - 24),
        };
    const p3 = { x: tx, y: ty };
    const dx = p3.x - p0.x;
    const dy = p3.y - p0.y;
    const dist = Math.hypot(dx, dy);
    const duration = opts.durationMs || fittsDuration(p0, p3);

    const nx = dist > 1 ? -dy / dist : 0;
    const ny = dist > 1 ? dx / dist : 0;
    const arc = clamp(dist * 0.14, 8, 52) * (dx >= 0 ? -1 : 1);
    const p1 = { x: p0.x + dx * 0.28 + nx * arc, y: p0.y + dy * 0.28 + ny * arc };
    const p2 = { x: p0.x + dx * 0.72 + nx * arc * 0.65, y: p0.y + dy * 0.72 + ny * arc * 0.65 };

    if (dist > 44) {
      emitGlideWake(p0, p1, p2, p3, duration);
    }

    const SAMPLES = 16;
    const keyframes = [];
    for (let i = 0; i <= SAMPLES; i++) {
      const raw = i / SAMPLES;
      const eased = easeInOutCubic(raw);
      const pos = bezierPoint(p0, p1, p2, p3, eased);
      const tan = bezierTangent(p0, p1, p2, p3, eased);
      const settle = Math.sin(raw * Math.PI);
      const bank = clamp((tan.x / (Math.hypot(tan.x, tan.y) || 1)) * 9 * settle, -8, 8);
      keyframes.push({
        offset: raw,
        transform: `translate3d(${pos.x.toFixed(1)}px, ${pos.y.toFixed(1)}px, 0) rotate(${bank.toFixed(2)}deg) scale(1)`,
      });
    }

    const anim = r.cursor.animate(keyframes, { duration, fill: "forwards" });
    activeAnimation = anim;
    return anim.finished
      .catch(() => {})
      .then(() => {
        if (activeAnimation === anim) activeAnimation = null;
        placeCursor(tx, ty, 0, 1);
        anim.cancel();
      });
  }

  function squishClick(x, y) {
    if (!isVisible() || prefersReducedMotion() || typeof ensureStage().cursor.animate !== "function") {
      return Promise.resolve();
    }
    const r = ensureStage();
    fireRipple(x, y);
    const anim = r.cursor.animate(
      [
        { offset: 0, transform: `translate3d(${x.toFixed(1)}px, ${y.toFixed(1)}px, 0) scale(1)` },
        { offset: 0.35, transform: `translate3d(${x.toFixed(1)}px, ${y.toFixed(1)}px, 0) scale(0.84)` },
        { offset: 0.75, transform: `translate3d(${x.toFixed(1)}px, ${y.toFixed(1)}px, 0) scale(1.05)` },
        { offset: 1, transform: `translate3d(${x.toFixed(1)}px, ${y.toFixed(1)}px, 0) scale(1)` },
      ],
      { duration: 150, easing: "ease-out" }
    );
    return anim.finished.catch(() => {}).then(() => placeCursor(x, y, 0, 1));
  }

  window.__useuiStage = {
    version: STAGE_VERSION,

    setStatus(labelText, state = "active", opts = {}) {
      const r = ensureStage();
      stageActive = true;
      applyAccentAndIdentity(opts);
      const prompt = trimPrompt(labelText) || "Thinking…";
      r.stage.dataset.state = isPaused ? "paused" : state;
      r.stage.classList.add("visible");
      if (!isPaused) {
        r.label.textContent = prompt;
        if (state === "error") {
          clearThinkingTimer();
          setCursorMode("error", prompt);
          r.cursor.classList.add("show");
          scheduleIdleHide(3600);
          return;
        }
        // When stationary (no motion active), display the living thinking state carrying the prompt!
        if (opts.thinking !== false) {
          enterThinking(prompt, opts.idleMs ?? THINKING_IDLE_HIDE_MS);
          return;
        }
      }
      scheduleIdleHide(opts.idleMs ?? THINKING_IDLE_HIDE_MS);
    },

    setThinking(promptText = "Thinking…", opts = {}) {
      applyAccentAndIdentity(opts);
      enterThinking(promptText, opts.idleMs ?? THINKING_IDLE_HIDE_MS);
    },

    setPaused(paused) {
      applyPauseVisual(Boolean(paused));
    },

    async animateClick(rect, labelText, opts = {}) {
      const prompt = trimPrompt(labelText) || "Clicking element";
      applyAccentAndIdentity(opts);
      stageActive = true;
      const r = ensureStage();
      r.stage.dataset.state = isPaused ? "paused" : "active";
      r.stage.classList.add("visible");
      if (!isPaused) r.label.textContent = prompt;
      setCursorMode("pointer", prompt);
      const cx = rect ? rect.left + rect.width / 2 : cursorPos.x;
      const cy = rect ? rect.top + rect.height / 2 : cursorPos.y;
      if (rect) showLockOn(rect, false);
      await glideTo(cx, cy, opts);
      await squishClick(cx, cy);
      scheduleThinkingTransition(opts.thinkingPrompt || "Thinking…", opts.stationaryMs ?? STATIONARY_TO_THINKING_MS);
      scheduleIdleHide(THINKING_IDLE_HIDE_MS);
    },

    async animateType(rect, labelText, opts = {}) {
      const prompt = trimPrompt(labelText) || "Typing text";
      applyAccentAndIdentity(opts);
      stageActive = true;
      const r = ensureStage();
      r.stage.dataset.state = isPaused ? "paused" : "active";
      r.stage.classList.add("visible");
      if (!isPaused) r.label.textContent = prompt;
      const tx = rect ? rect.left + Math.min(18, rect.width * 0.25) : cursorPos.x;
      const ty = rect ? rect.top + rect.height / 2 : cursorPos.y;
      setCursorMode("pointer", prompt);
      if (rect) showLockOn(rect, false);
      await glideTo(tx, ty, opts);
      setCursorMode("type", prompt);
      if (rect) showLockOn(rect, true);
      scheduleThinkingTransition(opts.thinkingPrompt || "Thinking…", opts.stationaryMs ?? 820);
      scheduleIdleHide(THINKING_IDLE_HIDE_MS);
    },

    async animateScroll(direction, labelText, opts = {}) {
      const dir = direction === "up" || direction === "top" ? "up" : "down";
      const prompt = trimPrompt(labelText) || (dir === "up" ? "Scrolling up" : "Scrolling down");
      applyAccentAndIdentity(opts);
      stageActive = true;
      const r = ensureStage();
      clearThinkingTimer();
      r.stage.dataset.state = isPaused ? "paused" : "active";
      r.stage.classList.add("visible");
      if (!isPaused) r.label.textContent = prompt;
      setCursorMode(dir === "up" ? "scroll-up" : "scroll-down", prompt);
      const cx = clamp(cursorPos.x, 80, Math.max(100, window.innerWidth - 180));
      const cy = clamp(cursorPos.y, 80, Math.max(100, window.innerHeight - 100));
      placeCursor(cx, cy, 0, 1);
      r.cursor.classList.add("show");
      scheduleThinkingTransition(opts.thinkingPrompt || "Thinking…", opts.stationaryMs ?? 850);
      scheduleIdleHide(THINKING_IDLE_HIDE_MS);
    },

    complete(summary, outcome = "completed") {
      if (!refs || !stageActive) return;
      clearThinkingTimer();
      clearTimeout(idleTimer);
      const isFailed = outcome === "failed";
      const prompt = trimPrompt(summary) || (isFailed ? "Failed" : "Done");
      refs.stage.dataset.state = isFailed ? "error" : "active";
      refs.label.textContent = prompt;
      setCursorMode(isFailed ? "error" : "done", prompt);
      refs.cursor.classList.add("show");
      idleTimer = setTimeout(() => {
        if (!refs) return;
        stageActive = false;
        refs.stage.classList.remove("visible");
        refs.cursor.classList.remove("show");
        refs.lock.classList.remove("show");
      }, 950);
    },

    hide() {
      if (!refs) return;
      clearThinkingTimer();
      stageActive = false;
      clearTimeout(idleTimer);
      refs.stage.classList.remove("visible");
      refs.cursor.classList.remove("show");
      refs.lock.classList.remove("show");
    },
  };
})();
