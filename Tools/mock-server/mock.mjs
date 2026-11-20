// Mock ChatGPT Codex backend (SSE Responses protocol) + Streamable HTTP MCP server.
import http from "node:http";
import { appendFileSync, writeFileSync } from "node:fs";

const LOG = new URL("./requests.log", import.meta.url).pathname; // gitignored
writeFileSync(LOG, "");
const log = (o) => appendFileSync(LOG, JSON.stringify(o) + "\n");

function sse(res, events) {
  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
  let i = 0;
  const tick = () => {
    if (i >= events.length) { res.end(); return; }
    res.write(`event: ${events[i].type}\ndata: ${JSON.stringify(events[i])}\n\n`);
    i++;
    setTimeout(tick, 15);
  };
  tick();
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

const codex = http.createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const parsed = body ? JSON.parse(body) : {};
    log({ server: "codex", method: req.method, url: req.url, headers: req.headers, body: parsed });
    if (req.url !== "/backend-api/codex/responses") { res.writeHead(404); res.end("not found"); return; }
    if (!String(req.headers.authorization || "").startsWith("Bearer ") || !req.headers["chatgpt-account-id"]) {
      res.writeHead(401); res.end(JSON.stringify({ error: { message: "missing auth" } })); return;
    }
    const input = parsed.input || [];
    const outputs = input.filter((i) => i.type === "function_call_output");
    const lastUser = [...input].reverse().find((i) => i.role === "user");
    const userText = JSON.stringify(lastUser?.content ?? "");
    const lastItem = [...input].reverse().find((i) => i.type !== "configuration_update");
    if (lastItem?.type === "function_call_output") {
      const out = typeof lastItem.output === "string" ? lastItem.output : JSON.stringify(lastItem.output);
      return sse(res, textEvents(`Tool said: ${out.replace(/\s+/g, " ").slice(0, 160)}`));
    }
    // Memory + skills scenarios (checked before the generic ones).
    if (/please remember/i.test(userText)) return sse(res, callEvents("remember", { fact: "Favorite airline is TAP Air Portugal" }));
    if (/what do you know/i.test(userText)) {
      const dev = input.find((i) => (i.role === "developer" || i.role === "system") && typeof i.content === "string");
      const text = typeof dev?.content === "string" ? dev.content : JSON.stringify(dev?.content ?? "");
      const mem = (text.match(/What you remember[^\n]*\n((?:- \[[a-z0-9]+\][^\n]*\n?)+)/) || [])[1] || "NONE";
      const skills = (text.match(/<available_skills>\n([\s\S]*?)<\/available_skills>/) || [])[1] || "NONE";
      return sse(res, textEvents(`MEMORY: ${mem.trim()} SKILLS: ${skills.trim()}`));
    }
    if (/make a skill/i.test(userText)) return sse(res, callEvents("create_skill", { name: "Trip Prep", description: "Use when the user is preparing for a trip.", instructions: "1. Call current_datetime.\n2. Call web_search for the destination weather.\n3. Summarize in two sentences." }));
    if (/use trip prep/i.test(userText)) return sse(res, callEvents("load_skill", { name: "trip-prep" }));
    if (/look for skills/i.test(userText)) return sse(res, callEvents("find_skills", { query: "pdf" }));
    if (/install the pdf skill/i.test(userText)) return sse(res, callEvents("install_skill", { id: "anthropics/skills/pdf" }));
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

const BASE = "http://127.0.0.1:18456";
let registrations = 0, refreshes = 0;
function json(res, status, obj, extra = {}) { res.writeHead(status, { "content-type": "application/json", ...extra }); res.end(JSON.stringify(obj)); }
const mcp = http.createServer((req, res) => {
  let body = "";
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
      if (f.get("grant_type") === "refresh_token" && f.get("refresh_token") === "r1" && f.get("resource") === BASE + "/mcp-auth") { refreshes++;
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
    if (!("id" in msg)) { res.writeHead(202); res.end(); return; }
    let result;
    if (msg.method === "initialize") {
      result = { protocolVersion: msg.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "mock-mcp", version: "1.0.0" } };
      res.setHeader("mcp-session-id", "sess-123");
    } else if (msg.method === "tools/list") {
      result = { tools: [
        { name: "add", description: "Add two numbers", inputSchema: { type: "object", properties: { a: { type: "number" }, b: { type: "number" } }, required: ["a", "b"] } },
        { name: "echo", description: "Echo text", inputSchema: { type: "object", properties: { text: { type: "string" } } } },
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
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }));
  });
});

codex.listen(18455, "127.0.0.1");
mcp.listen(18456, "127.0.0.1");
console.log("mock up");
