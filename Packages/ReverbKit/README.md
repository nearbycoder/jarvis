# ReverbKit

On-device [Reverb-TTS](https://huggingface.co/software-mansion/Reverb-TTS) for iOS 26+ / macOS 15+:
text → 24 kHz speech in the voice of a 3–10 s reference clip, plus voice cloning from a
recording, running on [ExecuTorch](https://github.com/pytorch/executorch) 1.6 (SwiftPM).

The host-side pipeline (prompt, Qwen2 BPE tokenizer, length estimate, chunking, masked-diffusion
sampler, post-processing) is a port of Software Mansion's React Native ExecuTorch implementation,
cross-checked against the Python `reverb-tts` package.

## Usage

```swift
import ReverbKit

let store = ReverbModelStore(root: ReverbModelStore.defaultRoot())
let set = ReverbModelSet.recommended()                 // XNNPACK backbone + decoder + encoder
try await store.download(set) { print("\($0 * 100)%") } // ~770 MB; ~370 MB with includeEncoder: false

let engine = ReverbEngine(store: store, modelSet: set)
try await engine.load()

let voice = try ReverbResources.presetVoice(named: "en_female_narrator")!
for try await chunk in engine.stream("Hello! How can I help?", voice: voice, language: "en") {
    play(chunk)                                         // [Float], mono, 24 kHz
}

// Clone a voice (needs the encoder file); the transcript must match the recording.
let mine = try await engine.cloneVoice(name: "Me", fileURL: recordingURL,
                                       transcript: "Exactly what I said in the clip.", language: "en")
try mine.jsonData().write(to: voicesDir.appendingPathComponent("me.json"))
```

## Integrating into an app target

* Link with **`-all_load`** (Other Linker Flags). ExecuTorch registers its backends and kernels
  from static initializers; without it loading fails with "backend not registered".
* No extra resources: `tokenizer.json` and the 16 preset voices ship in the package bundle.
* Models are downloaded at runtime (Hugging Face, pinned to `v1.0.0`) into
  `Application Support/ReverbKit/models` (excluded from backup).

## Backends — what runs where (upstream ExecuTorch 1.6.0)

| File | Size | Status |
|---|---|---|
| `reverb_xnnpack_8da8w.pte` (backbone) | 326 MB | ✅ device, simulator, macOS |
| `codec_decoder_coreml_fp16.pte` | 44 MB | ⚠️ works on macOS, decodes to silence in the iOS Simulator — replaced |
| `codec_decoder_xnnpack_fp16.pte` | 84 MB | ✅ default (verified macOS + iOS Simulator, Whisper round-trip) |
| `codec_encoder_xnnpack_int8.pte` | 400 MB | ✅ (used for cloning) |
| `reverb_mlx_int8.pte` (backbone) | 352 MB | ❌ loads, but execution fails: `[scatter_add_axis] Axis 101 is out of bounds` — exported for SM's 1.4.1 fork (also fails on upstream 1.5.0) |
| `codec_encoder_coreml_{int8,int4}.pte` | 176/136 MB | ❌ returns all-zero codes; CPU crashes (BNNS) from 185 frames; GPU/ANE compile fails |

When a compatible MLX export appears, add a `ReverbBackend` case and link `backend_mlx`.

## Text normalization

Reverb expects verbalized text. The reference runtimes use Verbalis (no Swift API), so
`ReverbTextNormalizer` provides a rule-based verbalizer for the 7 languages (markdown/emoji
stripping, URLs, currency, %, times, ordinals, years, decimals, numbers via
`NumberFormatter.spellOut`). Plug a better one in through `ReverbTextNormalizing`.

## `reverb-cli` (macOS)

```
swift build -c release --product reverb-cli
.build/release/reverb-cli download --models .models
.build/release/reverb-cli say   --models .models --voice en_male_narrator_1 --text "Hi there." --out hi.wav [--stream] [--seed 7]
.build/release/reverb-cli clone --models .models --audio ref.m4a --transcript "…" --lang en --out me.json
.build/release/reverb-cli say   --models .models --voice me.json --text "…" --out out.wav
```

## Licenses

Code: Apache 2.0 (upstream). Reverb weights: **CC BY-NC 4.0** (non-commercial). Codec weights:
Boson AI Higgs Audio v2 tokenizer license.
