import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { Session, root, host, alive, deadline } from "./mcp-session.mjs";

async function fakeHelper(mode) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "useui-mcp-test-"));
  const program = path.join(directory, "helper");
  const pidFile = path.join(directory, "pid");
  const handoffFile = path.join(directory, "act-started");
  const source = path.join(root, "crates/useui-client/tests/support/fake_helper.py");
  await fs.writeFile(program, `#!/usr/bin/env python3
import json, runpy, sys
source = ${JSON.stringify(source)}
sys.argv = [source, ${JSON.stringify(mode)}, ${JSON.stringify(pidFile)}]
original_stdin = sys.stdin
class ObservedInput:
    def __iter__(self):
        for line in original_stdin:
            if json.loads(line)["message"]["body"]["method"] == "act":
                with open(${JSON.stringify(handoffFile)}, "w") as marker:
                    marker.write("handed-to-helper")
            yield line
sys.stdin = ObservedInput()
runpy.run_path(source, run_name="__main__")
`, { mode: 0o755 });
  return { program, directory, async pid() {
    for (let i = 0; i < 100; i++) {
      try { return Number(await fs.readFile(pidFile, "utf8")); } catch (e) { if (e.code !== "ENOENT") throw e; }
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    throw new Error("Fake helper did not start");
  }, async actStarted() {
    for (let i = 0; i < 100; i++) {
      try { await fs.access(handoffFile); return; } catch (e) { if (e.code !== "ENOENT") throw e; }
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    throw new Error("Act was not handed to the fake helper");
  } };
}


test("installed Rust MCP host keeps one native epoch and rejects model policy upgrades", { timeout: 15000 }, async () => {
  await fs.access(host);
  const session = new Session();
  try {
    await session.initialize();
    const listed = await session.request("tools/list", {});
    assert.deepEqual(listed.result.tools.map((t) => t.name).sort(), ["act", "browser", "capabilities", "clipboard", "observe", "open", "session", "targets", "waitFor"].sort());
    for (const tool of listed.result.tools) {
      assert.equal(tool.inputSchema.additionalProperties, false);
      for (const forbidden of ["grantId", "mode", "epoch", "authority"]) assert.equal(tool.inputSchema.properties[forbidden], undefined);
    }
    assert.equal(listed.result.tools.length, 9);
    // Idle MCP sessions (initialize + tools/list) must NOT spawn useui-runtime yet.
    assert.equal(session.helperPid, undefined);
    assert.equal(session.runtimeStartedEvents.length, 0);
    const results = await Promise.all(Array.from({ length: 8 }, () => session.tool("capabilities")));
    assert.equal(session.runtimeStartedEvents.length, 1);
    const responses = results.map((r) => r.result.structuredContent);
    assert.equal(new Set(responses.map((r) => r.id)).size, 8);
    assert.equal(new Set(responses.map((r) => r.epoch)).size, 1);
    assert.ok(responses.every((r) => r.body.data.mode === "backgroundRequired"));
    assert.ok(responses.every((r) => r.body.data.permissions.accessibility
      ? ["setValue", "typeText", "press", "confirm", "showMenu", "cancel", "invokeMenu", "setWindowFrame", "windowAction"].every((kind) => r.body.data.actions.includes(kind))
      : r.body.data.actions.length === 0));
    assert.ok(responses.every((r) => Object.values(r.body.data.permissions).every((v) => typeof v === "boolean")));
    const openDenied = await session.tool("open", { bundleId: "com.apple.TextEdit", activate: true });
    assert.equal(openDenied.result.isError, true);
    assert.equal(openDenied.result.structuredContent.error.code, "authorityDenied");
    assert.equal(openDenied.result.structuredContent.delivery, "not_dispatched");
    const clipForged = await session.tool("clipboard", { action: "read", grantId: "forged" });
    assert.equal(clipForged.result.isError, true);
    assert.match(clipForged.result.content[0].text, /unknown field/);
    const forged = await session.tool("capabilities", { mode: "foregroundAllowed" });
    assert.equal(forged.result.isError, true);
    assert.match(forged.result.content[0].text, /unknown field/);
    const sensitive = await session.tool("capabilities", { secret: "must-never-appear-in-diagnostics" });
    assert.equal(sensitive.result.isError, true);
    assert.equal(session.diagnostics.includes("must-never-appear-in-diagnostics"), false);
    const badBudget = await session.tool("capabilities", { budgetMs: 0 });
    assert.equal(badBudget.error.code, -32602);
    const following = await session.tool("capabilities");
    const sequence = (id) => Number(id.match(/\d+$/)[0]);
    assert.equal(sequence(following.result.structuredContent.id), Math.max(...responses.map((r) => sequence(r.id))) + 1,
      "Rejected model arguments reached the native connection");
    const discovery = await session.tool("targets", { includeApps: true, includeDisplays: true });
    assert.equal(discovery.result.isError, false);
    assert.ok(Array.isArray(discovery.result.structuredContent.body.data.apps));
    assert.ok(Array.isArray(discovery.result.structuredContent.body.data.displays));
    assert.ok(discovery.result.structuredContent.body.data.displays.some((d) => d.isPrimary && d.scaleFactor > 0));
    const clipMeta = await session.tool("clipboard", { action: "read" });
    assert.equal(clipMeta.result.isError, false);
    assert.equal(clipMeta.result.structuredContent.body.data.text, undefined);
    assert.equal(typeof clipMeta.result.structuredContent.body.data.changeCount, "number");
    const browserStatus = await session.tool("browser", { action: "status" });
    assert.equal(browserStatus.result.isError, false);
    assert.equal(typeof browserStatus.result.structuredContent.data.connected, "boolean");
    const taskStart = await session.tool("session", { action: "start", label: "Verify workflow" });
    assert.equal(taskStart.result.isError, false);
    assert.equal(taskStart.result.structuredContent.data.state, "active");
    assert.equal(taskStart.result.structuredContent.data.taskLabel, "Verify workflow");
    const taskDone = await session.tool("session", { action: "complete", summary: "Verified cleanly", outcome: "completed" });
    assert.equal(taskDone.result.isError, false);
    assert.equal(taskDone.result.structuredContent.data.state, "completed");
    assert.equal(taskDone.result.structuredContent.data.summary, "Verified cleanly");
    const taskStatus = await session.tool("session", { action: "status" });
    assert.equal(taskStatus.result.isError, false);
    assert.equal(taskStatus.result.structuredContent.data.state, "completed");
    assert.equal(taskStatus.result.structuredContent.data.outcome, "completed");
    assert.equal(alive(session.helperPid), true);
  } finally { await session.close(); }
});

test("SIGINT with stdin open shuts down host and persistent helper", { timeout: 10000 }, async () => {
  const session = new Session();
  await session.initialize();
  await session.tool("capabilities");
  await session.close("SIGINT");
});

test("operator foreground grant is explicit and remains process configured", { timeout: 10000 }, async () => {
  const session = new Session(["--allow-foreground"]);
  try {
    await session.initialize();
    const response = await session.tool("capabilities");
    assert.equal(response.result.structuredContent.body.data.mode, "foregroundAllowed");
  } finally { await session.close(); }
});

test("helper death is surfaced without automatic restart", { timeout: 10000 }, async () => {
  const session = new Session();
  try {
    await session.initialize();
    const initial = await session.tool("capabilities");
    assert.equal(initial.result.isError, false);
    assert.ok(session.helperPid);
    process.kill(session.helperPid, "SIGKILL");
    const response = await session.tool("capabilities");
    assert.equal(response.result.isError, true);
    assert.ok(["helper_died", "closed"].includes(response.result.structuredContent.error.code));
    const again = await session.tool("capabilities");
    assert.equal(again.result.isError, true);
    assert.equal(alive(session.helperPid), false);
    assert.equal(session.runtimeStartedEvents.length, 1);
  } finally { await session.close(); }
});

test("modern MCP discovery and per-request metadata work without initialize", { timeout: 10000 }, async () => {
  const session = new Session();
  const meta = { "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/clientInfo": { name: "runtime-modern-tests", version: "1" } };
  try {
    await deadline(session.ready);
    const discovery = await session.request("server/discover", { _meta: meta });
    assert.ok(discovery.result.supportedVersions.includes("2026-07-28"));
    const response = await session.request("tools/call", { name: "capabilities", arguments: {}, _meta: meta });
    assert.equal(response.result.structuredContent.body.data.mode, "backgroundRequired");
  } finally { await session.close(); }
});

test("host admission rejects excess calls before native dispatch", { timeout: 10000 }, async () => {
  const helper = await fakeHelper("block_then_success");
  const session = new Session(["--helper", helper.program]);
  try {
    await session.initialize();
    const results = await Promise.all(Array.from({ length: 32 }, () => session.tool("capabilities")));
    const rejected = results.filter((r) => r.result.structuredContent?.error?.code === "resourceLimit");
    assert.ok(rejected.length >= 16);
    assert.ok(rejected.every((r) => r.result.structuredContent.delivery === "not_dispatched"));
  } finally { await session.close(); await fs.rm(helper.directory, { recursive: true }); }
});

test("MCP cancellation reconciles native progress before reusing the helper", { timeout: 10000 }, async () => {
  const helper = await fakeHelper("cooperative_cancel");
  const session = new Session(["--helper", helper.program]);
  try {
    await session.initialize();
    const before = await session.tool("capabilities");
    const id = ++session.next;
    session.pending.set(id, { resolve() { assert.fail("SDK returned a cancelled request response"); }, reject() {} });
    session.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method: "tools/call", params: {
      name: "act", arguments: { observationId: "fake-observation", target: { pid: 42, windowId: 7 },
        steps: ["first", "second"].map((actionId) => ({ actionId,
          operation: { kind: "press", params: { elementRef: "fake-element" } } })) },
    } }) + "\n");
    await helper.actStarted();
    session.notify("notifications/cancelled", { requestId: id, reason: "test cancellation" });
    const following = await session.tool("capabilities");
    assert.equal(following.result.structuredContent.epoch, before.result.structuredContent.epoch);
    const trace = session.diagnostics.split("\n").flatMap((line) => { try { return [JSON.parse(line)]; } catch { return []; } })
      .find((event) => event.event === "tool_finished" && event.method === "act");
    assert.equal(trace.stopReason, "cancelled");
    assert.equal(trace.delivery, "not_dispatched");
    session.pending.delete(id);
  } finally { await session.close(); await fs.rm(helper.directory, { recursive: true }); }
});

