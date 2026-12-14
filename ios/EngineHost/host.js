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
  bridge.postMessage({type: "progress", label, percent: Math.floor(percent)});
}

function fraction({loaded, total}) {
  return total > 0 ? Math.min(1, loaded / total) : 0;
}

async function recognize(pcm, speakers, dictation) {
  const asr = new Worker(assets + "worker-pcm-v3.js");
  const diarizer = speakers ? new Worker(assets + "diarizer/worker-pcm-v3.js", {type: "module"}) : null;
  // The models read the same immutable Blob. Neither pass chooses the
  // other's boundaries. Combine their progress so a slower model cannot
  // rewind the UI when it finishes loading after its neighbour.
  let speech = 0, voices = 0;
  function report() {
    const done = speakers ? 9 + 49 * speech + 22 * voices : 9 + 90 * speech;
    progress(speakers ? "Распознавание речи и разметка говорящих" : "Распознавание речи", done);
  }
  try {
    const [draft, activity] = await Promise.all([
      request(asr, {pcm, diarize: speakers}, data => {
        speech = Math.max(speech, data.label === "Распознаю речь"
          ? 0.15 + 0.85 * fraction(data) : 0.15 * fraction(data));
        report();
      }),
      diarizer && request(diarizer, {pcm, turnsOnly: true}, data => {
        voices = Math.max(voices, data.label === "Размечаю говорящих"
          ? 0.15 + 0.85 * fraction(data) : 0.15 * fraction(data));
        report();
      }).finally(() => diarizer.terminate()),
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
          if (data.label === "Разделяю наложения голосов") progress(data.label, 80 + 19 * fraction(data));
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

window.runAudio2TXT = async (speakers, dictation = false, requireNative = false) => {
  try {
    // У старых прототипов остаётся WebAssembly. В актуальной сборке
    // отсутствие обработчика означало бы обход Silero и другого графа.
    if (requireNative && !window.webkit.messageHandlers.inference) {
      throw new Error("Не удалось подключить локальный движок Audio2TXT.");
    }
    const root = await navigator.storage.getDirectory();
    let document;
    try {
      const {pcm} = await once("prepare.js", {url: new URL("recording", location.href).href},
        data => progress("Подготовка аудио", 1 + 8 * fraction(data)));
      document = await recognize(pcm, speakers, dictation);
      // Mono s16 at 16 kHz gives 32 bytes per millisecond. Preserve the
      // decoder's end time even when container metadata rounds it differently.
      document.duration_ms = Math.round(pcm.size / 32);
    } finally {
      await Promise.allSettled(["source", "pcm"].map(name => root.removeEntry(name)));
    }
    bridge.postMessage({type: "result", document});
  } catch (error) {
    bridge.postMessage({type: "error", message: error.message});
  }
};

bridge.postMessage({type: "ready"});
