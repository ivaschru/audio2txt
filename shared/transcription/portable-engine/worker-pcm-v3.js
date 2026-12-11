"use strict";

importScripts("./model-cache-v2.js", "./pcm.js");

const model = Audio2TXTModelCache.models.gigaam;
const sampleRate = 16000;
let recognizer;
let runtime;

function progress(label, loaded, total) {
  self.postMessage({ type: "progress", label, loaded, total });
}

function createRuntime() {
  // A classic, single-threaded Worker avoids the cross-origin isolation
  // requirement and uses the same WASM build on desktop and mobile browsers.
  return new Promise((resolve, reject) => {
    self.Module = {
      locateFile: (name) => "./runtime/" + name,
      print: () => {},
      printErr: () => {},
      onRuntimeInitialized: resolve,
      onAbort: reject,
    };
    importScripts("./runtime/sherpa-onnx-asr.js", "./runtime/sherpa-onnx-wasm-main-asr-small.js");
  });
}

async function loadModel() {
  runtime ??= createRuntime();
  progress("Запускаю браузерный движок");
  await runtime;

  await Audio2TXTModelCache.load({
    ...model, progress,
    store: (file, bytes) => Module.FS_createDataFile("/", file, bytes, true, false, true),
  });

  progress("Загружаю GigaAM в память");
  recognizer = new OfflineRecognizer({
    featConfig: { sampleRate, featureDim: 64 },
    modelConfig: {
      transducer: { encoder: "/encoder.int8.onnx", decoder: "/decoder.onnx", joiner: "/joiner.onnx" },
      tokens: "/tokens.txt", modelType: "nemo_transducer", provider: "cpu", numThreads: 1,
    },
    decodingMethod: "greedy_search",
  }, Module);
  // ONNX Runtime has initialized its sessions. Remove filesystem copies
  // before decoding any audio so the browser can release the download buffers.
  for (const [file] of model.files) Module.FS_unlink("/" + file);
}

function nextCut(samples) {
  const end = samples.length;
  // Match the server's block boundaries: look for a quiet 20 ms window
  // between second 16 and second 22 instead of cutting mid-word.
  const frame = sampleRate / 50;
  let quietest = Infinity;
  let cut = end;
  for (let cursor = 16 * sampleRate; cursor < end; cursor += frame) {
    let level = 0;
    for (let i = cursor; i < cursor + frame; i++) level += Math.abs(samples[i]);
    if (level < quietest) {
      quietest = level;
      cut = cursor + frame;
    }
  }
  return cut;
}

function timedWords(result, offset, end) {
  // Like the server, use Sherpa's SentencePiece boundaries and its 40 ms
  // token frames. Keep the intact recognition block if its metadata differs.
  if (!result.tokens?.length || result.tokens.length !== result.timestamps?.length) return [];
  const words = [];
  let boundary = true;
  for (const [index, token] of result.tokens.entries()) {
    const time = result.timestamps[index];
    if (!Number.isFinite(time)) return [];
    const text = token.trim();
    if (!text) {
      boundary ||= Boolean(token);
      continue;
    }
    const start = Math.min(end - 1, offset + Math.max(0, Math.round(time * 1000)));
    const stop = Math.min(end, start + 40);
    if (boundary || /^\s/.test(token)) {
      words.push({text, start, end: stop});
    } else {
      const previous = words.at(-1);
      previous.text += text;
      // Sherpa can emit punctuation after the speaker has stopped. Render it
      // as part of the word without carrying its timestamp into diarization.
      if (/\P{P}/u.test(text)) previous.end = Math.max(previous.end, stop);
    }
    boundary = /\s$/.test(token);
  }
  return words.map(({text}) => text).join(" ") === result.text.trim().replace(/\s+/g, " ") ? words : [];
}

let checkpointCommitted;

function commitCheckpoint(checkpoint) {
  return new Promise((resolve) => {
    checkpointCommitted = resolve;
    self.postMessage({type: "checkpoint", ...checkpoint});
  });
}