for (const signal of [null, "SIGINT", "SIGTERM"]) {
  test(`${signal || "EOF"} during stalled native hello promptly reaps the helper`, { timeout: 5000 }, async () => {
    const helper = await fakeHelper("handshake_hang");
    const session = new Session(["--helper", helper.program]);
    try {
      await session.initialize();
      // Trigger lazy helper startup (which stalls during hello) without awaiting the call.
      session.tool("capabilities").catch(() => {});
      session.helperPid = await helper.pid();
      const started = performance.now();
      await session.close(signal);
      assert.ok(performance.now() - started < 1500, "Shutdown waited for the hello deadline");
    } finally {
      if (session.child.exitCode === null && session.child.signalCode === null) session.child.kill("SIGTERM");
      await fs.rm(helper.directory, { recursive: true });
    }
  });
}

test("idle MCP session never spawns runtime or acquires session lease", { timeout: 10000 }, async () => {
  const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), "useui-idle-cache-"));
  const session = new Session([], { USEUI_CACHE_DIR: cacheDir });
  try {
    await session.initialize();
    await session.request("tools/list", {});
    const status = await session.tool("session", { action: "status" });
    assert.equal(status.result.isError, false);
    assert.equal(status.result.structuredContent.data.state, "idle");
    const browserStatus = await session.tool("browser", { action: "status" });
    assert.equal(browserStatus.result.isError, false);
    const completeIdle = await session.tool("session", { action: "complete", summary: "Nothing to do" });
    assert.equal(completeIdle.result.isError, false);
    assert.equal(session.helperPid, undefined);
    assert.equal(session.runtimeStartedEvents.length, 0);
    await assert.rejects(fs.access(path.join(cacheDir, "sessions.json")));
  } finally {
    await session.close();
    await fs.rm(cacheDir, { recursive: true, force: true });
  }
});

