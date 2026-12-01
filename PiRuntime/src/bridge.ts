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
  | { op: "event"; sessionId: string; turn: number; event: BridgeEvent }
  | { op: "tool"; sessionId: string; turn: number; callId: string; name: string; arguments: string }
  | { op: "toolAbort"; sessionId: string; turn: number; callId: string }
  | { op: "fetchStart"; id: string; url: string; method: string; headers: [string, string][]; body?: string }
  | { op: "fetchAbort"; id: string };

export type BridgeEvent =
  | { type: "textDelta"; delta: string }
  | { type: "thinking" }
  | { type: "toolPreparing"; name: string }
  | { type: "toolStarted"; id: string; name: string }
  | { type: "toolFinished"; id: string; name: string; output: string; isError: boolean }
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
// Base64 helpers (chunks cross the bridge as base64 strings). `Uint8Array.fromBase64` and
// `toBase64` are native in every WebKit the app runs on (iOS 26+).

const textEncoder = new TextEncoder();

export function bytesToBase64(bytes: Uint8Array): string {
  return (bytes as unknown as { toBase64(): string }).toBase64();
}

export function base64ToBytes(b64: string): Uint8Array {
  return (Uint8Array as unknown as { fromBase64(b64: string): Uint8Array }).fromBase64(b64);
}

// ---------------------------------------------------------------------------------------------
// fetch shim: every http(s) request made by pi (LLM provider, MCP transports) is executed by
// URLSession in Swift. That sidesteps CORS (the page origin is a custom scheme) and lets Swift
// own networking. The response body streams back chunk-by-chunk into a ReadableStream.

type PendingFetch = {
  controller: ReadableStreamDefaultController<Uint8Array>;
  done: boolean;
  /** Detaches the caller's abort listener once the body is finished, cancelled or failed. */
  cleanup?: () => void;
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
  return reason instanceof Error ? reason : new DOMException("The operation was aborted.", "AbortError");
}

/** Status text must be Latin-1 for `Response`; a localized reason phrase from the host may not be. */
function safeStatusText(text: string): string {
  return /^[\t\x20-\x7e\x80-\xff]*$/.test(text) ? text : "";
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
  const encodedBody = await bodyToBase64(body);
  if (signal?.aborted) throw abortError(signal.reason);

  const id = `f${++fetchCounter}`;
  let controllerRef!: ReadableStreamDefaultController<Uint8Array>;
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      controllerRef = controller;
    },
    cancel() {
      // The usual way an LLM response ends: the reader cancels once it has seen the final event.
      const entry = pending.get(id);
      if (entry && !entry.done) {
        entry.done = true;
        pending.delete(id);
        entry.cleanup?.();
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
  entry.cleanup = () => signal?.removeEventListener("abort", onAbort);
  signal?.addEventListener("abort", onAbort, { once: true });

  const headerList: [string, string][] = [];
  headers.forEach((value, key) => headerList.push([key, value]));

  let head: { status: number; statusText: string; headers: [string, string][] };
  try {
    head = await post({
      op: "fetchStart",
      id,
      url,
      method: (method ?? "GET").toUpperCase(),
      headers: headerList,
      body: encodedBody,
    });
  } catch (error) {
    entry.cleanup();
    pending.delete(id);
    entry.done = true;
    if (signal?.aborted) throw abortError(signal.reason);
    throw new TypeError(`Network request failed: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (signal?.aborted) throw abortError(signal.reason);

  const responseHeaders = new Headers();
  for (const [k, v] of head.headers) {
    try {
      responseHeaders.append(k, v);
    } catch {
      /* forbidden header names are dropped */
    }
  }
  const nullBody = method?.toUpperCase() === "HEAD" || NULL_BODY_STATUSES.has(head.status);
  if (nullBody) {
    // Drain/close the stream on the Swift side.
    notify({ op: "fetchAbort", id });
    pending.delete(id);
    entry.done = true;
    entry.cleanup();
  }
  return new Response(nullBody ? null : stream, {
    status: head.status,
    statusText: safeStatusText(head.statusText),
    headers: responseHeaders,
  });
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
  const entry = pending.get(id);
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
  const entry = pending.get(id);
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

/** Pi's MCP SSE parser rescans an unfinished line on every read. Group its fragments until
 * a delimiter arrives or 1 MiB is buffered. Complete events still pass through immediately.
 */
export async function mcpFetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
  const response = await bridgedFetch(input, init);
  const type = response.headers.get("content-type")?.split(";", 1)[0]?.trim().toLowerCase();
  if (!response.body || type !== "text/event-stream") return response;

  let chunks: Uint8Array[] = [];
  let length = 0;
  const flush = (controller: TransformStreamDefaultController<Uint8Array>) => {
    if (!chunks.length) return;
    if (chunks.length === 1) {
      controller.enqueue(chunks[0]);
    } else {
      const combined = new Uint8Array(length);
      let offset = 0;
      for (const chunk of chunks) {
        combined.set(chunk, offset);
        offset += chunk.length;
      }
      controller.enqueue(combined);
    }
    chunks = [];
    length = 0;
  };
  const body = response.body.pipeThrough(new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      chunks.push(chunk);
      length += chunk.length;
      if (length >= 1024 * 1024 || chunk.includes(10) || chunk.includes(13)) flush(controller);
    },
    flush,
  }));
  return new Response(body, response);
}

export function installFetchShim(): void {
  (globalThis as { fetch: typeof fetch }).fetch = bridgedFetch as typeof fetch;
}
