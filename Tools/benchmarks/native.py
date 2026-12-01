#!/usr/bin/env python3
"""Benchmark native Jarvis processing on macOS. Pass --baseline <Git revision> for a checked comparison."""

import argparse
import json
from pathlib import Path
import statistics
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SOURCES = [
    "Jarvis/Data/Models.swift",
    "Jarvis/Services/Files/GeneratedFiles.swift",
    "Packages/ReverbKit/Sources/ReverbKit/ReverbVoice.swift",
    "Packages/ReverbKit/Sources/ReverbKit/ReverbAudio.swift",
    "Packages/ReverbKit/Sources/ReverbKit/ReverbText.swift",
    "Packages/ReverbKit/Sources/ReverbKit/TextNormalizer.swift",
    "Jarvis/Services/MCP/MCPCatalog.swift",
    "Jarvis/Shared/AssistantTint.swift",
]
MARKDOWN = "Jarvis/Features/Conversation/Markdown.swift"
RICH_TEXT = "Jarvis/Features/Conversation/RichText.swift"


def read_source(path, revision):
    if revision is None:
        return (ROOT / path).read_bytes()
    return subprocess.check_output(["git", "show", f"{revision}:{path}"], cwd=ROOT)


def build(directory, revision):
    directory.mkdir()
    paths = []
    for source in SOURCES:
        target = directory / Path(source).name
        target.write_bytes(read_source(source, revision))
        paths.append(target)
    # Older trees keep the Foundation-only parser in the iOS SwiftUI view file.
    has_markdown = (ROOT / MARKDOWN).exists() if revision is None else subprocess.run(
        ["git", "cat-file", "-e", f"{revision}:{MARKDOWN}"], cwd=ROOT, stderr=subprocess.DEVNULL
    ).returncode == 0
    if has_markdown:
        markdown = read_source(MARKDOWN, revision)
    else:
        rich = read_source(RICH_TEXT, revision)
        markdown = b"import Foundation\n" + rich.split(b"// MARK: - Parsing\n", 1)[1].split(b"// MARK: - Rendering", 1)[0]
    parser = directory / "Markdown.swift"
    parser.write_bytes(markdown)
    main = directory / "main.swift"
    main.write_bytes((HERE / "transcript.swift").read_bytes())
    binary = directory / "JarvisBench"
    subprocess.run(
        ["xcrun", "swiftc", "-O", "-swift-version", "6", "-module-name", "JarvisBench",
         "-o", binary, *paths, parser, HERE / "processing.swift", main], check=True
    )
    return binary


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--baseline", help="A Git revision containing the pre-change application sources")
    args.add_argument("--json", type=Path, help="Write each run's timings and the final medians")
    options = args.parse_args()
    timings = {}
    reference = None
    with tempfile.TemporaryDirectory(prefix="jarvis-bench-") as temporary:
        work = Path(temporary)
        builds = {}
        if options.baseline:
            builds["before"] = build(work / "before", options.baseline)
        builds["after"] = build(work / "after", None)
        for run in range(3):
            for version in (list(builds) if run % 2 == 0 else list(reversed(builds))):
                result = json.loads(subprocess.check_output([builds[version]]))
                if reference is None:
                    reference = result["outputs"]
                elif reference != result["outputs"]:
                    raise SystemExit(f"Output mismatch in the {version} build on run {run + 1}.")
                for label, duration in result["timings"]:
                    timings.setdefault(label, {}).setdefault(version, []).append(duration)

    print(f'{len(reference)} outputs matched across runs ({result["replyBytes"]}-byte rich reply).')
    print("Microseconds per operation, median of 3 process medians (7 batches per process)")
    medians = {}
    for label, runs in timings.items():
        medians[label] = {version: statistics.median(times) for version, times in runs.items()}
        current = medians[label]["after"]
        if options.baseline:
            previous = medians[label]["before"]
            print(f"{label:40} {previous:10.2f} -> {current:10.2f}  ({previous / current:,.2f}x)")
        else:
            print(f"{label:40} {current:10.2f}")
    if options.json:
        options.json.write_text(json.dumps({"baseline": options.baseline, "unit": "microseconds",
            "matchingOutputs": len(reference), "timings": timings, "medians": medians}, indent=2) + "\n")


if __name__ == "__main__":
    main()