test("idle hibernation reaps helper, releases lease, and wakes cleanly on next call", { timeout: 10000 }, async () => {
  const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), "useui-hibernate-cache-"));
  const session = new Session([], {
    USEUI_CACHE_DIR: cacheDir,
    USEUI_VISUAL_FEEDBACK: "0",
    USEUI_IDLE_TIMEOUT_MS: "400",
  });
  try {
    await session.initialize();
    const first = await session.tool("capabilities");
    assert.equal(first.result.isError, false);
    const firstPid = session.helperPid;
    const firstEpoch = first.result.structuredContent.epoch;
    assert.ok(firstPid && alive(firstPid));

    // Wait for idle hibernation event (<= 2s).
    for (let i = 0; i < 60 && session.hibernatedEvents.length === 0; i++) {
      await new Promise((r) => setTimeout(r, 50));
    }
    assert.equal(session.hibernatedEvents.length, 1);
    assert.equal(session.hibernatedEvents[0].helperPid, firstPid);
    assert.equal(alive(firstPid), false);

    // Session lease should be released after hibernation.
    const records = JSON.parse(await fs.readFile(path.join(cacheDir, "sessions.json"), "utf8"));
    assert.equal(records.length, 0);

    // Next call cleanly spawns a fresh runtime with a new epoch.
    const second = await session.tool("capabilities");
    assert.equal(second.result.isError, false);
    assert.equal(session.runtimeStartedEvents.length, 2);
    assert.notEqual(second.result.structuredContent.epoch, firstEpoch);
    assert.ok(alive(session.helperPid));
  } finally {
    await session.close();
    await fs.rm(cacheDir, { recursive: true, force: true });
  }
});

