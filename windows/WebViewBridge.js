"use strict";
// Adapt WKScriptMessageHandlerWithReply to WebView2 without changing the
// upstream worker algorithms. The private page has no general native API.
(() => {
  const bridge = window.chrome.webview;
  let nextId = 0;
  const waiting = new Map();
  bridge.addEventListener("message", ({data}) => {
    const callback = waiting.get(data.id);
    if (!callback) return;
    waiting.delete(data.id);
    if (data.error) callback.reject(new Error(data.error));
    else callback.resolve(data.result);
  });
  function send(message) {
    return new Promise((resolve, reject) => {
      const id = ++nextId;
      waiting.set(id, {resolve, reject});
      bridge.postMessage({...message, id});
    });
  }
  window.webkit = {messageHandlers: {
    engine: {postMessage: message => bridge.postMessage(message)},
    inference: {postMessage: job => send({type: "infer", job})}
  }};

  // Тот же prepare.js и FFmpeg с -map 0:a:0 -vn, что и для локального
  // распознавания. Для отправки в облако пропускаем все этапы после PCM.
  window.extractCloudAudio = async () => {
    try {
      const root = await navigator.storage.getDirectory();
      const worker = new Worker("/audio/local-assets/prepare.js", {type: "module"});
      try {
        const pcm = await new Promise((resolve, reject) => {
          worker.onerror = event => reject(new Error(event.message));
          worker.onmessage = ({data}) => {
            if (data.type === "result") resolve(data.pcm);
            if (data.type === "error") reject(new Error(data.message));
          };
          worker.postMessage({url: new URL("recording", location.href).href});
        });
        // WebView2 обменивается JSON. Не собираем в памяти весь файл и
        // ждём подтверждения перед чтением следующего блока с диска.
        const block = 384 * 1024;
        for (let start = 0; start < pcm.size; start += block) {
          const view = new Uint8Array(await pcm.slice(start, start + block).arrayBuffer());
          let text = "";
          if (!view.toBase64) {
            for (let i = 0; i < view.length; i += 8192)
              text += String.fromCharCode(...view.subarray(i, i + 8192));
          }
          await send({type: "pcm", bytes: view.toBase64 ? view.toBase64() : btoa(text)});
        }
      } finally {
        worker.terminate();
        await Promise.allSettled(["source", "pcm"].map(name => root.removeEntry(name)));
      }
      bridge.postMessage({type: "extracted"});
    } catch (error) {
      const message = error.message.startsWith("Normalization exit")
        ? "Не удалось извлечь звук. Проверьте, есть ли в файле звуковая дорожка."
        : "Не удалось извлечь звуковую дорожку. " + error.message;
      bridge.postMessage({type: "error", message});
    }
  };
  // A module load failure can happen before the normal "ready" event.
  window.addEventListener("error", event => bridge.postMessage({
    type: "error", message: event.message || "Не удалось открыть файлы движка."
  }), true);
})();
