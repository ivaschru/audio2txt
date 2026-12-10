import {closeSync, fstatSync, openSync, readFileSync, readSync, writeFileSync, writeSync} from "node:fs";
import {createRequire} from "node:module";
import {dirname, join, resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {normalize} from "./portable-normalize.mjs";

const require = createRequire(import.meta.url);
const [loader, source, destination, format = 'pcm'] = process.argv.slice(2);
if (!destination || !["pcm", "wav"].includes(format)) {
  console.error("Usage: node check-portable-normalize.mjs <ffmpeg-core.js> <source> <output> [pcm|wav]");
  process.exit(2);
}
const modulePath = resolve(loader);
const wasmBinary = readFileSync(join(dirname(modulePath), "ffmpeg-core.wasm"));
globalThis.self = {location:{href:pathToFileURL(modulePath).href}};
// The published UMD loader targets a Worker. In this standalone process,
// give WORKERFS a file with the same synchronous slice interface as a Blob.
globalThis.FileReaderSync = class {
  readAsArrayBuffer(part) { return part.buffer; }
};
const core = await require(modulePath)({wasmBinary});
core.setLogger(({message}) => console.error(message));
const input = openSync(source, "r");
const size = fstatSync(input).size;
const output = openSync(destination, "w");
let written = 0;
const wav = format === "wav";
try {
  // The byte count is only known at EOF. Reserve the WAV header and fill
  // it in after streaming, without keeping any copy of the audio in RAM.
  if (wav) writeFileSync(output, Buffer.alloc(44));
  normalize(core, {
    size,
    slice(start, end) {
      const bytes = new Uint8Array(Math.min(end, size) - start);
      const read = readSync(input, bytes, 0, bytes.length, start);
      return {size: read, buffer: read === bytes.length ? bytes.buffer : bytes.buffer.slice(0, read)};
    },
  }, bytes => {
    writeFileSync(output, bytes);
    written += bytes.length;
  });
  if (wav) {
    const header = Buffer.alloc(44);
    header.write("RIFF", 0);
    header.writeUInt32LE(written + 36, 4);
    header.write("WAVEfmt ", 8);
    header.writeUInt32LE(16, 16);
    header.writeUInt16LE(1, 20); // signed PCM
    header.writeUInt16LE(1, 22); // mono
    header.writeUInt32LE(16_000, 24);
    header.writeUInt32LE(32_000, 28);
    header.writeUInt16LE(2, 32);
    header.writeUInt16LE(16, 34);
    header.write("data", 36);
    header.writeUInt32LE(written, 40);
    // Disk errors or an incomplete header must fail the decode stage.
    if (writeSync(output, header, 0, header.length, 0) !== header.length) {
      throw new Error("Incomplete WAV header");
    }
  }
} finally {
  closeSync(input);
  closeSync(output);
}
