// Jarvis Pi runtime: hosts the real Pi agent harness inside a hidden WKWebView.
//
//   pi-agent-core  → Agent loop (tools, steering, events)
//   pi-ai          → openai-codex Responses provider (ChatGPT subscription)
//   pi-mcp         → Streamable HTTP MCP servers exposed as agent tools
//
// Swift drives this through `window.jarvis` (see PiRuntime.swift).

import { Agent, type AgentEvent, type AgentMessage, type AgentTool } from "@earendil-works/pi-agent-core";
import type { AssistantMessage, Model } from "@earendil-works/pi-ai";
// Import from the concrete modules (not the `export *` barrel): esbuild lazily initializes
// modules that participate in dynamic imports, and barrel re-exports skip that initialization.
import { createModels, createProvider } from "@earendil-works/pi-ai/models";
import { cleanupSessionResources } from "@earendil-works/pi-ai/session-resources";
import { openAICodexResponsesApi } from "@earendil-works/pi-ai/api/openai-codex-responses.lazy";
import { OPENAI_CODEX_MODELS } from "@earendil-works/pi-ai/providers/openai-codex.models";
import {
  McpClient,
  StreamableHttpTransport,
  createMcpToolName,
  limitMcpContent,
  normalizeMcpInputSchema,
  toLlmContent,
} from "@earendil-works/pi-mcp";
import {
  type BridgeEvent,
  mcpFetch,
  fetchChunk,
  fetchEnd,
  fetchError,
  installFetchShim,
  log,
  notify,
  post,
} from "./bridge";

const RUNTIME_VERSION = "1.0.0";
const PROVIDER_ID = "openai-codex";
const TOOL_OUTPUT_LIMIT = 20_000;
/** Longest a session start waits for one MCP server to connect and list its tools. */
const MCP_CONNECT_TIMEOUT_MS = 15_000;

// ---------------------------------------------------------------------------------------------
// Types shared with Swift (keep in sync with PiBridgeTypes.swift).

interface InitOptions {
  /** Debug/test only: override the Codex backend base URL (default https://chatgpt.com/backend-api). */
  baseUrl?: string;
}

interface ChatMessage {
  role: "user" | "assistant";
  text: string;
}

interface McpServerConfig {
  id: string;
  name: string;
  url: string;
  headers?: Record<string, string>;
}

interface NativeToolSpec {
  name: string;
  description: string;
  /** JSON Schema (object) */
  parameters: Record<string, unknown>;
}

interface SessionConfig {
  id: string;
  systemPrompt: string;
  modelId: string;
  reasoning?: string | null;
  history?: ChatMessage[];
  mcpServers?: McpServerConfig[];
  nativeTools?: NativeToolSpec[];
  /** Named prompt sections (e.g. memory, skills) that can later be replaced with updateSections. */
  sections?: Record<string, string>;
}

interface ModelInfo {
  id: string;
  name: string;
  contextWindow: number;
  reasoning: boolean;
}

interface Session {
  id: string;
  agent: Agent;
  mcpClients: McpClient[];
  /** Swift replaces its event stream for every send, including steering an active run. */
  turn: number;
  requestedTurn: number;
  cancelledThrough: number;
  /** Section updates received while a run was streaming; applied before the next prompt. */
  pendingSections?: Record<string, string | null>;
  unsubscribe: () => void;
}

// ---------------------------------------------------------------------------------------------
// Models: a Codex provider whose "API key" is the ChatGPT OAuth access token, fetched from
// Swift (Keychain + refresh live natively) on every request.

installFetchShim();

// Created lazily: pi-ai's module graph has import cycles, so constructing at bundle-evaluation
// time can run before its classes are initialized.
let modelsInstance: ReturnType<typeof createModels> | undefined;
function getModels() {
  modelsInstance ??= createModels();
  return modelsInstance;
}
let codexModels: Model<"openai-codex-responses">[] = [];

