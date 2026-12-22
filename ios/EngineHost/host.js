import {LocalProgress} from "./progress.mjs";

// The native app grants this page access only to one recording and the
// bundled workers. Keep all models and worker state scoped to that job.
const assets = "/audio/local-assets/";
const bridge = window.webkit.messageHandlers.engine;

// Exactly one request is in flight on a worker. GigaAM stays warm between
// requests, but its recognizer creates a fresh stream for each waveform.
async function request(worker, data, report, transfer = []) {
  const native = window.webkit.messageHandlers.inference;
  if (!native || (!data.pcm && !data.samples)) return send(worker, data, report, transfer);
  const {port1, port2} = new MessageChannel();
  port1.onmessage = async ({data: job}) => {
    try {
      // WKScriptMessageHandler transports property-list values. Encode the
      // exact typed-array view, never the rest of the backing PCM window.
      if (job.kind === "speech") {
        job.samples = encode(job.samples);
        port1.postMessage({result: JSON.parse(await native.postMessage(job))});
      } else {
        for (const input of job.inputs) input.data = encode(input.data);
        const result = await native.postMessage(job);
        for (const output of result) output.data = decode(output.data);
        port1.postMessage({result}, result.map(out => out.data.buffer));
      }
    } catch (error) {
      port1.postMessage({error: String(error)});
    }
  };
  try {
    return await send(worker, {...data, inference: port2}, report, [...transfer, port2]);
  } finally {
    port1.close();
  }
}

function encode(view) {
  const bytes = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
  if (bytes.toBase64) return bytes.toBase64();
  let text = "";
  for (let i = 0; i < bytes.length; i += 8192) text += String.fromCharCode(...bytes.subarray(i, i + 8192));
  return btoa(text);
}

function decode(text) {
  const bytes = Uint8Array.fromBase64 ? Uint8Array.fromBase64(text) : Uint8Array.from(atob(text), c => c.charCodeAt(0));
  return new Float32Array(bytes.buffer, bytes.byteOffset, bytes.byteLength / 4);
}

function send(worker, data, report, transfer) {
  return new Promise((resolve, reject) => {
    worker.onerror = event => reject(new Error(event.message || "Не удалось запустить локальный модуль."));
    worker.onmessage = ({data}) => {
      if (data.type === "progress") report(data);
      if (data.type === "error") reject(new Error(data.message));
      if (data.type === "result") resolve(data);
    };
    worker.postMessage(data, transfer);
  });
}

async function once(name, data, report, transfer) {
  const worker = new Worker(assets + name, {type: "module"});
  try {
    return await request(worker, data, report, transfer);
  } finally {
    worker.terminate();
  }
}

function progress(label, percent) {
  bridge.postMessage({type: "progress", label, percent});
}

async function recognize(pcm, speakers, meter, dictation, caseHints) {
  const asr = new Worker(assets + (dictation ? "dictation-worker.js" : "worker-pcm-v3.js"));
  const diarizer = speakers ? new Worker(assets + "diarizer/worker-pcm-v3.js", {type: "module"}) : null;
  // Оба обработчика читают один PCM. Учитываем только их счётчики аудио.
  // События загрузки файлов модели тоже содержат loaded и total, но в байтах.
  async function pass(worker, options, key, label) {
    const result = await request(worker, options, data => {
      if (data.label === label) meter.step(key, data);
    });
    meter.completed(key);
    return result;
  }
  try {
    const [draft, activity] = await Promise.all([
      pass(asr, dictation ? {pcm, caseHints} : {pcm, diarize: speakers}, "speech", "Распознаю речь"),
      diarizer && pass(diarizer, {pcm, turnsOnly: true}, "voices", "Размечаю говорящих")
        .finally(() => diarizer.terminate()),
    ]);
    if (!draft.document.cues.length) {
      // Молчание или шум при диктовке – штатный исход. Возвращаем пустой
      // список, чтобы приложение отличало его от ошибки загрузки модели.
      if (dictation) return draft.document;
      throw new Error("В записи не обнаружена речь.");
    }
    if (!speakers) return draft.document;

    // Nemotron has released its heap. The assembly worker loads Conv-TasNet
    // lazily and transfers only separated PCM to the existing ASR worker.
    // The port carries no samples at all on a recording without overlaps.
    const {port1, port2} = new MessageChannel();
    port1.onmessage = async ({data: samples}) => {
      try {
        const {words} = await request(asr, {samples, diarize: true, returnSamples: false},
          () => {}, [samples.buffer]);
        port1.postMessage({words});
      } catch (error) {
        port1.postMessage({error: error.message});
      }
    };
    try {
      const result = await once("diarizer/worker-pcm-v3.js",
        {type: "separate-overlaps", pcm, words: draft.words, turns: activity.turns, asrPort: port2},
        data => {
          if (data.label === "Разделяю наложения голосов") meter.overlaps(data);
        }, [port2]);
      return result.document;
    } finally {
      port1.close();
    }
  } finally {
    // Also stop a sibling pass if the other one failed or returned no text.
    asr.terminate();
    diarizer?.terminate();
  }
}

window.runAudio2TXT = async (speakers, dictation = false, requireNative = false, history = {}, duration = 0, caseHints = "") => {
  try {
    // У старых прототипов остаётся WebAssembly. В актуальной сборке
    // отсутствие обработчика означало бы обход Silero и другого графа.
    if (requireNative && !window.webkit.messageHandlers.inference) {
      throw new Error("Не удалось подключить локальный движок Audio2TXT.");
    }
    const meter = new LocalProgress(speakers, history, progress);
    const root = await navigator.storage.getDirectory();
    let document, timing;
    try {
      const {pcm} = await once("prepare.js", {url: new URL("recording", location.href).href},
        () => meter.preparing(duration));
      // Mono s16 at 16 kHz gives 32 bytes per millisecond. Preserve the
      // decoder's end time even when container metadata rounds it differently.
      meter.prepared(pcm.size / 32000);
      document = await recognize(pcm, speakers && !dictation, meter, dictation, caseHints);
      document.duration_ms = Math.round(pcm.size / 32);
      timing = meter.finish();
    } finally {
      await Promise.allSettled(["source", "pcm"].map(name => root.removeEntry(name)));
    }
    bridge.postMessage({type: "result", document, timing});
  } catch (error) {
    bridge.postMessage({type: "error", message: error.message});
  }
};

bridge.postMessage({type: "ready"});
