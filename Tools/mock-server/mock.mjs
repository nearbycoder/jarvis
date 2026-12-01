// Mock ChatGPT Codex backend (SSE Responses protocol) + Streamable HTTP MCP server.
import http from "node:http";
import { appendFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const LOG = process.env.MOCK_LOG ?? fileURLToPath(new URL("./requests.log", import.meta.url));
if (LOG) writeFileSync(LOG, "");
const log = (o) => { if (LOG) appendFileSync(LOG, JSON.stringify(o) + "\n"); };

function sse(res, events, delayMs = 15, initialDelayMs = 0) {
  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
  let i = 0;
  let closed = false;
  res.on("close", () => { closed = true; });
  const tick = () => {
    if (closed) return;
    if (i >= events.length) { res.end(); return; }
    res.write(`event: ${events[i].type}\ndata: ${JSON.stringify(events[i])}\n\n`);
    i++;
    setTimeout(tick, delayMs);
  };
  if (initialDelayMs > 0) setTimeout(tick, initialDelayMs);
  else tick();
}

const usage = { input_tokens: 10, output_tokens: 5, total_tokens: 15, input_tokens_details: { cached_tokens: 0 } };

function textEvents(text) {
  const id = "msg_" + Math.random().toString(36).slice(2, 8);
  const ev = [{ type: "response.created", response: { id: "resp_1", status: "in_progress" } },
    { type: "response.output_item.added", output_index: 0, item: { type: "message", id, role: "assistant", content: [], status: "in_progress" } }];
  for (const w of text.match(/\S+\s*/g)) ev.push({ type: "response.output_text.delta", output_index: 0, content_index: 0, item_id: id, delta: w });
  ev.push({ type: "response.output_item.done", output_index: 0, item: { type: "message", id, role: "assistant", status: "completed", content: [{ type: "output_text", text, annotations: [] }] } });
  ev.push({ type: "response.completed", response: { id: "resp_1", status: "completed", usage } });
  return ev;
}

function callEvents(name, args) {
  const id = "fc_" + Math.random().toString(36).slice(2, 8);
  const call_id = "call_" + Math.random().toString(36).slice(2, 8);
  const a = JSON.stringify(args);
  return [{ type: "response.created", response: { id: "resp_2", status: "in_progress" } },
    { type: "response.output_item.added", output_index: 0, item: { type: "function_call", id, call_id, name, arguments: "", status: "in_progress" } },
    { type: "response.function_call_arguments.delta", output_index: 0, item_id: id, delta: a },
    { type: "response.function_call_arguments.done", output_index: 0, item_id: id, arguments: a },
    { type: "response.output_item.done", output_index: 0, item: { type: "function_call", id, call_id, name, arguments: a, status: "completed" } },
    { type: "response.completed", response: { id: "resp_2", status: "completed", usage } }];
}

function wavBuffer(samples, sampleRate = 24000) {
  const bytes = samples.length * 2;
  const buf = Buffer.alloc(44 + bytes);
  buf.write("RIFF", 0);
  buf.writeUInt32LE(36 + bytes, 4);
  buf.write("WAVE", 8);
  buf.write("fmt ", 12);
  buf.writeUInt32LE(16, 16);
  buf.writeUInt16LE(1, 20);
  buf.writeUInt16LE(1, 22);
  buf.writeUInt32LE(sampleRate, 24);
  buf.writeUInt32LE(sampleRate * 2, 28);
  buf.writeUInt16LE(2, 32);
  buf.writeUInt16LE(16, 34);
  buf.write("data", 36);
  buf.writeUInt32LE(bytes, 40);
  for (let i = 0; i < samples.length; i++) {
    const clamped = Math.max(-1, Math.min(1, samples[i]));
    buf.writeInt16LE(Math.round(clamped * 32767), 44 + i * 2);
  }
  return buf;
}

function makeVoiceTestWav(kind) {
  const sr = 24000;
  const duration = 8;
  const n = sr * duration;
  const out = new Float32Array(n);
  let seed = 1337;
  const rand = () => { seed = (seed * 16807) % 2147483647; return (seed / 2147483647) * 2 - 1; };
  for (let i = 0; i < n; i++) {
    const t = i / sr;
    const cycle = t % 1.0;
    const speaking = cycle < 0.72;
    const env = speaking ? Math.sin(Math.PI * (cycle / 0.72)) : 0;
    const f0 = 145 + 6 * Math.sin(2 * Math.PI * 1.2 * t);
    const voice = env * (0.28 * Math.sin(2 * Math.PI * f0 * t)
      + 0.14 * Math.sin(2 * Math.PI * f0 * 2 * t)
      + 0.07 * Math.sin(2 * Math.PI * f0 * 3 * t));
    if (kind === "noisy") {
      out[i] = voice * 0.5 + 0.18 * rand() + 0.12 * Math.sin(2 * Math.PI * 440 * t);
    } else {
      out[i] = voice + 0.0004 * rand();
    }
  }
  return wavBuffer(out, sr);
}

const codex = http.createServer((req, res) => {
  if (req.url === "/voice-clean.wav" || req.url === "/voice-noisy.wav") {
    const wav = makeVoiceTestWav(req.url.includes("noisy") ? "noisy" : "clean");
    res.writeHead(200, { "content-type": "audio/wav", "content-length": String(wav.length), "accept-ranges": "bytes" });
    if (req.method === "HEAD") { res.end(); return; }
    res.end(wav);
    return;
  }
  let body = "";
  req.setEncoding("utf8");
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const parsed = body ? JSON.parse(body) : {};
    log({ server: "codex", method: req.method, url: req.url, headers: req.headers, body: parsed });
    if (req.url !== "/backend-api/codex/responses") { res.writeHead(404); res.end("not found"); return; }
    if (!String(req.headers.authorization || "").startsWith("Bearer ") || !req.headers["chatgpt-account-id"]) {
      res.writeHead(401); res.end(JSON.stringify({ error: { message: "missing auth" } })); return;
    }
    const input = parsed.input || [];
    const lastUser = [...input].reverse().find((i) => i.role === "user");
    const userText = JSON.stringify(lastUser?.content ?? "");
    const lastItem = [...input].reverse().find((i) => i.type !== "configuration_update");
    const allText = JSON.stringify(input);
    const isWorker = allText.includes("Background worker role");
    if (lastItem?.type === "function_call_output") {
      const out = typeof lastItem.output === "string" ? lastItem.output : JSON.stringify(lastItem.output);
      if (isWorker && out.includes("[app:")) {
        return sse(res, textEvents("Your Pomodoro timer app is ready — it includes a 25 minute work timer."));
      }
      if (isWorker && out.includes("[voice:")) {
        return sse(res, textEvents("All set — I cloned the clean narrator voice and switched my voice to it. How do I sound?"));
      }
      if (isWorker && out.includes("Rejected clip:")) {
        return sse(res, callEvents("clone_voice_from_url", {
          url: `${codexURL}/voice-clean.wav`,
          name: "Clean Narrator",
          language: "en",
          apply_to_assistant: true,
        }));
      }
      if (!isWorker && out.includes("[task:")) {
        if (out.toLowerCase().includes("voice")) {
          return sse(res, textEvents("On it — I'm finding a clean solo voice clip and cloning it in the background while we keep talking."));
        }
        return sse(res, textEvents("I've started building your Pomodoro timer app in the background — ask me anything else while it works."));
      }
      if (!isWorker && out.includes("[schedule:")) {
        return sse(res, textEvents("All set — I'll check AI tech news every day at 8:00 AM and send you a notification when it's ready."));
      }
      return sse(res, textEvents(`Tool said: ${out.replace(/\s+/g, " ").slice(0, 160)}`));
    }
    // Voice cloning worker scenario (tries noisy clip first -> rejected -> retries clean solo clip).
    if (isWorker && /WORKER_CLONE_NARRATOR/i.test(userText)) {
      return sse(res, callEvents("clone_voice_from_url", {
        url: `${codexURL}/voice-noisy.wav`,
        name: "Clean Narrator",
        language: "en",
        apply_to_assistant: true,
      }), 15, 250);
    }
    if (!isWorker && /grab a clean narrator voice/i.test(userText)) {
      return sse(res, callEvents("start_background_task", {
        title: "Clone narrator voice",
        kind: "voice",
        prompt: "WORKER_CLONE_NARRATOR: Find a clean solo voice clip with no background noise or other speakers, clone it, and set it as my main voice.",
      }));
    }
    // Scheduled task scenarios.
    if (isWorker && /SCHEDULE_TECH_NEWS/i.test(userText)) {
      return sse(res, textEvents("Daily AI tech news: Open-weights reasoning models hit a new mobile benchmark and Apple expanded on-device Core ML support."), 15, 250);
    }
    if (isWorker && /SCHEDULE_ONESHOT_CHECK/i.test(userText)) {
      return sse(res, textEvents("One-shot check complete: Flights to Tokyo dropped by 12 percent today."), 15, 150);
    }
    if (!isWorker && /every day at 8am give me tech news/i.test(userText)) {
      return sse(res, callEvents("create_scheduled_task", {
        title: "Daily AI tech news",
        prompt: "SCHEDULE_TECH_NEWS: Fetch today's top AI tech news headlines and summarize them concisely.",
        schedule_type: "daily",
        time: "08:00",
        notify: true,
      }));
    }
    // Multi-processor background worker scenarios.
    if (isWorker && /WORKER_BUILD_POMODORO/i.test(userText)) {
      return sse(res, callEvents("create_app", {
        name: "Pomodoro Timer",
        html: "<!doctype html><meta charset=utf-8><h1>Pomodoro 25:00</h1>",
        description: "25/5 Pomodoro timer",
        symbol: "timer",
        color: "orange",
      }), 15, 1400);
    }
    if (isWorker && /WORKER_SLOW_JOB/i.test(userText)) {
      return sse(res, textEvents("Finished slow background worker job."), 20, 1200);
    }
    if (!isWorker && /build me a pomodoro app/i.test(userText)) {
      return sse(res, callEvents("start_background_task", {
        title: "Pomodoro timer app",
        kind: "app",
        prompt: "WORKER_BUILD_POMODORO: Create a self-contained Pomodoro timer app.",
      }));
    }
    if (!isWorker && /what is the news/i.test(userText)) {
      return sse(res, textEvents("Today's top news: Space telescope spots a new exoplanet and clean energy hits a record high."));
    }
    if (!isWorker && /status of background/i.test(userText)) {
      const hasPomodoroTask = allText.includes("Pomodoro timer app");
      const hasPomodoroApp = allText.includes("Pomodoro Timer");
      return sse(res, textEvents(`BG_SYNC task=${hasPomodoroTask} app=${hasPomodoroApp}`));
    }
    if (!isWorker && /detach slow task/i.test(userText)) {
      const words = Array.from({ length: 24 }, (_, i) => `chunk${i}`).join(" ") + " Detached task completed cleanly.";
      return sse(res, textEvents(words), 65, 50);
    }
    // Memory + skills scenarios (checked before the generic ones).
    if (/please remember/i.test(userText)) return sse(res, callEvents("remember", { fact: "Favorite airline is TAP Air Portugal" }));
    if (/what do you know/i.test(userText)) {
      // Scan the whole request (prompt sections may arrive as later system/config items).
      const facts = [...allText.matchAll(/\[([a-z0-9]{6})\] ([^\\"]+?)(?=\\n|")/g)].map((m) => m[2]);
      const skills = [...allText.matchAll(/- ([a-z0-9-]+): Use when/g)].map((m) => m[1]);
      const memoryBlocks = (allText.match(/<memory>/g) || []).length;
      return sse(res, textEvents(`MEMORY: ${facts.join(" | ") || "NONE"} SKILLS: ${skills.join(",") || "NONE"} BLOCKS: ${memoryBlocks} ITEMS: ${input.length}`));
    }
    if (/make a skill/i.test(userText)) return sse(res, callEvents("create_skill", { name: "Trip Prep", description: "Use when the user is preparing for a trip.", instructions: "1. Call current_datetime.\n2. Call web_search for the destination weather.\n3. Summarize in two sentences." }));
    if (/use trip prep/i.test(userText)) return sse(res, callEvents("load_skill", { name: "trip-prep" }));
    if (/look for skills/i.test(userText)) return sse(res, callEvents("find_skills", { query: "pdf" }));
    if (/install the pdf skill/i.test(userText)) return sse(res, callEvents("install_skill", { id: "anthropics/skills/pdf" }));
    if (/big document/i.test(userText)) {
      // A tool call whose arguments are a whole document (what create_app / create_html_file look like).
      const html = "<!doctype html><title>Report</title>" + "<p>Row of the generated report.</p>".repeat(1900);
      return sse(res, callEvents("create_html_file", { title: "Big report", html }));
    }
    if (/time/i.test(userText)) return sse(res, callEvents("current_datetime", {}));
    if (/mcp/i.test(userText)) {
      const m = body.match(/mcp__[A-Za-z0-9_]+__add/);
      return sse(res, callEvents(m ? m[0] : "mcp_missing", { a: 2, b: 40 }));
    }
    if (/slow/i.test(userText)) {
      const words = Array.from({ length: 200 }, (_, i) => `word${i}`).join(" ");
      return sse(res, textEvents(words));
    }
    sse(res, textEvents(`Hello from the mock Codex backend! History items: ${input.length}.`));
  });
});