function registerProvider(options: InitOptions) {
  const baseUrl = options.baseUrl?.trim() || undefined;
  codexModels = (Object.values(OPENAI_CODEX_MODELS) as Model<"openai-codex-responses">[]).map((m) =>
    baseUrl ? { ...m, baseUrl } : m,
  );
  getModels().setProvider(
    createProvider({
      id: PROVIDER_ID,
      name: "ChatGPT",
      baseUrl: baseUrl ?? "https://chatgpt.com/backend-api",
      auth: {
        apiKey: {
          name: "ChatGPT subscription",
          resolve: async ({ signal }) => {
            signal.throwIfAborted();
            const token = await post<string | null>({ op: "token" });
            if (!token) return undefined;
            return { auth: { apiKey: token }, source: "Jarvis (ChatGPT sign-in)" };
          },
        },
      },
      models: codexModels,
      api: openAICodexResponsesApi(),
    }),
  );
}

function findModel(id: string): Model<"openai-codex-responses"> {
  const model = codexModels.find((m) => m.id === id) ?? codexModels.find((m) => id && m.id.startsWith(id));
  if (model) return model;
  if (codexModels.length === 0) throw new Error("No ChatGPT models are available");
  log("warn", `Unknown model "${id}", falling back to ${codexModels[0].id}`);
  return codexModels[0];
}

// ---------------------------------------------------------------------------------------------
// Sessions

const sessions = new Map<string, Session>();

function emit(sessionId: string, turn: number, event: BridgeEvent) {
  notify({ op: "event", sessionId, turn, event });
}

function contentToText(content: readonly { type: string; text?: string; mimeType?: string }[] | undefined): string {
  if (!content) return "";
  return content
    .map((c) => (c.type === "text" ? (c.text ?? "") : c.type === "image" ? `[image ${c.mimeType ?? ""}]` : ""))
    .join("\n");
}

function truncate(text: string, limit = TOOL_OUTPUT_LIMIT): string {
  if (text.length <= limit) return text;
  const head = Math.floor(limit * 0.7);
  const tail = limit - head;
  return `${text.slice(0, head)}\n…[${text.length - limit} characters truncated]…\n${text.slice(-tail)}`;
}

function applyPendingSections(session: Session) {
  const pending = session.pendingSections;
  if (!pending || Object.keys(pending).length === 0) return;
  session.pendingSections = undefined;
  const update = { role: "system", content: "", sections: pending, timestamp: Date.now() } as AgentMessage;
  session.agent.state.messages = [...session.agent.state.messages, update];
}

function historyToMessages(history: ChatMessage[], model: Model<"openai-codex-responses">): AgentMessage[] {
  const base = Date.now() - history.length * 1000;
  return history
    .filter((m) => m.text.trim().length > 0)
    .map((m, i): AgentMessage => {
      const timestamp = base + i * 1000;
      if (m.role === "user") return { role: "user", content: m.text, timestamp };
      const assistant: AssistantMessage = {
        role: "assistant",
        content: [{ type: "text", text: m.text }],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: {
          input: 0,
          output: 0,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: 0,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
        } as AssistantMessage["usage"],
        stopReason: "stop",
        timestamp,
      };
      return assistant;
    });
}

/** Rejects as soon as `signal` aborts instead of waiting for `promise` to settle. */
function abortable<T>(promise: Promise<T>, signal: AbortSignal | undefined, cancel: () => void): Promise<T> {
  if (!signal) return promise;
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      cancel();
      reject(new Error("Operation aborted"));
    };
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(resolve, reject).finally(() => signal.removeEventListener("abort", onAbort));
  });
}

