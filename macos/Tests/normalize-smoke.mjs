import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

// A tenth of a second of synthetic stereo PCM. Different channel waveforms
// make the fixture sensitive to either channel disappearing during downmix.
// Generate it here so every contributor gets the same bytes without an asset.
const frames = 4800;
const wav = Buffer.alloc(44 + frames * 4);
wav.write("RIFF", 0);
wav.writeUInt32LE(wav.length - 8, 4);
wav.write("WAVEfmt ", 8);
wav.writeUInt32LE(16, 16); // fmt payload length
wav.writeUInt16LE(1, 20); // integer PCM
wav.writeUInt16LE(2, 22);
wav.writeUInt32LE(48000, 24);
wav.writeUInt32LE(192000, 28); // bytes per second
wav.writeUInt16LE(4, 32); // bytes per stereo frame
wav.writeUInt16LE(16, 34);
wav.write("data", 36);
wav.writeUInt32LE(frames * 4, 40);
for (let frame = 0; frame < frames; frame++) {
  wav.writeInt16LE((frame % 113 - 56) * 90, 44 + frame * 4);
  wav.writeInt16LE((frame % 59 - 29) * 200, 46 + frame * 4);
}

const decoder = pathToFileURL(`${resolve(process.argv[2])}/`);
// The production module runs in a worker. Supply just the synchronous Blob
// reader the Emscripten filesystem expects and use the actual shipped WASM.
globalThis.self = { location: { href: new URL("ffmpeg-core.js", decoder).href } };
globalThis.FileReaderSync = class {
  readAsArrayBuffer(part) { return part.buffer; }
};
const { default: createCore } = await import(new URL("ffmpeg-core.js", decoder));
const { normalize } = await import(new URL("portable-normalize.mjs", decoder));
const core = await createCore({ wasmBinary: await readFile(new URL("ffmpeg-core.wasm", decoder)) });
const log = [];
core.setLogger(({ message }) => log.push(message));
const fixture = {
  size: wav.length,
  slice(start, end) {
    const bytes = Uint8Array.from(wav.subarray(start, end));
    return { size: bytes.length, buffer: bytes.buffer };
  },
};
const hash = createHash("sha256");
let length = 0;
try {
  normalize(core, fixture, bytes => {
    length += bytes.length;
    hash.update(bytes);
  });
} catch (error) {
  for (const message of log) console.error(message);
  throw error;
}
assert.equal(length, 3200, "Expected 1600 mono samples at 16 kHz");
assert.equal(hash.digest("hex"), "d89b4fbd0bc01930d0019bb7ce351a857f4cdd0618580668d03d5e45982cb963");
console.log("Synthetic WAV normalized to the expected PCM16.");
