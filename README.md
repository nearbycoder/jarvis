<p align="center">
  <img src="assets/icon.svg" width="112" height="112" alt="Jarvis icon">
</p>

<h1 align="center">Jarvis</h1>

<p align="center">
  <b>An open-source, native iOS voice assistant you can fork.</b><br>
  On-device speech recognition and lifelike voices · ChatGPT reasoning through the Pi agent harness · MCP tools, memory and skills.
</p>

<p align="center">
  <a href="https://nearbycoder.github.io/jarvis/">Website</a> ·
  <a href="https://github.com/nearbycoder/jarvis/generate">Use this template</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a>
</p>

<p align="center">
  <img src="site/assets/screens/iphone-chat-dark.jpg" width="200" alt="Conversation (dark)">
  <img src="site/assets/screens/iphone-mcp-dark.jpg" width="200" alt="MCP Gallery">
  <img src="site/assets/screens/iphone-memory-light.jpg" width="200" alt="Memory">
  <img src="site/assets/screens/iphone-skills-dark.jpg" width="200" alt="Skills">
</p>

---

## What it does

You talk; **Whisper** transcribes on device. The **Pi agent harness** reasons with your **ChatGPT
subscription** and calls tools: web search, any **MCP server**, its own **memory** and **skills**. **Reverb-TTS**
answers in the voice you picked, synthesized on device and streamed sentence by sentence.

| | |
|---|---|
| 🎙️ **On-device voice** | WhisperKit speech recognition and Reverb-TTS speech on ExecuTorch — audio never leaves the phone. |
| 🧬 **Voice cloning** | Import or record 3–15 s of speech; Whisper fills the transcript and Reverb clones the voice locally. 16 preset voices in 7 languages. |
| 🧠 **Your ChatGPT plan** | Sign in with ChatGPT (device code). No API keys, no backend — the [Pi](https://github.com/earendil-works/pi) harness runs inside the app. |
| 🧩 **MCP Gallery** | 38 verified remote MCP servers in curated collections, one-tap OAuth (MCP authorization spec), API-key headers, live status. Add any Streamable HTTP server. |
| 📝 **Memory** | Each assistant keeps a persistent memory it manages with tools — and you can read, edit or wipe it. |
| ✨ **Skills** | Agent Skills (`SKILL.md`): ask "make a skill for my morning briefing" and it writes one, or install from [skills.sh](https://skills.sh). |
| 👥 **Custom assistants** | Each with its own prompt, voice, model, reasoning effort, tools, memory and skills. |
| 💎 **Native & adaptive** | SwiftUI + Liquid Glass, Liquid Glass app icon, iPad split view, keyboard shortcuts, and iPhone Duo hinge-aware layouts. |

## Quick start

Requirements: **Xcode 27.1+** (iOS 27 SDK; the app runs on iOS 26+), [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`),
an Apple Developer account for running on a device, and a ChatGPT Plus/Pro subscription to talk to it.

```sh
gh repo create my-jarvis --template nearbycoder/jarvis --clone   # or click "Use this template"
cd my-jarvis
make bootstrap   # asks for your Team ID + bundle id, writes Config/Signing.local.xcconfig, generates the project
make open        # opens Jarvis.xcodeproj — pick your iPhone and Run
```

First run: sign in with ChatGPT, then download the on-device models from the setup cards or
**Settings → On-device models** (Whisper ≈ 145 MB, Reverb voices ≈ 410 MB, voice cloning +400 MB).

> Build for a real device or an **Apple-silicon** simulator; the ExecuTorch libraries are arm64-only.

## Make it yours

- **Name, icon, colors** — `project.yml` (`PRODUCT_NAME`, `CFBundleDisplayName`), `Jarvis/AppIcon.icon`
  (an Icon Composer document: edit `icon.json` and the SVG layers), `AssistantTint` in `Jarvis/Shared/AssistantTint.swift`.
- **Default assistants & voices** — `Jarvis/Data/DataSeeder.swift`.
- **Native tools** — add a `PiNativeTool` in `Jarvis/Services/Pi/NativeTools.swift` (JSON-schema params + async Swift handler).
- **MCP catalog** — add entries and collections in `Jarvis/Services/MCP/MCPCatalog.swift`.
- **Agent behavior** — system prompt in `ConversationController.systemPrompt()`; memory/skills prompt in `AssistantToolbox`.
- **The harness** — `PiRuntime/src/main.ts` (TypeScript, bundled with esbuild → `make pi`).

## Project layout

```
Jarvis/                 SwiftUI app
  App/                  entry, AppModel, debug self-test
  Features/             Conversation, Assistants, Voices, MCP, Memory, Skills, Settings
  Services/
    Auth/               ChatGPT sign-in (device code + loopback PKCE), Keychain
    Speech/             WhisperKit capture, VAD, transcription
    Voice/              Reverb playback, sentence streaming, cloning
    Pi/                 hidden WKWebView host for the Pi harness, fetch proxy, native tools
    MCP/                catalog, OAuth (RFC 9728/8414/7591/8707 + PKCE), connection status
    Skills/             skills.sh client, memory + skills tools
  AppIcon.icon          Liquid Glass icon (Icon Composer format)
Packages/ReverbKit/     Swift package: Reverb-TTS on ExecuTorch (+ reverb-cli for macOS)
PiRuntime/              Pi agent harness bundle (pi-agent-core, pi-ai, pi-mcp)
Tools/mock-server/      mock ChatGPT (Codex SSE) + MCP/OAuth servers for testing
site/                   marketing website (GitHub Pages)
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the pieces fit together.

## Testing

```sh
make test-reverb          # ReverbKit unit tests (macOS)
make bench                # Native processing benchmarks (macOS)
(cd PiRuntime && npm test) # Streaming bridge integration tests (Node 25+)
make selftest SIM="iPhone 17"
```

`make selftest` runs a DEBUG-only self test inside the app on a simulator, against the mock servers in
`Tools/mock-server`: Pi agent turns with native and MCP tool calls, MCP OAuth discovery, registration and
token refresh, header auth, memory and skills through a real agent loop, a skills.sh install, Reverb
synthesis, Whisper transcribing that speech back, and voice cloning.

The [performance report](docs/PERFORMANCE.md) includes the measured workloads, comparison baseline, and commands to reproduce the results.

## Notes & licenses

- **Code:** MIT — see [LICENSE](LICENSE).
- **Models:** Reverb-TTS weights are **CC BY-NC 4.0** (non-commercial); the Higgs Audio v2 codec and Whisper
  models have their own licenses. Check them before shipping anything commercial.
- **ChatGPT sign-in** uses the same OAuth client and Codex endpoint as the Codex CLI and Pi. It's undocumented
  and intended for personal use with your own subscription.
- Not affiliated with OpenAI or Apple.

Built on [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift), [Reverb-TTS](https://huggingface.co/software-mansion/Reverb-TTS),
[ExecuTorch](https://github.com/pytorch/executorch), [Pi](https://github.com/earendil-works/pi),
the [Model Context Protocol](https://modelcontextprotocol.io) and [skills.sh](https://skills.sh).
