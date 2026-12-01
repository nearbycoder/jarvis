# Jarvis — architecture

Native SwiftUI app (iOS 26+, Liquid Glass, iPhone / iPhone Duo / iPad) that runs a
voice loop entirely on device except for the LLM call:

```
 mic ──► WhisperKit (on-device STT, VAD end-of-speech)
          │ transcript
          ▼
 Pi harness (real @earendil-works/pi-agent-core + pi-ai + pi-mcp, bundled JS,
 running in a hidden WKWebView)  ──► ChatGPT subscription (openai-codex provider)
          │ streamed text, tool calls (native Swift tools + MCP servers)
          ▼
 Reverb-TTS (on-device ExecuTorch: XNNPACK backbone + codec) ──► speaker
```

## Modules and ownership

| Path | What |
|---|---|
| `project.yml` | XcodeGen spec (`xcodegen generate`) |
| `Jarvis/App` | App entry, `AppModel` composition root |
| `Jarvis/Design` | Glass components, theme, Duo/hinge-aware layout helpers |
| `Jarvis/Features/*` | SwiftUI screens (Conversation, Assistants, Voices, Settings) |
| `Jarvis/Data` | SwiftData models (Assistant, VoiceProfile, Conversation, Message, MCPServer) |
| `Jarvis/Services/Auth` | ChatGPT OAuth (device code + loopback PKCE), Keychain, token refresh |
| `Jarvis/Services/Speech` | WhisperKit STT + mic capture + VAD |
| `Jarvis/Services/Voice` | App-side adapter around ReverbKit (playback, streaming, cloning, clean clip search/analysis, `VoiceToolbox`) |
| `Jarvis/Services/Pi` | `PiRuntime` WKWebView host, JS⇄Swift bridge, fetch proxy, native tools |
| `Jarvis/Services/Background` | Multi-processor `BackgroundTaskManager`, `BackgroundTask`, and `BackgroundToolbox` (concurrent Pi workers) |
| `Jarvis/Services/Schedules` | On-device `ScheduleManager` (`BGTaskScheduler` + foreground timer), `NotificationService` (local push + deep links), and `ScheduleToolbox` |
| `Jarvis/Resources/Pi` | Built Pi bundle (`pi-runtime.js`, `index.html`) — generated from `PiRuntime/` |
| `PiRuntime/` | Node/esbuild project that bundles the Pi harness for WebKit |
| `Packages/ReverbKit` | Swift package: Reverb-TTS on ExecuTorch (tokenizer, normalizer, diffusion sampler, codec, voice cloning, model download) + `reverb-cli` for macOS testing |

## Contracts

### ReverbKit (Packages/ReverbKit, product `ReverbKit`)

```swift
public struct ReverbVoice: Codable, Sendable, Hashable, Identifiable   // == HF voices/*.json schema
  // name, language, transcript, frames, duration, speech_frames?, codes:[Int] (flat [8, frames])
public enum ReverbBackend: String, Codable, Sendable { case xnnpack }   // SM's MLX .pte files don't run on upstream ExecuTorch 1.6
public struct ReverbModelSet: Sendable, Hashable { /* XNNPACK backbone + XNNPACK decoder (+ XNNPACK encoder for cloning) */
  public static func recommended(includeEncoder: Bool = false) -> ReverbModelSet   // ~369 MB, +400 MB encoder on first clone
}
public actor ReverbModelStore {
  public init(root: URL)
  public func isInstalled(_ set: ReverbModelSet) -> Bool
  public func download(_ set: ReverbModelSet, progress: @Sendable @escaping (Double) -> Void) async throws
  public func presetVoices() throws -> [ReverbVoice]          // bundled preset JSONs
}
public actor ReverbEngine {
  public static let sampleRate: Double = 24_000
  public init(store: ReverbModelStore, modelSet: ReverbModelSet)
  public func load() async throws
  public func synthesize(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions = .init()) async throws -> [Float]
  public nonisolated func stream(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions = .init()) -> AsyncThrowingStream<[Float], Error>  // chunk per sentence group
  public func cloneVoice(name: String, samples: [Float], sampleRate: Double, transcript: String, language: String) async throws -> ReverbVoice
  public func unload()
}
public enum ReverbAudio { public static func loadMono(url: URL) throws -> (samples: [Float], sampleRate: Double) }
```

