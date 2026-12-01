// The slice of Node's `Buffer` that pi-mcp reaches in the WebKit runtime: UTF-8 byte counts of
// SSE lines and byte-accurate truncation of tool output.
//
// The full `buffer` polyfill counts bytes by building a JS array of every byte, and pi-mcp counts
// the whole pending SSE line after each network chunk, so a large tool result took seconds of JS
// time. The native encoder does the same count orders of magnitude faster, and the bundle drops
// the 27 KB polyfill.
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { ignoreBOM: true });

export class Buffer extends Uint8Array {
  static from(value) {
    if (typeof value !== "string") return super.from(value);
    const bytes = encoder.encode(value);
    return new Buffer(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  }

  static byteLength(value) {
    return typeof value === "string" ? encoder.encode(value).length : value.byteLength;
  }

  toString() {
    return decoder.decode(this);
  }
}
