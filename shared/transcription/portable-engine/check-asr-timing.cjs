const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

// Run the actual browser worker with local fixture files and pinned build
// assets. The VM adapter replaces transport only. WASM, token timestamps,
// block splitting and words are processed by the production worker code.
const [runtime, worker, modelDir, wavPath, outPath, mode = 'speakers'] = process.argv.slice(2);
if (!outPath) {
  console.error('Usage: node check-asr-timing.cjs <runtime> <worker.js> <models> <pcm16-mono-16k.wav> <result.json>');
  process.exit(2);
}
const models = ['encoder.int8.onnx', 'decoder.onnx', 'joiner.onnx', 'tokens.txt'];
const {openPCM16} = require('./timing-fixture-pcm.cjs');

let finish;
let fail;
const outcome = new Promise((resolve, reject) => { finish = resolve; fail = reject; });
const files = fs.readdirSync(runtime);
const glue = files.find(name => /^sherpa-onnx-wasm-main-asr.*\.js$/.test(name));
if (!glue) throw new Error('Missing Sherpa WASM loader');
// The portable build serves the loader at the old browser route, while
// Emscripten still requests its original WASM filename.
const loaderBinary = glue.replace(/\.js$/, '.wasm');
const binary = files.includes(loaderBinary) ? loaderBinary : 'sherpa-onnx-wasm-main-asr.wasm';
const pcm = openPCM16(wavPath);
const context = vm.createContext({
  console, WebAssembly, Uint8Array, Float32Array, TextDecoder, URL, setTimeout, clearTimeout,
  // The Emscripten 4 loader checks for this Worker global before using its
  // single-threaded Worker runtime. Script and WASM I/O are supplied below.
  WorkerGlobalScope: class WorkerGlobalScope {},
  performance, location: {href: 'http://localhost/candidate-worker.js'},
});
context.self = context;
context.Audio2TXTPCM = {read: (_source, start, end) => pcm.read(start, end)};
context.Audio2TXTModelCache = {
  models: {gigaam: {files: models.map(file => [file])}},
  async load({store}) {
    for (const file of models) store(file, fs.readFileSync(path.join(modelDir, file)));
  },
};
context.importScripts = (...urls) => {
  for (const url of urls) {
    if (!url.startsWith('./runtime/')) continue;
    const name = path.basename(url);
    const actual = name.startsWith('sherpa-onnx-wasm-main-asr') ? glue : name;
    if (actual === glue) context.Module.wasmBinary = fs.readFileSync(path.join(runtime, binary));
    vm.runInContext(fs.readFileSync(path.join(runtime, actual), 'utf8'), context, {filename: actual});
  }
};
context.postMessage = (data) => {
  if (data.type === 'error') fail(new Error(data.message));
  if (data.type === 'result') finish(data);
};
async function main() {
  try {
    vm.runInContext(fs.readFileSync(worker, 'utf8'), context, {filename: worker});
    context.onmessage({data: {pcm: {size: pcm.size}, diarize: mode === 'speakers'}}).catch(fail);
    const {document, words} = await outcome;
    const json = JSON.stringify({document, words});
    if (outPath === '-') process.stdout.write(json + '\n');
    else fs.writeFileSync(outPath, json);
    console.error(document.cues.length, 'cues,', words.length, 'words');
  } finally {
    pcm.close();
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