### Pi runtime (Jarvis/Services/Pi)

```swift
@MainActor final class PiRuntime {
  init(credentials: @escaping @Sendable () async throws -> String)     // returns ChatGPT access token
  func start() async throws                                             // loads hidden WKWebView, waits for "ready"
  func availableModels() async throws -> [PiModelInfo]                  // openai-codex models
  func makeSession(_ config: PiSessionConfig) async throws -> PiSession
  func probeMCPServer(_ server: MCPServerConfig) async throws -> [String]   // tool names
}
struct PiSessionConfig { id: String; systemPrompt: String; modelId: String; reasoning: String?;
                         history: [PiChatMessage]; mcpServers: [MCPServerConfig]; nativeTools: [PiNativeTool] }
struct PiChatMessage: Codable { role: "user" | "assistant"; text: String }
struct MCPServerConfig: Codable, Hashable { id: String; name: String; url: String; headers: [String: String] }
struct PiNativeTool { name; description; parameters: JSON schema (String); handler: @Sendable (String) async throws -> String }
@MainActor final class PiSession {
  func send(_ text: String) -> AsyncThrowingStream<PiEvent, Error>
  func abort()
  func close()
}
enum PiEvent { case textDelta(String), thinkingDelta(String),
               toolStarted(id: String, name: String, arguments: String),
               toolFinished(id: String, name: String, output: String, isError: Bool),
               messageCompleted(String), agentEnd, error(String) }
```

JS bridge: Swift → JS via `callAsyncJavaScript("return await jarvis.<fn>(args)")`;
JS → Swift via `webkit.messageHandlers.jarvis.postMessage(...)` (WKScriptMessageHandlerWithReply,
so tool calls / token requests / fetch-start are awaited replies). All outbound HTTP made by
pi (LLM + MCP) goes through a `fetch` shim proxied to `URLSession` in Swift (no CORS, streaming
bodies pushed back chunk-by-chunk), so the codex SSE stream works from WebKit.

## MCP (Jarvis/Services/MCP, Jarvis/Features/MCP)

- **Gallery** (`MCPCatalog`): curated remote Streamable-HTTP servers grouped by category and into
  collections ("Instant Starters", "Everyday Assistant", "Research Desk", …). Every URL was verified
  live; auth is `.none`, `.oauth`, or `.token(header, prefix)`.
- **OAuth** (`MCPOAuth`): MCP authorization spec 2025-11-25 — 401 `WWW-Authenticate` challenge →
  protected-resource metadata (RFC 9728) → authorization-server metadata (RFC 8414/OIDC, path-aware)
  → dynamic client registration (RFC 7591, public client) → auth code + PKCE S256 with `resource`
  (RFC 8707) via ASWebAuthenticationSession and a loopback redirect `http://127.0.0.1:3341{8,9,20}/oauth/callback`
  (custom URL schemes are rejected by many servers) → automatic refresh.
- **Secrets** (`MCPService`): header values and OAuth registrations/tokens live in the Keychain
  (`dev.jarvis.assistant.mcp`); SwiftData stores only header names. Before each Pi session the
  conversation resolves fresh configs (refreshing tokens), so the bearer reaches pi-mcp as a header.

## Memory and skills (Jarvis/Services/Skills, Jarvis/Features/Memory, Jarvis/Features/Skills)

- **Memory** (`MemoryItem`, per assistant, cascade-deleted with it): the newest 60 facts are injected
  into the system prompt; the agent manages memory with native tools `remember`, `recall`,
  `update_memory`, `forget` (short ids). Editable in Assistant → Memory.
- **Skills** (`Skill`, Agent Skills / SKILL.md format; enabled per assistant via `skillIDs`):
  progressive disclosure — names + descriptions in the prompt (`<available_skills>`), full
  instructions via `load_skill`, bundled files via `read_skill_file`. The agent authors skills with
  `create_skill` / `update_skill` ("make a skill that…"), written as numbered tool-call steps.
- **skills.sh**: `SkillsDirectory` uses the same public endpoints as the `skills` CLI —
  `GET https://skills.sh/api/search?q=` and `GET https://skills.sh/api/download/{owner}/{repo}/{skill}`
  (all files). Browsable in Settings → Skills; the agent can `find_skills` / `install_skill` on request.
