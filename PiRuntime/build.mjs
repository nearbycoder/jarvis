// Bundles the Pi harness for the Jarvis WKWebView host.
//   node build.mjs           → ../Jarvis/Resources/Pi/{pi-runtime.js,index.html}
import { build } from "esbuild";
import { mkdirSync, writeFileSync, statSync } from "node:fs";
import { builtinModules } from "node:module";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const outDir = resolve(here, "../Jarvis/Resources/Pi");
mkdirSync(outDir, { recursive: true });

const emptyShim = join(here, "shims/empty.cjs");
const cryptoShim = join(here, "shims/crypto.cjs");
const nodeBuiltins = new Set([...builtinModules, ...builtinModules.map((m) => `node:${m}`)]);

/** Resolve every Node built-in to an inert stub (only Node-only code paths use them). */
const nodeStubs = {
  name: "node-stubs",
  setup(b) {
    b.onResolve({ filter: /.*/ }, (args) => {
      if (args.path === "crypto" || args.path === "node:crypto") return { path: cryptoShim };
      if (args.path === "buffer" || args.path === "node:buffer") {
        return { path: join(here, "node_modules/buffer/index.js") };
      }
      if (nodeBuiltins.has(args.path) || args.path.startsWith("node:")) return { path: emptyShim };
      return undefined;
    });
  },
};

const result = await build({
  entryPoints: [join(here, "src/main.ts")],
  bundle: true,
  format: "iife",
  platform: "browser",
  target: ["safari18"],
  conditions: ["browser", "import", "default"],
  mainFields: ["browser", "module", "main"],
  outfile: join(outDir, "pi-runtime.js"),
  minify: process.env.MINIFY !== "0",
  legalComments: "eof",
  sourcemap: false,
  metafile: true,
  define: {
    "process.env.NODE_ENV": '"production"',
    global: "globalThis",
  },
  inject: [join(here, "shims/globals.js")],
  plugins: [nodeStubs],
  logLevel: "warning",
});

writeFileSync(
  join(outDir, "index.html"),
  `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Jarvis Pi Runtime</title>
</head>
<body>
<!-- pi-runtime.js is injected by PiRuntime.swift as a WKUserScript (keeps script errors unmasked). -->
</body>
</html>
`,
);

const size = statSync(join(outDir, "pi-runtime.js")).size;
writeFileSync(join(here, "meta.json"), JSON.stringify(result.metafile));
console.log(`pi-runtime.js: ${(size / 1024).toFixed(1)} KiB → ${outDir}`);