function decodePortable(block) {
  const stream = recognizer.createStream();
  try {
    stream.acceptWaveform(sampleRate, block);
    recognizer.decode(stream);
    return recognizer.getResult(stream);
  } finally {
    stream.free();
  }
}

async function transcribe(source, total, diarize, resume, inference) {
  const cues = [];
  const words = [];
  for (let start = resume?.offset ?? 0; start < total;) {
    // Listen ahead up to 22 seconds and choose the same quiet boundary as
    // before. The next iteration re-reads only the unconsumed short tail.
    const windowEnd = Math.min(total, start + 22 * sampleRate);
    const window = await Audio2TXTPCM.read(source, start, windowEnd);
    const count = windowEnd === total ? window.length : nextCut(window);
    const end = start + count;
    const previousCues = cues.length;
    const previousWords = words.length;
    const excerpt = window.subarray(0, count);
    if (excerpt.some((value) => value !== 0)) {
      // Keep padding, block boundaries and all time conversion in this
      // worker. Only inference on the float samples is platform-specific.
      const block = excerpt.length >= sampleRate / 4 ? excerpt : new Float32Array(sampleRate / 4);
      if (block !== excerpt) block.set(excerpt);
      const result = inference ? await Audio2TXTPCM.infer(inference, {kind: "speech", samples: block})
        : decodePortable(block);
      const text = result.text.trim();
      if (text) {
        const blockStart = Math.floor(start * 1000 / sampleRate);
        const blockEnd = Math.round(end * 1000 / sampleRate);
        const first = result.timestamps?.[0];
        const last = result.timestamps?.at(-1);
        // Recognition uses relative token times. Keep source offsets and
        // clamp the padded end of a short clip to its true audio duration.
        const from = Number.isFinite(first)
          ? Math.min(blockEnd - 1, blockStart + Math.max(0, Math.round(first * 1000))) : blockStart;
        const to = Number.isFinite(last)
          ? Math.max(from + 1, Math.min(blockEnd, blockStart + Math.round(last * 1000) + 40)) : blockEnd;
        if (blockEnd > blockStart) {
          const cue = {start: from, end: to, speaker: null, text};
          cues.push(cue);
          if (diarize) {
            const timed = timedWords(result, blockStart, blockEnd);
            words.push(...(timed.length ? timed : [cue]));
          }
        }
      }
    }
    if (resume) {
      // Acknowledge one block at a time. The displayed progress must not
      // run ahead of the boundary committed by the page to IndexedDB.
      await commitCheckpoint({end, total,
        cues: cues.slice(previousCues), words: words.slice(previousWords)});
    }
    progress("Распознаю речь", end, total);
    start = end;
  }
  return {document: {speakers: {}, cues}, words};
}

self.onmessage = async ({data}) => {
  if (data.type === "checkpoint-committed") {
    const acknowledge = checkpointCommitted;
    checkpointCommitted = null;
    acknowledge?.();
    return;
  }
  // Existing tabs can still request an uninterrupted pass, including with
  // raw PCM. Only pages supplying resume participate in checkpointing.
  const samples = data.samples ?? (data instanceof Float32Array ? data : undefined);
  const source = data.pcm ?? samples;
  const total = data.pcm ? data.pcm.size / 2 : samples.length;
  const diarize = Boolean(data.diarize);
  const resume = data.resume;
  try {
    if (!data.inference && !recognizer && (resume?.offset ?? 0) < total) await loadModel();
    progress("Распознаю речь", resume?.offset, resume ? total : undefined);
    const result = await transcribe(source, total, diarize, resume, data.inference);
    // Only the old message contract can request the original Float32 input.
    const returnSamples = Boolean(samples) && diarize && data.returnSamples !== false;
    self.postMessage({
      type: "result", ...result, duration: total / sampleRate,
      samples: returnSamples ? samples : undefined,
    }, returnSamples ? [samples.buffer] : []);
  } catch (failure) {
    self.postMessage({ type: "error", message: failure?.message || "Браузер не смог завершить обработку." });
  }
};
