# Jarvis performance measurements

The December 1, 2026 comparison uses the local snapshot of the working tree from immediately before the optimization pass, `9af302893f0810c7eb95428d42158b2e0aa46823`. That tree includes the existing canvas, background-worker, and voice features. Measurements were taken on an Apple M4 running macOS 27.2, Xcode 27.2, and Swift 6.4.2.

## Native processing

Each version was compiled with `swiftc -O`. The runner alternates the order of the two binaries over three runs and reports the median of their seven-batch process medians. All 68 output comparisons matched. The SwiftData fixture also checks ordering and latest-message reads after inserting, editing, moving, and deleting messages.

| Operation | Before | After | Speedup |
| --- | ---: | ---: | ---: |
| Parse a distinct 4 KiB rich reply into blocks | 6.75 ms | 0.419 ms | 16.1× |
| Look up blocks and style all inline text in a repeated 4,139-byte reply | 6.94 ms | 0.0219 ms | 316× |
| Revisit 50 distinct, short formatted replies after their first read | 8.54 ms | 0.0362 ms | 236× |
| Look up the repeated reply’s cached blocks alone | 6.66 ms | 0.251 µs | 26,536× |
| Style one repeated inline sentence | 20.7 µs | 0.280 µs | 73.7× |
| Order 400 messages in SwiftData | 10.18 ms | 0.638 ms | 16.0× |
| Read the newest of those 400 messages | 0.610 ms | 0.122 ms | 4.98× |
| Prepare a 445 KiB ASCII HTML report with missing head metadata | 22.06 ms | 1.21 ms | 18.2× |
| Partition 40 sentences for speech using a fixed size limit | 0.267 ms | 0.134 ms | 1.99× |
| Encode 10 seconds of 24 kHz audio as PCM WAV | 2.68 ms | 0.186 ms | 14.4× |

The repeated-reply workload traverses headings, paragraphs, lists, quotes, and table cells and styles their text. It measures the data SwiftUI receives before layout and drawing. Distinct replies exercise the parser before the block cache has an entry. The caches have count and byte-cost limits and can evict entries under memory pressure.

## Streaming bridge

The runtime groups nearby text deltas and sends the first immediately. Each turn has its own event stream. Aborting a turn cancels its Swift tool tasks and clears pending steering input. For MCP event streams, the fetch wrapper groups fragments of incomplete lines before passing them to the parser.

| Workload | Before | After |
| --- | ---: | ---: |
| 4 MiB MCP tool list through iPhone simulator WebKit | 109.0 ms | 39.6 ms |
| 4 MiB MCP tool list through the Node host harness | 1,392 ms | 60.1 ms |
| 1 MiB MCP tool list through the Node host harness | 86.5 ms | 10.3 ms |
| Messages to the host for a 200-word reply | 205 | 109 |
| Serialized bytes to the host for that reply | 21,872 | 14,515 |
| Serialized bytes to the host for a document tool call | 237,287 | 170,510 |
| Bundled JavaScript | 236,457 bytes | 210,081 bytes |

The iPhone 17 simulator (iOS 27.2) ran the same Debug native host with the original and updated JavaScript bundles. After a warm-up JSON probe in each fresh app launch, the timed SSE probe returned and verified all 4,194,313 bytes of the tool description. The median of three runs per bundle improved **2.75×**.

Node 26.13.1 ran each bundle three times against the same local mock, using ephemeral ports. Values are medians. The 4 MiB probe ranged from 1,382 to 1,526 ms before and 43 to 111 ms after. The 200-word reply took 3.39 s before and 3.38 s after, paced by the mock server’s delivery schedule. All 1,489 reply characters and the entire document sent to the native tool were checked. The old bundle lost the follow-up reply in all three interruption trials. The new bundle delivered the replacement reply in all three, with a median completion time of 204 ms.

## Voice synthesis

The release CLI took a median **0.897 s before and 0.844 s after** to launch, load the local model, synthesize a sentence, and write the WAV. Each binary ran once to warm the filesystem, followed by five timed fresh processes per version in alternating order. Every run produced the same 151,484-byte WAV, SHA-256 `c081c0baf925de00ce5ea91390d3cc859107f5ccdf0e8feef3386ad68de846f5`. Model inference still accounts for much of that time.

## Verification

The final build passed **41/41 app self-test stages** on the iPhone 17 simulator and the separate navigation playback check. The tests exercised real WebKit and URLSession, cancellation of an in-flight Swift tool, a voice clone cancelled before saving, MCP, canvas tools, background jobs, speech synthesis, and transcription. The Node bridge harness passed **17/17** checks, and ReverbKit passed **16/16** release unit tests.

## Reproducing the measurements

From the repository root on macOS, run the native comparison with a Git revision containing the pre-pass sources. Running `make bench` by itself measures the current working tree.

```sh
make bench BASELINE=9af302893f0810c7eb95428d42158b2e0aa46823
swift test -c release --package-path Packages/ReverbKit
```

The bridge harness runs the committed bundle directly. A fresh install and rebuild of the locked dependencies reproduced the bundled file byte for byte.

```sh
(cd PiRuntime && npm ci && npm run typecheck && npm run build && npm test)
baseline_bundle=$(mktemp)
git show 9af302893f0810c7eb95428d42158b2e0aa46823:Jarvis/Resources/Pi/pi-runtime.js > "$baseline_bundle"
node PiRuntime/test/runtime.test.mjs --bundle "$baseline_bundle" --skip-deadline
rm -f "$baseline_bundle"
```

The baseline run reports the interrupted-turn failure described above. Use `make selftest SIM="iPhone 17"` to run the full suite inside WebKit on an iOS simulator.

The voice comparison used the following command for each release build, with the same local models and preset voice.

```sh
reverb-cli say --models Packages/ReverbKit/.models --voice en_male_narrator_1 \
  --seed 7 --steps 6 --text "Here is the weather report for the afternoon." --out voice.wav
```