function nativeTool(sessionId: string, spec: NativeToolSpec): AgentTool<any> {
  return {
    name: spec.name,
    label: spec.name,
    description: spec.description,
    parameters: { type: "object", properties: {}, ...spec.parameters },
    execute: async (toolCallId, params, signal) => {
      // An interrupted run ends now; it doesn't sit out a slow native tool (a page fetch, an app call).
      signal?.throwIfAborted();
      const session = sessions.get(sessionId);
      if (!session) throw new Error("Session closed");
      const call = { sessionId, turn: session.turn, callId: toolCallId };
      const reply = await abortable(
        post<{ output: string; isError: boolean }>({
          op: "tool",
          ...call,
          name: spec.name,
          arguments: JSON.stringify(params ?? {}),
        }),
        signal,
        () => notify({ op: "toolAbort", ...call }),
      );
      const result = reply?.output ?? "";
      if (reply?.isError) throw new Error(truncate(result) || `${spec.name} failed`);
      // WebMCP callers need complete JSON, including properties in the middle of large schemas.
      const structured = spec.name === "list_app_tools" || spec.name === "call_app_tool";
      if (structured && result.length > 128_000) {
        throw new Error("The app's response was too large. Inspect its current state before retrying an action.");
      }
      const output = structured ? result : truncate(result);
      return { content: [{ type: "text", text: output }], details: undefined };
    },
  };
}

type McpToolList = Awaited<ReturnType<McpClient["listTools"]>>;

