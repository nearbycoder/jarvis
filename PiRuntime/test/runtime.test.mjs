// Headless check of the built Pi bundle: this script plays the Swift host (PiRuntime.swift) for
// `pi-runtime.js` and runs agent turns against the mock servers in Tools/mock-server.
//
//   node test/runtime.test.mjs [--bundle path/to/pi-runtime.js] [--json stats.json] [--allow-failures] [--skip-deadline]
//
// It verifies the bridge protocol (ready, token, fetch proxy, native tools, MCP tools, events) and
// reports what crosses the JS → host bridge per turn. Needs Node 25+ (native `Uint8Array.fromBase64`).
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";
import vm from "node:vm";

const node = globalThis.process; // hidden from the bundle below, which must see a browser-like global
const here = dirname(fileURLToPath(import.meta.url));
const args = node.argv.slice(2);
const option = (name) => (args.includes(name) ? args[args.indexOf(name) + 1] : undefined);
const bundlePath = resolve(option("--bundle") ?? resolve(here, "../../Jarvis/Resources/Pi/pi-runtime.js"));
const allowFailures = args.includes("--allow-failures");

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------------------------------------------------------------------------------------------
// Mock servers

const mock = spawn(node.execPath, [resolve(here, "../../Tools/mock-server/mock.mjs")], {
  stdio: ["ignore", "ignore", "inherit", "ipc"],
  env: { ...node.env, MOCK_CODEX_PORT: "0", MOCK_MCP_PORT: "0", MOCK_LOG: "" },
});
node.on("exit", () => mock.kill());
// Fail the process even if a broken runtime never replies to the host.
const watchdog = setTimeout(() => { console.error("runtime harness timed out"); node.exit(1); }, 90_000);
const { codexURL: CODEX, mcpURL: MCP } = await new Promise((ready, fail) => {
  mock.once("message", ready);
  mock.once("error", fail);
  mock.once("exit", (code) => fail(new Error(`mock server exited (${code})`)));
});

// ---------------------------------------------------------------------------------------------
// The host side of the bridge

const nativeFetch = globalThis.fetch; // the bundle replaces globalThis.fetch with its bridged version
const b64url = (s) => Buffer.from(s).toString("base64url");
const fakeJWT = `${b64url('{"alg":"none","typ":"JWT"}')}.${b64url('{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_test"},"exp":4102444800}')}.sig`;

const host = {
  ready: Promise.withResolvers(),
  events: [], // { sessionId, event }
  traffic: { messages: 0, bytes: 0, byKind: {} }, // everything the bundle posts to the host
  chunksIn: 0,
  logs: [],
  toolDelayMs: 0,
  delayedTools: new Map(),
  cancelledTools: 0,
  tracedBodies: undefined,
  fetches: new Map(),

  record(message) {
    const kind = message.op === "event" ? `event:${message.event.type}` : message.op;
    const bytes = Buffer.byteLength(JSON.stringify(message));
    this.traffic.messages += 1;
    this.traffic.bytes += bytes;
    const slot = (this.traffic.byKind[kind] ??= { messages: 0, bytes: 0 });
    slot.messages += 1;
    slot.bytes += bytes;
  },

  async handle(message) {
    this.record(message);
    switch (message.op) {
      case "ready":
        this.ready.resolve();
        return true;
      case "log":
        this.logs.push(`${message.level}: ${message.message}`);
        return null;
      case "token":
        return fakeJWT;
      case "event":
        this.events.push({ sessionId: message.sessionId, turn: message.turn, event: message.event });
        return null;
      case "tool": {
        if (this.toolDelayMs) {
          const controller = new AbortController();
          this.delayedTools.set(message.callId, { controller, sessionId: message.sessionId, turn: message.turn });
          try {
            await delay(this.toolDelayMs, undefined, { signal: controller.signal });
          } catch (error) {
            if (controller.signal.aborted) this.cancelledTools++;
            throw error;
          } finally {
            this.delayedTools.delete(message.callId);
          }
        }
        if (message.name === "current_datetime") return { output: "Local: Tuesday noon", isError: false };
        if (message.name === "create_html_file") {
          const args = JSON.parse(message.arguments);
          expect(args.html === "<!doctype html><title>Report</title>" + "<p>Row of the generated report.</p>".repeat(1900),
            "Native host received incomplete HTML");
          return { output: "[file:abc12345] Created the document.", isError: false };
        }
        return { output: `Unknown tool ${message.name}`, isError: true };
      }
      case "toolAbort": {
        const call = this.delayedTools.get(message.callId);
        if (call?.sessionId === message.sessionId && call.turn === message.turn) call.controller.abort();
        return null;
      }
      case "fetchStart":
        return this.startFetch(message);
      case "fetchAbort":
        this.fetches.get(message.id)?.abort();
        this.fetches.delete(message.id);
        return null;
      default:
        throw new Error(`Unknown op ${message.op}`);
    }
  },

  async startFetch({ id, url, method, headers, body }) {
    const controller = new AbortController();
    this.fetches.set(id, controller);
    if (this.tracedBodies && body) this.tracedBodies.push(Buffer.from(body, "base64").toString("utf8"));
    const response = await nativeFetch(url, {
      method,
      headers,
      body: body ? Buffer.from(body, "base64") : undefined,
      signal: controller.signal,
    }).catch((error) => { this.fetches.delete(id); throw error; });
    const skip = new Set(["content-encoding", "content-length", "transfer-encoding"]);
    const head = { status: response.status, statusText: response.statusText, headers: [...response.headers].filter(([k]) => !skip.has(k)) };
    // Like PiFetchProxy: the head resolves first, the body follows as base64 chunks.
    void (async () => {
      try {
        if (response.body) {
          for await (const chunk of response.body) {
            if (!this.fetches.has(id)) return;
            this.chunksIn += 1;
            globalThis.jarvis.__fetchChunk(id, Buffer.from(chunk).toString("base64"));
          }
        }
        if (this.fetches.delete(id)) globalThis.jarvis.__fetchEnd(id);
      } catch (error) {
        if (this.fetches.delete(id)) globalThis.jarvis.__fetchError(id, String(error?.message ?? error));
      }
    })();
    return head;
  },
};