let registrations = 0;
function json(res, status, obj, extra = {}) { res.writeHead(status, { "content-type": "application/json", ...extra }); res.end(JSON.stringify(obj)); }

/** Answers as an SSE stream in network-sized pieces, the way servers with large results do. */
function sseReply(res, message, keepOpen) {
  const payload = Buffer.from(`event: message\r\ndata: ${JSON.stringify(message)}\r\n\r\n`);
  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
  for (let offset = 0; offset < payload.length; offset += 16 * 1024) res.write(payload.subarray(offset, offset + 16 * 1024));
  if (!keepOpen) res.end();
}

const mcp = http.createServer((req, res) => {
  let body = "";
  req.setEncoding("utf8");
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    log({ server: "mcp", method: req.method, url: req.url, headers: req.headers, body });
    const path = req.url.split("?")[0];
    // --- OAuth endpoints (MCP authorization spec) ---
    if (path === "/.well-known/oauth-protected-resource/mcp-auth")
      return json(res, 200, { resource: BASE + "/mcp-auth", authorization_servers: [BASE], scopes_supported: ["tools"] });
    if (path === "/.well-known/oauth-authorization-server")
      return json(res, 200, { issuer: BASE, authorization_endpoint: BASE + "/authorize", token_endpoint: BASE + "/token",
        registration_endpoint: BASE + "/register", code_challenge_methods_supported: ["S256"] });
    if (path === "/register") { registrations++; const b = JSON.parse(body);
      return json(res, 201, { client_id: "client-" + registrations, redirect_uris: b.redirect_uris, token_endpoint_auth_method: "none" }); }
    if (path === "/token") { const f = new URLSearchParams(body);
      if (f.get("grant_type") === "refresh_token" && f.get("refresh_token") === "r1" && f.get("resource") === BASE + "/mcp-auth") {
        return json(res, 200, { access_token: "good-token", refresh_token: "r2", expires_in: 3600, token_type: "Bearer" }); }
      return json(res, 400, { error: "invalid_grant" }); }
    // --- Protected MCP endpoints ---
    if (path === "/mcp-auth" && req.headers.authorization !== "Bearer good-token") {
      return json(res, 401, { error: "invalid_token" }, { "www-authenticate": `Bearer resource_metadata="${BASE}/.well-known/oauth-protected-resource/mcp-auth", scope="tools"` });
    }
    if (path === "/mcp-key" && req.headers["x-api-key"] !== "secret-key") {
      return json(res, 401, { error: "missing api key" });
    }
    if (req.method !== "POST") { res.writeHead(405); res.end(); return; }
    const msg = JSON.parse(body);
    if (path === "/mcp-stall" && msg.method === "initialize") return;
    if (!("id" in msg)) { res.writeHead(202); res.end(); return; }
    let result;
    if (msg.method === "initialize") {
      result = { protocolVersion: msg.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "mock-mcp", version: "1.0.0" } };
      res.setHeader("mcp-session-id", "sess-123");
    } else if (msg.method === "tools/list") {
      // `/mcp-sse?pad=<KiB>` pads a description so the reply is one large SSE event.
      const params = new URL(req.url, BASE).searchParams;
      const requested = Number(params.get("pad"));
      const pad = path === "/mcp-sse" && Number.isInteger(requested) && requested >= 0 && requested <= 8192 ? requested : 0;
      const padding = params.has("unicode") ? " row🟢" : " padding";
      result = { tools: [
        { name: "add", description: "Add two numbers", inputSchema: { type: "object", properties: { a: { type: "number" }, b: { type: "number" } }, required: ["a", "b"] } },
        { name: "echo", description: "Echo text" + padding.repeat(pad * 128), inputSchema: { type: "object", properties: { text: { type: "string" } } } },
      ] };
    } else if (msg.method === "tools/call") {
      const { name, arguments: args } = msg.params;
      result = name === "add" ? { content: [{ type: "text", text: `sum=${args.a + args.b}` }] } : { content: [{ type: "text", text: String(args.text) }] };
    } else if (msg.method === "ping") {
      result = {};
    } else {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "no method" } }));
      return;
    }
    if (path === "/mcp-sse") {
      const keepOpen = msg.method === "tools/list" && new URL(req.url, BASE).searchParams.has("open");
      return sseReply(res, { jsonrpc: "2.0", id: msg.id, result }, keepOpen);
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }));
  });
});

function listen(server, port) {
  return new Promise((ready, fail) => {
    server.once("error", fail);
    server.listen(port, "127.0.0.1", () => ready(`http://127.0.0.1:${server.address().port}`));
  });
}
const [codexURL, BASE] = await Promise.all([
  listen(codex, Number(process.env.MOCK_CODEX_PORT ?? 18455)),
  listen(mcp, Number(process.env.MOCK_MCP_PORT ?? 18456)),
]);
process.send?.({ codexURL, mcpURL: BASE });
console.log("mock up");
