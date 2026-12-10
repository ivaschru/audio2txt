import fs from 'node:fs';
import {createRequire, registerHooks} from 'node:module';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import pcmReader from './timing-fixture-pcm.cjs';

const [entry, modelDir, wavPath, asrResult, outPath] = process.argv.slice(2);
if (!outPath) {
  console.error('Usage: node check-diarizer-timing.mjs <worker.js> <models> <pcm16-mono-16k.wav> <asr.json> <result.json>');
  process.exit(2);
}

const modelFiles = ['config.json', 'processor_config.json', 'model_quantized.onnx', 'model_quantized.onnx_data'];
const entryURL = pathToFileURL(fs.realpathSync(entry)).href;
const {words} = JSON.parse(fs.readFileSync(asrResult, 'utf8'));
const pcm = pcmReader.openPCM16(wavPath);

// Run in its own Node process like the dedicated browser Worker. Use the
// same bundle and model. Only file access and message transport are adapted.
globalThis.require = createRequire(import.meta.url);
globalThis.self = globalThis;
// ORT uses Worker origin to resolve browser assets. In Node the bundle's
// file URL is already absolute and should have no web origin.
globalThis.location = {href: entryURL};
globalThis.Audio2TXTPCM = {read: (_source, start, end) => pcm.read(start, end)};
globalThis.Audio2TXTModelCache = {
  models: {nemotron: {}},
  async load({store}) {
    for (const name of modelFiles) store(name, fs.readFileSync(path.join(modelDir, name)));
  },
};

const browserAdapters = new Set(['/audio/local-assets/model-cache-v2.js', '/audio/local-assets/pcm.js']);
const hooks = registerHooks({
  resolve(specifier, options, next) {
    if (options.parentURL === entryURL && browserAdapters.has(specifier)) {
      // The worker imports these modules only for their global adapters.
      return {shortCircuit: true, url: 'data:text/javascript,export%20%7B%7D'};
    }
    return next(specifier, options);
  },
});

try {
  await import(entryURL);
  const document = await new Promise((resolve, reject) => {
    globalThis.postMessage = (data) => {
      if (data.type === 'error') reject(new Error(data.message));
      if (data.type === 'result') resolve(data.document);
    };
    Promise.resolve(globalThis.onmessage({data: {pcm: {size: pcm.size}, words}})).catch(reject);
  });
  const result = JSON.stringify(document);
  if (outPath === '-') process.stdout.write(result + '\n');
  else fs.writeFileSync(outPath, result);
  console.error(document.cues.length, 'cues');
} finally {
  pcm.close();
  hooks.deregister();
}