- `AssistantToolbox` builds the tools and prompt sections; its fingerprint is part of the session
  signature so memory/skill changes start a fresh Pi session with the updated prompt.

## Background tasks / multi-processing (Jarvis/Services/Background)

- `PiRuntime` multiplexes multiple independent `PiSession` instances concurrently inside the same
  hidden WKWebView and `PiFetchProxy`.
- `BackgroundTaskManager` (owned by `AppModel.tasks`) runs up to 4 concurrent background Pi workers
  (queueing additional jobs automatically). Each worker gets its own `PiSession` with full tools
  (apps, HTML files, web search/fetch, memory, skills, MCP servers) and no recursive spawner.
- `BackgroundToolbox` exposes `start_background_task`, `list_background_tasks`, `check_background_task`,
  and `cancel_background_task` to the foreground agent, plus a live `<background_tasks>` section updated
  in place via `updateSections`.
- Users can also detach any in-flight foreground turn to the background (`ConversationController.moveCurrentTurnToBackground`)
  so the voice/chat loop returns to `.idle` immediately.
- Completed tasks deliver chronologically back into their originating conversation when the foreground
  is idle (or quietly waiting in hands-free/follow-up listening before speech starts), speak their summary
  aloud, auto-open newly created apps, and persist directly with an unread banner if the user switched away.

## Scheduled tasks & notifications (Jarvis/Services/Schedules, Jarvis/Features/Schedules)

- **Model (`ScheduledTask`)**: SwiftData model supporting `daily`, `weekly`, `interval` (min 15m), and
  `once` schedules bound to an assistant and originating conversation.
- **Tools (`ScheduleToolbox`)**: `create_scheduled_task`, `list_scheduled_tasks`, `update_scheduled_task`,
  `delete_scheduled_task`, and `run_scheduled_task_now`, plus a live `<scheduled_tasks>` prompt section.
- **On-device execution (`ScheduleManager`)**: Combines an exact foreground timer, iOS `BGAppRefreshTask`
  + `BGProcessingTask` (`$(JARVIS_BUNDLE_ID).schedule.{refresh,run}`) registered at launch, and
  catch-up on foreground activation. Runs execute through `BackgroundTaskManager` and post updates into
  the schedule's conversation.
- **Notifications & deep linking (`NotificationService`)**: Posts rich local notifications with a plain-text
  summary preview when a scheduled update (or backgrounded task) completes, and maintains up to 3 upcoming
  exact-time fallback notifications per enabled schedule in case iOS defers a background wake. Tapping any
  notification routes via `NotificationRoute` straight back to the assistant + conversation (and runs the due
  check automatically when triggered from a fallback reminder).

## Canvas apps & WebMCP turn-taking (Jarvis/Features/Apps, Jarvis/Services/Apps, Jarvis/Resources/CanvasWebMCP.js)

- **Full-screen layout (`FullScreenCanvas`)**: Dedicated edge side toolbar (`NativeCanvasToolbar`) is reserved
  for iPhone Duo (`toolbarVerticalEdge != nil`); iPad and standard displays render full-bleed edge-to-edge with
  `FloatingCanvasControls` that drag and snap cleanly corner-to-corner (`FloatingCorner`, persisted in
  `@AppStorage("canvas.floatingCorner")`).
- **Non-shifting overlays**: Both `FullScreenCanvas` (`LiveReplyLine` + `TurnHandoffBanner`) and `AppPanel`
  (in `.app` mode) overlay chat/reply captions on top of the canvas instead of using `.safeAreaInset`, so live
  responses never resize or shift the web app.
- **Back-and-forth turn awareness (`CanvasWebMCP.js`, `CanvasDocument`)**: Tracks trusted user interactions
  (`click`, `change`, `submit`, `<canvas>` `pointerup`, plus explicit `window.jarvisTurn.handOff(summary)`),
  exposes `jarvis_user_activity` (and `activity` inside `jarvis_inspect`), appends live move status to
  `AppAskBar.requestContext`, and surfaces `TurnHandoffBanner` ("Done with your move? → Your Turn" + optional
  **Auto Back-and-Forth** mode) so the user and agent can cleanly trade turns on any existing or new canvas app.