test("concurrent active sessions elect one menu bar leader and fail over cleanly", { timeout: 15000 }, async () => {
  // Keep path short for macOS AF_UNIX sun_path (104-byte limit).
  const cacheDir = await fs.mkdtemp(path.join("/tmp", "useui-mb-"));
  const env = { USEUI_CACHE_DIR: cacheDir, USEUI_VISUAL_FEEDBACK: "1", USEUI_MENUBAR: "1" };
  const first = new Session([], env);
  const second = new Session([], env);
  try {
    await Promise.all([first.initialize(), second.initialize()]);
    // Neither idle session holds the menu bar lock yet.
    await assert.rejects(fs.access(path.join(cacheDir, "menubar.lock")));

    await first.tool("capabilities");
    assert.ok(first.helperPid);
    const lockPath = path.join(cacheDir, "menubar.lock");
    let leaderPid = null;
    for (let i = 0; i < 40; i++) {
      try {
        const text = (await fs.readFile(lockPath, "utf8")).trim();
        if (text) { leaderPid = Number(text); break; }
      } catch {}
      await new Promise((r) => setTimeout(r, 50));
    }
    assert.equal(leaderPid, first.helperPid);

    // Second active session becomes a follower — leader stays first.helperPid.
    await second.tool("capabilities");
    assert.ok(second.helperPid);
    await new Promise((r) => setTimeout(r, 200));
    assert.equal(Number((await fs.readFile(lockPath, "utf8")).trim()), first.helperPid);

    // Closing the leader cleanly hands leadership over to the second runtime.
    await first.close();
    let newLeader = null;
    for (let i = 0; i < 40; i++) {
      const text = (await fs.readFile(lockPath, "utf8")).trim();
      if (Number(text) === second.helperPid) { newLeader = Number(text); break; }
      await new Promise((r) => setTimeout(r, 50));
    }
    assert.equal(newLeader, second.helperPid);
  } finally {
    await first.close().catch(() => {});
    await second.close().catch(() => {});
    await fs.rm(cacheDir, { recursive: true, force: true });
  }
});

test("session complete triggers shorter session_completed_idle hibernation", { timeout: 10000 }, async () => {
  const cacheDir = await fs.mkdtemp(path.join(os.tmpdir(), "useui-completed-cache-"));
  const session = new Session([], {
    USEUI_CACHE_DIR: cacheDir,
    USEUI_VISUAL_FEEDBACK: "0",
    USEUI_IDLE_TIMEOUT_MS: "5000",
    USEUI_COMPLETED_IDLE_TIMEOUT_MS: "250",
  });
  try {
    await session.initialize();
    const first = await session.tool("capabilities");
    assert.equal(first.result.isError, false);
    const firstPid = session.helperPid;
    assert.ok(firstPid && alive(firstPid));

    const started = performance.now();
    const completed = await session.tool("session", { action: "complete", summary: "Finished task" });
    assert.equal(completed.result.isError, false);
    assert.equal(completed.result.structuredContent.data.state, "completed");

    for (let i = 0; i < 60 && session.hibernatedEvents.length === 0; i++) {
      await new Promise((r) => setTimeout(r, 50));
    }
    const elapsed = performance.now() - started;
    assert.equal(session.hibernatedEvents.length, 1);
    assert.equal(session.hibernatedEvents[0].reason, "session_completed_idle");
    assert.equal(session.hibernatedEvents[0].helperPid, firstPid);
    assert.equal(alive(firstPid), false);
    assert.ok(elapsed < 2500, `Expected faster completed hibernation, took ${elapsed}ms`);
  } finally {
    await session.close();
    await fs.rm(cacheDir, { recursive: true, force: true });
  }
});