// WebKit has no `process`; with it visible, pi-ai takes Node-only paths (e.g. zstd request bodies).
delete globalThis.process;
globalThis.window = globalThis;
globalThis.addEventListener ??= () => {};
globalThis.webkit = { messageHandlers: { jarvis: { postMessage: (message) => host.handle(message) } } };

const source = readFileSync(bundlePath, "utf8");
const evalStart = performance.now();
vm.runInThisContext(source, { filename: bundlePath });
const evalMs = performance.now() - evalStart;
await host.ready.promise;
const jarvis = globalThis.jarvis;

// ---------------------------------------------------------------------------------------------
// Helpers

const results = [];
async function stage(name, body) {
  const start = performance.now();
  try {
    const detail = await body();
    results.push({ name, ok: true, ms: performance.now() - start, detail: String(detail ?? "") });
  } catch (error) {
    results.push({ name, ok: false, ms: performance.now() - start, detail: String(error?.message ?? error) });
  }
  const r = results.at(-1);
  console.log(`${r.ok ? "PASS" : "FAIL"} ${name.padEnd(30)} ${r.ms.toFixed(0).padStart(6)} ms  ${r.detail.slice(0, 110)}`);
}

function expect(condition, message) {
  if (!condition) throw new Error(message);
}

/** Runs one turn to `agentEnd` and returns its events plus what it sent over the bridge. */
let nextTurn = 0;
async function turn(sessionId, text, { timeoutMs = 15_000 } = {}) {
  const id = ++nextTurn;
  const from = host.events.length;
  const before = structuredClone(host.traffic);
  await jarvis.prompt({ sessionId, text, turn: id });
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const received = host.events.slice(from)
      .filter((e) => e.sessionId === sessionId && (e.turn === undefined || e.turn === id)).map((e) => e.event);
    const end = received.findIndex((event) => event.type === "agentEnd");
    if (end >= 0) {
      // PiSession finishes its AsyncThrowingStream as soon as it sees this turn's end.
      const events = received.slice(0, end + 1);
      return {
        events,
        text: events.filter((e) => e.type === "textDelta").map((e) => e.delta).join(""),
        tools: events.filter((e) => e.type === "toolFinished"),
        error: events.find((e) => e.type === "error")?.message,
        messages: host.traffic.messages - before.messages,
        bytes: host.traffic.bytes - before.bytes,
      };
    }
    expect(Date.now() < deadline, `turn "${text}" did not finish`);
    await sleep(5);
  }
}

