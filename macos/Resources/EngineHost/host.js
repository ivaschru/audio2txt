// Native Swift owns the file selection and saves the document. These workers
// produce the same data as Mac and release one model before starting the next.
const assets = "/audio/local-assets/";
const bridge = window.webkit.messageHandlers.engine;

function runWorker(name, options, report) {
  const worker = new Worker(assets + name, {type: options.module ? "module" : "classic"});
  return new Promise((resolve, reject) => {
    worker.onerror = event => reject(new Error(event.message || "Не удалось запустить локальный модуль."));
    worker.onmessage = ({data}) => {
      if (data.type === "progress") report(data);
      if (data.type === "checkpoint") worker.postMessage({type: "checkpoint-committed"});
      if (data.type === "error") reject(new Error(data.message));
      if (data.type === "result") resolve(data);
    };
    worker.postMessage(options.data);
  }).finally(() => worker.terminate());
}

function progress(label, percent) {
  bridge.postMessage({type: "progress", label, percent: Math.floor(percent)});
}

function fraction({loaded, total}) {
  return total > 0 ? Math.min(1, loaded / total) : 0;
}

window.runAudio2TXT = async (speakers) => {
  try {
    const root = await navigator.storage.getDirectory();
    let document;
    try {
      const {pcm} = await runWorker("prepare.js", {
        module: true, data: {url: new URL("recording", location.href).href},
      }, data => progress("Подготовка аудио", 1 + 8 * fraction(data)));
      const asrEnd = speakers ? 69 : 99;
      const draft = await runWorker("worker-pcm-v3.js", {
        data: {pcm, diarize: speakers},
      }, data => {
        if (data.label === "Распознаю речь") {
          progress("Распознавание", 20 + (asrEnd - 20) * fraction(data));
        } else {
          progress("Загрузка модели распознавания", 10 + 9 * fraction(data));
        }
      });
      if (!draft.document.cues.length) throw new Error("В записи не обнаружена речь.");
      document = speakers ? (await runWorker("diarizer/worker-pcm-v3.js", {
        module: true, data: {pcm, words: draft.words},
      }, data => {
        if (data.label === "Размечаю говорящих") {
          progress("Разделение по говорящим", 78 + 21 * fraction(data));
        } else {
          progress("Загрузка модели говорящих", 70 + 7 * fraction(data));
        }
      })).document : draft.document;
      // The decoder emits 16 kHz mono s16 PCM. Mac stores the decoded
      // bounds alongside cues so rounding in AAC metadata cannot clip them.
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
