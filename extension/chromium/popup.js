const $ = (id) => document.getElementById(id);
const stateEl = $("state");
const stateLabel = $("state-label");
const pauseBtn = $("pause-btn");
const pauseLabel = $("pause-label");
const visualSwitch = $("visual-switch");
const windowSwitch = $("window-switch");
const closeTabsBtn = $("close-tabs");
const reconnectBtn = $("reconnect");
const tabsList = $("tabs-list");
const activityList = $("activity-list");

document.querySelector(".header").title = `Extension ID: ${chrome.runtime.id}`;

const SVG_NS = "http://www.w3.org/2000/svg";
const GLOBE = [
  ["circle", { cx: 6, cy: 6, r: 4.8, fill: "none", stroke: "currentColor", "stroke-width": 1.1 }],
  ["path", { d: "M1.2 6h9.6M6 1.2c1.6 1.6 1.6 8 0 9.6M6 1.2c-1.6 1.6-1.6 8 0 9.6", fill: "none", stroke: "currentColor", "stroke-width": 1.1 }],
];

function svg(shapes) {
  const el = document.createElementNS(SVG_NS, "svg");
  el.setAttribute("viewBox", "0 0 12 12");
  el.setAttribute("aria-hidden", "true");
  for (const [tag, attrs] of shapes) {
    const shape = document.createElementNS(SVG_NS, tag);
    for (const [k, v] of Object.entries(attrs)) shape.setAttribute(k, v);
    el.appendChild(shape);
  }
  return el;
}

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function timeAgo(ts) {
  const sec = Math.max(0, Math.round((Date.now() - ts) / 1000));
  if (sec < 5) return "now";
  if (sec < 60) return `${sec}s`;
  if (sec < 3600) return `${Math.floor(sec / 60)}m`;
  return `${Math.floor(sec / 3600)}h`;
}

function host(url) {
  try { return new URL(url).host.replace(/^www\./, ""); } catch { return ""; }
}

function empty(list, text) {
  list.replaceChildren(el("div", "empty", text));
}

let tabsKey = "";
function renderTabs(tabs) {
  closeTabsBtn.hidden = tabs.length === 0;
  const key = JSON.stringify(tabs.map((t) => [t.tabId, t.title, t.url, t.active, t.sessionLabel, t.accent]));
  if (key === tabsKey) return;
  tabsKey = key;
  if (tabs.length === 0) return empty(tabsList, "No agent tabs open");

  tabsList.replaceChildren(...tabs.map((t) => {
    const row = el("button", "row");
    row.type = "button";
    const dot = el("span", "accent");
    dot.style.background = t.accent || "#66E9BC";
    const tile = el("span", "tile");
    tile.appendChild(dot);
    const text = el("span", "text");
    const domain = host(t.url);
    text.append(el("b", "", t.title || domain || `Tab ${t.tabId}`));
    const detail = [domain, t.sessionLabel && t.sessionLabel !== "UseUI" ? t.sessionLabel : ""].filter(Boolean).join(" · ");
    text.append(el("small", "", detail || "Agent tab"));
    row.append(tile, text, el("span", "meta", t.active ? "Visible" : "Show"));
    row.setAttribute("aria-label", `Show tab ${t.title || domain}`);
    row.addEventListener("click", async () => {
      await chrome.runtime.sendMessage({ type: "useui_focus_tab", tabId: t.tabId });
      window.close();
    });
    return row;
  }));
}

let activityKey = "";
const timeCells = new Map();
function renderActivity(entries, connected) {
  const list = entries.slice(0, 5);
  const key = JSON.stringify([connected, ...list.map((e) => [e.id, e.label, e.inFlight, e.ok])]);
  if (key !== activityKey) {
    activityKey = key;
    timeCells.clear();
    if (list.length === 0) {
      empty(activityList, connected
        ? "Nothing yet. Steps your agent takes appear here."
        : "Not connected. Start your agent, then reconnect.");
    } else {
      activityList.replaceChildren(...list.map((e) => {
        const status = e.ok === false ? "failed" : e.inFlight ? "running" : "done";
        const row = el("div", "row");
        const tile = el("span", status === "failed" ? "tile failed" : "tile");
        tile.appendChild(svg(GLOBE));
        const text = el("span", "text");
        text.append(el("b", "", e.label));
        const time = el("span", "meta");
        timeCells.set(time, e.ts);
        const tag = el("span", `tag ${status}`, { running: "Running", done: "Done", failed: "Failed" }[status]);
        row.append(tile, text, time, tag);
        return row;
      }));
    }
  }
  for (const [cell, ts] of timeCells) cell.textContent = timeAgo(ts);
}

function setState(state, label) {
  stateEl.dataset.state = state;
  stateLabel.textContent = label;
}

async function refresh() {
  let res;
  try {
    res = await chrome.runtime.sendMessage({ type: "cua_bridge_status" });
  } catch {
    res = null;
  }

  if (!res || !res.connected) setState("disconnected", "Disconnected");
  else if (res.paused) setState("paused", "Paused");
  else if (res.inFlight > 0) setState("working", res.inFlight > 1 ? `Working · ${res.inFlight}` : "Working");
  else setState("connected", "Connected");

  const paused = Boolean(res?.paused);
  pauseLabel.textContent = paused ? "Resume agent" : "Pause agent";
  pauseBtn.classList.toggle("primary", paused);
  $("pause-icon").toggleAttribute("hidden", paused);
  $("resume-icon").toggleAttribute("hidden", !paused);
  pauseBtn.disabled = !res;

  visualSwitch.setAttribute("aria-checked", String(res ? res.visualEnabled !== false : true));
  windowSwitch.setAttribute("aria-checked", String(Boolean(res?.dedicatedWindowEnabled)));
  visualSwitch.disabled = windowSwitch.disabled = !res;

  renderTabs(res?.agentTabs || []);
  renderActivity(res?.recentActivity || [], Boolean(res?.connected));
}

async function send(type) {
  try { await chrome.runtime.sendMessage({ type }); } catch {}
  refresh();
}

pauseBtn.addEventListener("click", () => send("useui_toggle_pause"));
visualSwitch.addEventListener("click", () => send("useui_toggle_visual"));
windowSwitch.addEventListener("click", () => send("useui_toggle_dedicated_window"));
closeTabsBtn.addEventListener("click", () => send("useui_close_agent_tabs"));
reconnectBtn.addEventListener("click", async () => {
  try { await chrome.runtime.sendMessage({ type: "cua_bridge_reconnect" }); } catch {}
  setTimeout(refresh, 300);
});

refresh();
setInterval(refresh, 1500);