const nativeTools = [
  { name: "current_datetime", description: "Current date and time", parameters: { type: "object", properties: {} } },
  {
    name: "create_html_file",
    description: "Create an HTML document",
    parameters: { type: "object", properties: { title: { type: "string" }, html: { type: "string" } }, required: ["title", "html"] },
  },
];
const stats = { bundle: bundlePath, bundleBytes: Buffer.byteLength(source), evalMs, turns: {}, mcpSse: {} };

// ---------------------------------------------------------------------------------------------
// Stages

await stage("init + models", async () => {
  const info = await jarvis.init({ baseUrl: `${CODEX}/backend-api` });
  const models = await jarvis.listModels();
  expect(models.length > 0, "no models");
  return `runtime ${info.version}, ${models.length} models`;
});

await stage("mcp probe", async () => {
  const tools = await jarvis.probeMcp({ id: "mock", name: "mock_math", url: `${MCP}/mcp`, headers: {} });
  expect(tools.some((t) => t.name === "add"), `tools: ${JSON.stringify(tools)}`);
  return tools.map((t) => t.name).join(", ");
});

await stage("session", async () => {
  const created = await jarvis.createSession({
    id: "s1",
    systemPrompt: "You are a test.",
    modelId: "gpt-6.2-sol",
    reasoning: "low",
    history: [{ role: "user", text: "hi" }, { role: "assistant", text: "hello" }],
    mcpServers: [{ id: "mock", name: "mock_math", url: `${MCP}/mcp`, headers: {} }],
    nativeTools,
    sections: { memory: "<memory>\nNothing yet.\n</memory>" },
  });
  expect(created.tools.includes("mcp__mock_math__add"), `tools: ${created.tools}`);
  expect(created.warnings.length === 0, `warnings: ${created.warnings}`);
  return created.tools.join(", ");
});

await stage("turn: text", async () => {
  const t = await turn("s1", "Say hello");
  expect(!t.error, t.error);
  expect(t.text.startsWith("Hello from the mock Codex backend!"), `text: ${t.text}`);
  stats.turns.text = { messages: t.messages, bytes: t.bytes, replyChars: t.text.length };
  return `${t.text} — ${t.messages} bridge messages, ${t.bytes} bytes`;
});

await stage("turn: native tool", async () => {
  const t = await turn("s1", "What time is it?");
  expect(!t.error, t.error);
  expect(t.tools[0]?.name === "current_datetime" && t.text.includes("Tuesday noon"), `tools ${JSON.stringify(t.tools)} text ${t.text}`);
  return t.text;
});

await stage("turn: mcp tool", async () => {
  const t = await turn("s1", "Use mcp to add numbers");
  expect(!t.error, t.error);
  expect(t.tools[0]?.output === "sum=42", `tools ${JSON.stringify(t.tools)}`);
  return `${t.tools[0].name} → ${t.tools[0].output}`;
});

await stage("turn: long reply (200 words)", async () => {
  const t = await turn("s1", "Reply slow please", { timeoutMs: 30_000 });
  expect(!t.error, t.error);
  expect(t.text === Array.from({ length: 200 }, (_, i) => `word${i}`).join(" "), `text ends: ${t.text.slice(-40)}`);
  stats.turns.longReply = { messages: t.messages, bytes: t.bytes, replyChars: t.text.length };
  return `${t.text.length} chars — ${t.messages} bridge messages, ${t.bytes} bytes (${(t.bytes / t.text.length).toFixed(1)} bytes per reply char)`;
});

await stage("turn: 64 KB document tool call", async () => {
  const t = await turn("s1", "Write a big document");
  expect(!t.error, t.error);
  expect(t.tools[0]?.name === "create_html_file" && !t.tools[0].isError, `tools ${JSON.stringify(t.tools).slice(0, 200)}`);
  stats.turns.documentTool = { messages: t.messages, bytes: t.bytes };
  return `${t.messages} bridge messages, ${t.bytes} bytes`;
});

await stage("sections update in place", async () => {
  await jarvis.updateSections({ sessionId: "s1", sections: { memory: "<memory>\n- [abc123] Likes tea\n</memory>" } });
  const t = await turn("s1", "What do you know about me?");
  expect(t.text.includes("Likes tea"), `text: ${t.text}`);
  return t.text;
});

