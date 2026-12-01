# Pi runtime bundle

Bundles the real [Pi](https://github.com/earendil-works/pi) agent harness —
`@earendil-works/pi-agent-core`, `pi-ai` (openai-codex provider → ChatGPT subscription) and
`pi-mcp` (Streamable HTTP MCP client), all pinned to 1.6.0 — into
`../Jarvis/Resources/Pi/pi-runtime.js`, which `Jarvis/Services/Pi/PiRuntime.swift` loads into a
hidden WKWebView. The built output is committed, so Xcode builds need no Node.

```sh
npm ci
npm run build        # minified; MINIFY=0 npm run build for a readable bundle
npm run typecheck
npm test             # Node 25+; exercise the committed bundle with local mock servers
```

The harness checks assistant replies, interruptions, tool calls and large streamed tool lists.
Run `npm test -- --json stats.json` for per-turn bridge traffic and timings.
Use `--bundle PATH` to repeat the same workloads against a previously built bundle.

* `src/main.ts` – `window.jarvis` API (init, listModels, createSession, prompt, abort,
  closeSession, probeMcp) and agent-event → bridge-event mapping.
* `src/bridge.ts` – `webkit.messageHandlers.jarvis` RPC and the `fetch` shim that proxies all
  HTTP(S) to URLSession in Swift (streamed bodies, AbortSignal support).
* `shims/` – inert stand-ins for Node built-ins used only by Node-only code paths, a sha256
  `node:crypto` subset, and a `Buffer` global.
