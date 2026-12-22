"use strict";

// Separate entry point for dictation jobs only. Import the pinned worker
// for its decoder, model loader and native bridge, not its recording loop.
importScripts("./worker-pcm-v3.js", "./dictation.js");
self.onmessage = async ({data}) => {
  try {
    const {pcm, inference, caseHints} = data;
    if (!inference && !recognizer) await loadModel();
    const decode = samples => inference
      ? Audio2TXTPCM.infer(inference, {kind: "speech", samples})
      : decodePortable(samples);
    const document = await Audio2TXTDictation.transcribe(pcm, pcm.size / 2, caseHints, decode,
      (loaded, total) => progress("Распознаю речь", loaded, total), data.blocks);
    self.postMessage({type: "result", document});
  } catch (error) {
    self.postMessage({type: "error", message: error.message || "Не удалось распознать диктовку."});
  }
};