await stage("interrupt during a tool, then ask", async () => {
  // The user interrupts while a native tool is still running and immediately asks something else.
  // The new request must get its own reply.
  host.toolDelayMs = 1500;
  try {
    const cancelled = host.cancelledTools;
    const interrupted = ++nextTurn;
    await jarvis.prompt({ sessionId: "s1", text: "What time is it?", turn: interrupted });
    const deadline = Date.now() + 6000;
    while (host.delayedTools.size === 0) {
      expect(Date.now() < deadline, "the interrupted tool never started");
      await sleep(5);
    }
    // A steer queued behind the tool is also cancelled, and must never enter the next request.
    const steering = ++nextTurn;
    const discarded = "DISCARDED_STEER";
    await jarvis.prompt({ sessionId: "s1", text: discarded, turn: steering });
    const started = performance.now();
    jarvis.abort({ sessionId: "s1", turn: steering });
    host.tracedBodies = [];
    const reply = await turn("s1", "Say hello", { timeoutMs: 6000 });
    stats.interrupt = { replied: reply.text.startsWith("Hello from the mock"), msToEnd: Math.round(performance.now() - started) };
    expect(stats.interrupt.replied, `replacement stream ended with text "${reply.text}"`);
    expect(!host.tracedBodies.some((body) => body.includes(discarded)), "cancelled steering reached the model");
    expect(host.cancelledTools === cancelled + 1, "native tool continued running after interruption");
    return `replacement reply completed in ${stats.interrupt.msToEnd} ms`;
  } finally {
    host.toolDelayMs = 0;
    host.tracedBodies = undefined;
  }
});

await stage("unreachable MCP server", async () => {
  const started = performance.now();
  const created = await jarvis.createSession({
    id: "s2",
    systemPrompt: "test",
    modelId: "gpt-6.2-sol",
    history: [],
    mcpServers: [{ id: "dead", name: "dead", url: "http://127.0.0.1:9/mcp", headers: {} }],
    nativeTools: [],
  });
  expect(created.warnings.length === 1, `warnings: ${created.warnings}`);
  await jarvis.closeSession({ sessionId: "s2" });
  return `reported as unavailable in ${(performance.now() - started).toFixed(0)} ms`;
});

for (const kib of [256, 1024, 4096]) {
  await stage(`mcp SSE event ${kib} KiB`, async () => {
    const started = performance.now();
    const tools = await jarvis.probeMcp({ id: "sse", name: "sse", url: `${MCP}/mcp-sse?pad=${kib}`, headers: {} });
    const ms = performance.now() - started;
    expect(tools.length === 2 && tools[1]?.description === "Echo text" + " padding".repeat(kib * 128), "incomplete tool list");
    stats.mcpSse[kib] = Math.round(ms * 10) / 10;
    return `${ms.toFixed(1)} ms`;
  });
}

await stage("MCP Unicode event on open stream", async () => {
  const tools = await jarvis.probeMcp({ id: "unicode", name: "Unicode", url: `${MCP}/mcp-sse?pad=64&unicode&open` });
  expect(tools[1]?.description === "Echo text" + " row🟢".repeat(64 * 128), "lost a multibyte character");
  return "received the complete event before EOF";
});

if (!args.includes("--skip-deadline")) {
  await stage("stalled MCP connection deadline", async () => {
    const created = await jarvis.createSession({
      id: "stalled", systemPrompt: "test", modelId: "gpt-6.2-sol",
      mcpServers: [{ id: "stalled", name: "stalled", url: `${MCP}/mcp-stall` }],
    });
    expect(created.warnings.some((warning) => warning.includes("no response within 15 s")), String(created.warnings));
    await jarvis.closeSession({ sessionId: "stalled" });
    return "started the session and reported the stalled server";
  });
}

await stage("close session", async () => {
  await jarvis.closeSession({ sessionId: "s1" });
  return "closed";
});

// ---------------------------------------------------------------------------------------------

const failed = results.filter((r) => !r.ok);
stats.results = results;
stats.traffic = host.traffic;
console.log(`\n${results.length - failed.length}/${results.length} passed · bundle ${(stats.bundleBytes / 1024).toFixed(1)} KiB, evaluated in ${evalMs.toFixed(1)} ms`);
if (option("--json")) writeFileSync(option("--json"), JSON.stringify(stats, null, 2));
if (host.logs.some((l) => l.startsWith("error"))) console.log("runtime errors:\n  " + host.logs.filter((l) => l.startsWith("error")).join("\n  "));
mock.kill();
clearTimeout(watchdog);
node.exit(failed.length === 0 || allowFailures ? 0 : 1);
