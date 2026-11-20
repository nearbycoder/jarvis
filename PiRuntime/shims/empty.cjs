// Stub for Node built-ins that pi's Node-only code paths import (stdio MCP transport, OAuth
// login servers, zstd, HTTP proxies). Those paths are never reached in the WebKit runtime.
// CommonJS so esbuild allows any named import from it.
function unavailable(name) {
  return function () {
    throw new Error("Node built-in '" + name + "' is unavailable in the Jarvis WebKit runtime");
  };
}
module.exports = new Proxy(
  {},
  {
    get(_t, prop) {
      if (prop === "__esModule") return false;
      if (prop === "default") return module.exports;
      return unavailable(String(prop));
    },
  },
);