async function connectAndList(server: McpServerConfig): Promise<{ client: McpClient; tools: McpToolList }> {
  const client = new McpClient({ name: "jarvis", version: RUNTIME_VERSION });
  const transport = new StreamableHttpTransport({
    url: server.url,
    headers: server.headers ?? {},
    fetch: mcpFetch as typeof fetch,
    openGetStream: false,
  });
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`no response within ${MCP_CONNECT_TIMEOUT_MS / 1000} s`)), MCP_CONNECT_TIMEOUT_MS);
  });
  const attempt = (async () => {
    await client.connect(transport);
    return { client, tools: await client.listTools() };
  })();
  try {
    return await Promise.race([attempt, deadline]);
  } catch (error) {
    void client.close().catch(() => {});
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

/** Names and wraps a server's tools. Naming runs in server order so collisions resolve the same way every time. */
function mcpTools(server: McpServerConfig, client: McpClient, tools: McpToolList, taken: Set<string>): AgentTool<any>[] {
  return tools.map((tool) => {
    const name = createMcpToolName(server.name || server.id, tool.name, (n) => taken.has(n));
    taken.add(name);
    const agentTool: AgentTool<any> = {
      name,
      label: tool.title ?? tool.name,
      description: `[${server.name}] ${tool.description ?? tool.name}`,
      parameters: normalizeMcpInputSchema(tool.inputSchema as Record<string, unknown>),
      execute: async (_id, params, signal) => {
        const result = await client.callTool(tool.name, (params ?? {}) as Record<string, unknown>, { signal });
        const limited = await limitMcpContent(toLlmContent(result));
        return { content: limited.content, details: undefined, isError: result.isError === true };
      },
    };
    return agentTool;
  });
}

function subscribe(session: Session) {
  const sid = session.id;
  // Deliver the first text immediately, then combine rapid deltas into at most one IPC every
  // 32 ms. Flush at message/tool boundaries so the last words arrive before the next event.
  const interval = 32;
  let pendingText = "";
  let textTurn = session.turn;
  let lastSent = -Infinity;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const flushText = () => {
    clearTimeout(timer);
    timer = undefined;
    if (!pendingText) return;
    emit(sid, textTurn, { type: "textDelta", delta: pendingText });
    pendingText = "";
    lastSent = performance.now();
  };
  const unsubscribe = session.agent.subscribe((event: AgentEvent) => {
    if (event.type === "message_update" && event.assistantMessageEvent.type === "text_delta") {
      if (textTurn !== session.turn) {
        flushText();
        lastSent = -Infinity;
      }
      textTurn = session.turn;
      pendingText += event.assistantMessageEvent.delta;
      const remaining = interval - (performance.now() - lastSent);
      if (remaining <= 0) flushText();
      else timer ??= setTimeout(flushText, remaining);
      return;
    }
    if (pendingText) flushText();
    switch (event.type) {
      case "message_update": {
        const e = event.assistantMessageEvent;
        if (e.type === "text_start") {
          lastSent = -Infinity;
        } else if (e.type === "thinking_start") {
          emit(sid, session.turn, { type: "thinking" });
        } else if (e.type === "toolcall_start") {
          const part = e.partial?.content?.[e.contentIndex];
          if (part && part.type === "toolCall" && typeof part.name === "string" && part.name.length > 0) {
            emit(sid, session.turn, { type: "toolPreparing", name: part.name });
          }
        }
        break;
      }
      case "message_end": {
        const message = event.message as AgentMessage;
        if (message.role !== "assistant") break;
        const assistant = message as AssistantMessage;
        if (assistant.stopReason === "error") {
          emit(sid, session.turn, { type: "error", message: assistant.errorMessage ?? "The model request failed" });
        }
        break;
      }
      case "tool_execution_start":
        // Arguments stay on this side: they can be a whole HTML document and the host only shows the name.
        emit(sid, session.turn, { type: "toolStarted", id: event.toolCallId, name: event.toolName });
        break;
      case "tool_execution_end":
        emit(sid, session.turn, {
          type: "toolFinished",
          id: event.toolCallId,
          name: event.toolName,
          output: truncate(contentToText(event.result?.content), 4000),
          isError: event.isError === true,
        });
        break;
      case "agent_end":
        emit(sid, session.turn, { type: "agentEnd" });
        break;
      default:
        break;
    }
  });
  return () => {
    clearTimeout(timer);
    unsubscribe();
  };
}

async function closeSessionInternal(id: string) {
  const session = sessions.get(id);
  if (!session) return;
  sessions.delete(id);
  try {
    session.agent.abort();
  } catch {
    /* ignore */
  }
  session.unsubscribe();
  await Promise.allSettled(session.mcpClients.map((c) => c.close()));
  try {
    cleanupSessionResources(id);
  } catch {
    /* ignore */
  }
}

// ---------------------------------------------------------------------------------------------
// Public API for Swift

const api = {
  version: RUNTIME_VERSION,

  async init(options: InitOptions = {}) {
    registerProvider(options);
    return { version: RUNTIME_VERSION, models: codexModels.length };
  },

  async listModels(): Promise<ModelInfo[]> {
    return codexModels.map((m) => ({
      id: m.id,
      name: m.name ?? m.id,
      contextWindow: m.contextWindow ?? 0,
      reasoning: Boolean(m.reasoning),
    }));
  },

  async createSession(config: SessionConfig) {
    await closeSessionInternal(config.id);
    const model = findModel(config.modelId);
    const mcpClients: McpClient[] = [];
    const warnings: string[] = [];
    const taken = new Set<string>((config.nativeTools ?? []).map((t) => t.name));
    const tools: AgentTool<any>[] = (config.nativeTools ?? []).map((t) => nativeTool(config.id, t));

    // Connect every MCP server at once, each with a deadline: a slow or dead server costs the
    // session start at most that long and is reported as unavailable instead of stalling the reply.
    const servers = config.mcpServers ?? [];
    const connected = await Promise.allSettled(servers.map(connectAndList));
    connected.forEach((result, i) => {
      const server = servers[i];
      if (result.status === "fulfilled") {
        mcpClients.push(result.value.client);
        tools.push(...mcpTools(server, result.value.client, result.value.tools, taken));
      } else {
        const error = result.reason;
        const message = `MCP server "${server.name}" unavailable: ${error instanceof Error ? error.message : String(error)}`;
        warnings.push(message);
        log("warn", message);
      }
    });

    const reasoning = config.reasoning && model.reasoning ? config.reasoning : "off";
    const history = historyToMessages(config.history ?? [], model);
    const sections = config.sections && Object.keys(config.sections).length > 0 ? config.sections : undefined;
    // With sections, the leading system message carries the base prompt plus named sections that
    // later system messages can replace by name — the transcript (and prompt cache) survive updates.
    const leading: AgentMessage | undefined = sections
      ? ({ role: "system", content: config.systemPrompt, sections, timestamp: Date.now() - (history.length + 1) * 1000 } as AgentMessage)
      : undefined;
    const agent = new Agent({
      initialState: {
        ...(leading ? {} : { systemPrompt: config.systemPrompt }),
        model,
        thinkingLevel: reasoning as never,
        tools,
        messages: leading ? [leading, ...history] : history,
      },
      streamFn: getModels().streamSimple.bind(getModels()),
      sessionId: config.id,
      transport: "sse",
      identity: { attribution: { name: "jarvis", url: "https://github.com/earendil-works/pi" } },
    } as ConstructorParameters<typeof Agent>[0]);

    const session: Session = { id: config.id, agent, mcpClients, turn: 0, requestedTurn: 0, cancelledThrough: 0, unsubscribe: () => {} };
    session.unsubscribe = subscribe(session);
    sessions.set(config.id, session);
    return { sessionId: config.id, tools: tools.map((t) => t.name), warnings };
  },

  /** Replaces named prompt sections in place (memory, skills…) without rebuilding the session. */
  updateSections({ sessionId, sections }: { sessionId: string; sections: Record<string, string | null> }) {
    const session = sessions.get(sessionId);
    if (!session) throw new Error(`Unknown session ${sessionId}`);
    session.pendingSections = { ...(session.pendingSections ?? {}), ...sections };
    if (!session.agent.state.isStreaming) applyPendingSections(session);
    return true;
  },

  /** Starts a run and returns once it is under way; progress arrives as bridge events, ending with agentEnd. */
  async prompt({ sessionId, turn, text }: { sessionId: string; turn: number; text: string }) {
    const session = sessions.get(sessionId);
    if (!session) throw new Error(`Unknown session ${sessionId}`);
    if (turn <= session.cancelledThrough || turn < session.requestedTurn) return { queued: false };
    session.requestedTurn = turn;
    // A run that was just interrupted is still unwinding. Steering it would hand this request to a
    // run that is about to end and the request would be lost, so let it finish first.
    if (session.agent.signal?.aborted) {
      await session.agent.waitForIdle();
      if (sessions.get(sessionId) !== session || session.requestedTurn !== turn || turn <= session.cancelledThrough) return { queued: false };
    }
    session.turn = turn;
    if (!session.agent.state.isStreaming) applyPendingSections(session);
    if (session.agent.state.isStreaming) {
      // Barge-in while a run is active: steer the running agent.
      session.agent.steer({ role: "user", content: text, timestamp: Date.now() });
      return { queued: true };
    }
    void session.agent.prompt(text).catch((error: unknown) => {
      emit(sessionId, session.turn, { type: "error", message: error instanceof Error ? error.message : String(error) });
      emit(sessionId, session.turn, { type: "agentEnd" });
    });
    return { queued: false };
  },

  abort({ sessionId, turn }: { sessionId: string; turn: number }) {
    const session = sessions.get(sessionId);
    if (session && turn >= session.requestedTurn) {
      session.cancelledThrough = turn;
      session.agent.clearAllQueues();
      session.agent.abort();
      if (session.turn !== turn) emit(sessionId, turn, { type: "agentEnd" });
    }
    return true;
  },

  async closeSession({ sessionId }: { sessionId: string }) {
    await closeSessionInternal(sessionId);
    return true;
  },

  async probeMcp(server: McpServerConfig): Promise<{ name: string; description: string }[]> {
    const { client, tools } = await connectAndList(server);
    try {
      return tools.map((t) => ({ name: t.name, description: t.description ?? t.title ?? "" }));
    } finally {
      await client.close().catch(() => {});
    }
  },

  // Fetch proxy callbacks (called by Swift).
  __fetchChunk: fetchChunk,
  __fetchEnd: fetchEnd,
  __fetchError: fetchError,
};

(window as unknown as { jarvis: typeof api }).jarvis = api;

window.addEventListener("error", (e) => log("error", `Uncaught: ${e.message} @${e.filename}:${e.lineno}`));
window.addEventListener("unhandledrejection", (e) => log("error", "Unhandled rejection:", e.reason));

notify({ op: "ready", version: RUNTIME_VERSION });
