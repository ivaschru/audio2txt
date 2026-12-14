import * as ort from "./ort.wasm.min.mjs";

// Silero v4 (16 kHz, h/c state). Only dictation requests a speech check.
// Give the detector a gain-adjusted copy. The recognizer always reads the
// unmodified PCM, even if a single quiet phrase qualified the whole file.
ort.env.wasm.numThreads = 1;
ort.env.wasm.wasmPaths = new URL("./diarizer/", self.location.href).href;
const windowSize = 512;

async function hasSpeech(pcm) {
  const net = await ort.InferenceSession.create(new URL("./silero_vad.onnx", self.location.href).href,
    {executionProviders:["wasm"]});
  try {
    let h = new ort.Tensor("float32", new Float32Array(128), [2,1,64]);
    let c = new ort.Tensor("float32", new Float32Array(128), [2,1,64]);
    let active = 0, quiet = 0;
    for (let at = 0; at < pcm.size; at += 32000 * 20) {
      const samples = new Int16Array(await pcm.slice(at, at + 32000 * 20).arrayBuffer());
      let sum = 0, peak = 0;
      for (const value of samples) {
        sum += value * value;
        peak = Math.max(peak, Math.abs(value));
      }
      const rms = Math.sqrt(sum / samples.length);
      const gain = rms && rms < 32768 * .032 ? Math.min(.032 / rms, 1 / peak) : 1 / 32768;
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
    }
    return false;
  } finally { await net.release(); }
}

self.onmessage = async ({data}) => {
  try {
    self.postMessage({type:"result",speech:await hasSpeech(data.pcm)});
  } catch (e) {
    self.postMessage({type:"error",message:e.message || String(e)});
  }
};
