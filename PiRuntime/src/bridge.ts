// Low-level JS ⇄ Swift bridge.
//
// JS → Swift: `webkit.messageHandlers.jarvis.postMessage(msg)`; the Swift side is a
// WKScriptMessageHandlerWithReply, so every post returns a Promise with Swift's reply.
// Swift → JS: `window.jarvis.*` functions (see main.ts) and the `__fetch*` callbacks below,
// invoked with evaluateJavaScript / callAsyncJavaScript.

declare global {
  interface Window {
    webkit?: { messageHandlers?: Record<string, { postMessage(message: unknown): Promise<unknown> }> };
  }
}

type HostMessage =
  | { op: "ready"; version: string }
  | { op: "log"; level: "debug" | "info" | "warn" | "error"; message: string }
  | { op: "token" }
  | { op: "event"; sessionId: string; event: BridgeEvent }
  | { op: "tool"; sessionId: string; callId: string; name: string; arguments: string }
  | { op: "fetchStart"; id: string; url: string; method: string; headers: [string, string][]; body?: string }
  | { op: "fetchAbort"; id: string };

export type BridgeEvent =
  | { type: "textDelta"; delta: string }
  | { type: "thinkingDelta"; delta: string }
  | { type: "toolPreparing"; name: string }
  | { type: "toolStarted"; id: string; name: string; arguments: string }
  | { type: "toolFinished"; id: string; name: string; output: string; isError: boolean }
  | { type: "messageCompleted"; text: string }
  | { type: "agentEnd" }
  | { type: "error"; message: string };

function handler() {
  const h = window.webkit?.messageHandlers?.jarvis;
  if (!h) throw new Error("Jarvis host bridge is not available");
  return h;
}

export function post<T = unknown>(message: HostMessage): Promise<T> {
  return handler().postMessage(message) as Promise<T>;
}

/** Fire-and-forget post; failures are swallowed (the host may be tearing down). */
export function notify(message: HostMessage): void {
  try {
    void handler().postMessage(message).catch(() => {});
  } catch {
    /* host gone */
  }
}

export function log(level: "debug" | "info" | "warn" | "error", ...parts: unknown[]): void {
  const message = parts
    .map((p) => (p instanceof Error ? `${p.name}: ${p.message}` : typeof p === "string" ? p : safeJson(p)))
    .join(" ");
  notify({ op: "log", level, message });
}

function safeJson(value: unknown): string {
  try {
    return JSON.stringify(value);
  } catch {
    return String(value);
  }
}

// ---------------------------------------------------------------------------------------------
// Base64 helpers (chunks cross the bridge as base64 strings).

const textEncoder = new TextEncoder();
const uint8FromBase64 = (Uint8Array as unknown as { fromBase64?: (b64: string) => Uint8Array }).fromBase64;
const uint8ToBase64 = (Uint8Array.prototype as unknown as { toBase64?: () => string }).toBase64;

export function bytesToBase64(bytes: Uint8Array): string {
  if (uint8ToBase64) return uint8ToBase64.call(bytes);
  let binary = "";
  const step = 0x8000;
  for (let i = 0; i < bytes.length; i += step) {
    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + step) as unknown as number[]);
  }
  return btoa(binary);
}

export function base64ToBytes(b64: string): Uint8Array {
  if (uint8FromBase64) return uint8FromBase64(b64);
  const binary = atob(b64);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
  return out;
}

// ---------------------------------------------------------------------------------------------
// fetch shim: every http(s) request made by pi (LLM provider, MCP transports) is executed by
// URLSession in Swift. That sidesteps CORS (the page origin is a custom scheme) and lets Swift
// own networking. The response body streams back chunk-by-chunk into a ReadableStream.

type PendingFetch = {
  controller: ReadableStreamDefaultController<Uint8Array>;
  done: boolean;
};

const pending = new Map<string, PendingFetch>();
let fetchCounter = 0;
const nativeFetch = globalThis.fetch?.bind(globalThis);

const NULL_BODY_STATUSES = new Set([101, 103, 204, 205, 304]);

async function bodyToBase64(body: BodyInit | null | undefined): Promise<string | undefined> {
  if (body == null) return undefined;
  if (typeof body === "string") return bytesToBase64(textEncoder.encode(body));
  if (body instanceof Uint8Array) return bytesToBase64(body);
  if (body instanceof ArrayBuffer) return bytesToBase64(new Uint8Array(body));
  if (ArrayBuffer.isView(body)) return bytesToBase64(new Uint8Array(body.buffer, body.byteOffset, body.byteLength));
  if (body instanceof URLSearchParams) return bytesToBase64(textEncoder.encode(body.toString()));
  if (body instanceof Blob) return bytesToBase64(new Uint8Array(await body.arrayBuffer()));
  // FormData / ReadableStream: let Response serialize it.
  const buf = await new Response(body as BodyInit).arrayBuffer();
  return bytesToBase64(new Uint8Array(buf));
}

