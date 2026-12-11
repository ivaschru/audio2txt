"use strict";

// The same reader works in the classic GigaAM worker and the module
// Nemotron worker. A Blob refers to browser-stored PCM. Only a requested
// window is materialized; the legacy Float32 input is for existing tabs.
globalThis.Audio2TXTPCM = {
  // Each worker awaits one model evaluation before advancing its stream.
  // Native Apple builds supply a distinct MessagePort per worker request.
  // Use structured cloning so the source floats remain available for the
  // two-channel gain correction and for the next block's quiet boundary.
  infer(port, data) {
    return new Promise((resolve, reject) => {
      port.onmessage = ({data}) => data.error ? reject(new Error(data.error)) : resolve(data.result);
      port.postMessage(data);
    });
  },
  async read(source, start, end) {
    if (source instanceof Float32Array) return source.subarray(start, end);
    const bytes = await source.slice(start * 2, end * 2).arrayBuffer();
    if (bytes.byteLength !== (end - start) * 2) throw new Error("Не удалось прочитать локальный блок аудио.");
    const pcm = new Int16Array(bytes);
    return Float32Array.from(pcm, (sample) => sample / 32768);
  },
};
