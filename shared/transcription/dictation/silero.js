import * as ort from "./ort.wasm.min.mjs";
import "./pcm.js";
import "./dictation.js";

// Android and the direct iPhone keyboard have no native Silero bridge.
// Plan once and check the exact same windows that GigaAM will receive.
// The page can release this separate WASM heap before starting recognition.
ort.env.wasm.numThreads = 1;
ort.env.wasm.wasmPaths = new URL("./diarizer/", self.location.href).href;
const windowSize = 512;

async function hasSpeech(net, samples) {
  // Reset the recurrent state at EVERY cut. A word at the beginning of
  // a long dictation must not qualify a later noise-only block as speech.
  let h = new ort.Tensor("float32", new Float32Array(128), [2,1,64]);
  let c = new ort.Tensor("float32", new Float32Array(128), [2,1,64]);
  let active = 0, quiet = 0, sum = 0, peak = 0;
  for (const value of samples) {
    sum += value * value;
    peak = Math.max(peak, Math.abs(value));
  }
  // Match DictationVAD.hpp and dictation.py. Quiet speech gets a gain
  // adjustment only in the detector, never in the decoder's source PCM.
  const rms = Math.sqrt(sum / samples.length);
  const gain = rms && rms < .032 ? Math.min(.032 / rms, 1 / peak) : 1;
  for (let start = 0; start < samples.length; start += windowSize) {
    const data = new Float32Array(windowSize);
    const n = Math.min(windowSize, samples.length - start);
    for (let i = 0; i < n; i++) data[i] = samples[start + i] * gain;
    const out = await net.run({[net.inputNames[0]]:new ort.Tensor("float32", data, [1,windowSize]),
      [net.inputNames[1]]:h, [net.inputNames[2]]:c});
    h = out[net.outputNames[1]];
    c = out[net.outputNames[2]];
    const p = out[net.outputNames[0]].data[0];
    if (p >= .4) {
      quiet = 0;
      active += n;
      if (active >= .08 * 16000) return true;
    } else if (p < .25) {
      quiet += n;
      if (quiet >= .2 * 16000) active = 0;
    }
  }
  return false;
}

self.onmessage = async ({data: {pcm}}) => {
  try {
    const keyboard = pcm instanceof Float32Array;
    const blocks = await Audio2TXTDictation.windows(pcm, keyboard ? pcm.length : pcm.size / 2);
    if (blocks.length) {
      const net = await ort.InferenceSession.create(new URL("./silero_vad.onnx", self.location.href).href,
        {executionProviders:["wasm"]});
      try {
        for (const block of blocks) {
          const {start, end, leading} = block;
          block.speech = end - start > leading && await hasSpeech(net, await Audio2TXTPCM.read(pcm, start, end));
        }
      } finally { await net.release(); }
    }
    // The keyboard lends its buffer to the detector. Transfer it back
    // without copying. Android already holds its disk-backed Blob.
    self.postMessage({type:"result", blocks, samples: keyboard ? pcm : undefined}, keyboard ? [pcm.buffer] : []);
  } catch (e) {
    self.postMessage({type:"error",message:e.message || String(e)});
  }
};