function abortError(reason?: unknown): Error {
  if (reason instanceof Error) return reason;
  try {
    return new DOMException("The operation was aborted.", "AbortError");
  } catch {
    const e = new Error("The operation was aborted.");
    e.name = "AbortError";
    return e;
  }
}

export async function bridgedFetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
  let url: string;
  let method = init?.method;
  let headers = new Headers(init?.headers);
  let body: BodyInit | null | undefined = init?.body;
  let signal = init?.signal ?? undefined;

  if (typeof Request !== "undefined" && input instanceof Request) {
    url = input.url;
    method = method ?? input.method;
    if (!init?.headers) headers = new Headers(input.headers);
    if (body === undefined && input.body) body = await input.arrayBuffer();
    signal = signal ?? input.signal;
  } else {
    url = input instanceof URL ? input.href : String(input);
  }

  if (!/^https?:/i.test(url)) {
    if (!nativeFetch) throw new TypeError(`fetch unavailable for ${url}`);
    return nativeFetch(input as RequestInfo, init);
  }
  if (signal?.aborted) throw abortError(signal.reason);

  const id = `f${++fetchCounter}`;
  let controllerRef!: ReadableStreamDefaultController<Uint8Array>;
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      controllerRef = controller;
    },
    cancel() {
      const entry = pending.get(id);
      if (entry && !entry.done) {
        entry.done = true;
        pending.delete(id);
        notify({ op: "fetchAbort", id });
      }
    },
  });
  const entry: PendingFetch = { controller: controllerRef, done: false };
  pending.set(id, entry);

  const onAbort = () => {
    if (entry.done) return;
    entry.done = true;
    pending.delete(id);
    try {
      entry.controller.error(abortError(signal?.reason));
    } catch {
      /* already closed */
    }
    notify({ op: "fetchAbort", id });
  };
  signal?.addEventListener("abort", onAbort, { once: true });

  const headerList: [string, string][] = [];
  headers.forEach((value, key) => headerList.push([key, value]));

  let head: { status: number; statusText: string; headers: [string, string][]; url?: string };
  try {
    head = await post({
      op: "fetchStart",
      id,
      url,
      method: (method ?? "GET").toUpperCase(),
      headers: headerList,
      body: await bodyToBase64(body),
    });
  } catch (error) {
    signal?.removeEventListener("abort", onAbort);
    pending.delete(id);
    entry.done = true;
    if (signal?.aborted) throw abortError(signal.reason);
    throw new TypeError(`Network request failed: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (signal?.aborted) throw abortError(signal.reason);

  // Remove the abort listener once the body finishes.
  const cleanup = () => signal?.removeEventListener("abort", onAbort);
  (entry as PendingFetch & { cleanup?: () => void }).cleanup = cleanup;

  const responseHeaders = new Headers();
  for (const [k, v] of head.headers) {
    try {
      responseHeaders.append(k, v);
    } catch {
      /* forbidden header names are dropped */
    }
  }
  const nullBody = NULL_BODY_STATUSES.has(head.status);
  if (nullBody) {
    // Drain/close the stream on the Swift side.
    notify({ op: "fetchAbort", id });
    pending.delete(id);
    entry.done = true;
    cleanup();
  }
  const response = new Response(nullBody ? null : stream, {
    status: head.status,
    statusText: head.statusText,
    headers: responseHeaders,
  });
  return response;
}

// Swift → JS streaming callbacks.
export function fetchChunk(id: string, b64: string): void {
  const entry = pending.get(id);
  if (!entry || entry.done) return;
  try {
    entry.controller.enqueue(base64ToBytes(b64));
  } catch {
    /* stream cancelled */
  }
}

export function fetchEnd(id: string): void {
  const entry = pending.get(id) as (PendingFetch & { cleanup?: () => void }) | undefined;
  if (!entry || entry.done) return;
  entry.done = true;
  pending.delete(id);
  entry.cleanup?.();
  try {
    entry.controller.close();
  } catch {
    /* already closed */
  }
}

export function fetchError(id: string, message: string): void {
  const entry = pending.get(id) as (PendingFetch & { cleanup?: () => void }) | undefined;
  if (!entry || entry.done) return;
  entry.done = true;
  pending.delete(id);
  entry.cleanup?.();
  try {
    entry.controller.error(new TypeError(message));
  } catch {
    /* already closed */
  }
}

export function installFetchShim(): void {
  (globalThis as { fetch: typeof fetch }).fetch = bridgedFetch as typeof fetch;
}