test("waking runtime during hibernation preserves new telemetry socket and session lease", { timeout: 15000 }, async () => {
  const cacheDir = await fs.mkdtemp(path.join("/tmp", "useui-wake-"));
  const session = new Session([], {
    USEUI_CACHE_DIR: cacheDir,
    USEUI_VISUAL_FEEDBACK: "1",
    USEUI_MENUBAR: "0",
    USEUI_IDLE_TIMEOUT_MS: "300",
  });
  try {
    await session.initialize();
    const first = await session.tool("capabilities");
    assert.equal(first.result.isError, false);
    const firstPid = session.helperPid;
    const records1 = JSON.parse(await fs.readFile(path.join(cacheDir, "sessions.json"), "utf8"));
    assert.equal(records1.length, 1);
    const firstSock = records1[0].telemetrySock;
    assert.ok(firstSock);

    // Wait right until hibernation triggers, then immediately send another call.
    await new Promise((r) => setTimeout(r, 320));
    const second = await session.tool("capabilities");
    assert.equal(second.result.isError, false);
    assert.equal(session.runtimeStartedEvents.length, 2);
    const secondPid = session.helperPid;
    assert.notEqual(secondPid, firstPid);
    assert.equal(alive(firstPid), false);
    assert.ok(alive(secondPid));

    // Verify new lease and generation-scoped telemetry socket remain intact after old runtime exits.
    const records2 = JSON.parse(await fs.readFile(path.join(cacheDir, "sessions.json"), "utf8"));
    assert.equal(records2.length, 1);
    assert.notEqual(records2[0].telemetrySock, firstSock);
    await fs.access(records2[0].telemetrySock);
  } finally {
    await session.close();
    await fs.rm(cacheDir, { recursive: true, force: true });
  }
});

test("SIGKILL of menu bar leader immediately fails over leadership to follower", { timeout: 15000 }, async () => {
  const cacheDir = await fs.mkdtemp(path.join("/tmp", "useui-mbkill-"));
  const env = { USEUI_CACHE_DIR: cacheDir, USEUI_VISUAL_FEEDBACK: "1", USEUI_MENUBAR: "1" };
  const first = new Session([], env);
  const second = new Session([], env);
  try {
    await Promise.all([first.initialize(), second.initialize()]);
    await first.tool("capabilities");
    const lockPath = path.join(cacheDir, "menubar.lock");
    let leaderPid = null;
    for (let i = 0; i < 40; i++) {
      try {
        const text = (await fs.readFile(lockPath, "utf8")).trim();
        if (text) { leaderPid = Number(text); break; }
      } catch {}
      await new Promise((r) => setTimeout(r, 50));
    }
    assert.equal(leaderPid, first.helperPid);

    await second.tool("capabilities");
    assert.ok(second.helperPid);
    await new Promise((r) => setTimeout(r, 200));
    assert.equal(Number((await fs.readFile(lockPath, "utf8")).trim()), first.helperPid);

    // Crash the leader runtime abruptly with SIGKILL; kernel NOTE_EXIT + flock release must wake follower.
    process.kill(first.helperPid, "SIGKILL");
    let newLeader = null;
    for (let i = 0; i < 40; i++) {
      const text = (await fs.readFile(lockPath, "utf8")).trim();
      if (Number(text) === second.helperPid) { newLeader = Number(text); break; }
      await new Promise((r) => setTimeout(r, 50));
    }
    assert.equal(newLeader, second.helperPid);
  } finally {
    await first.close().catch(() => {});
    await second.close().catch(() => {});
    await fs.rm(cacheDir, { recursive: true, force: true });
  }
});
