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
  window.webkit = {messageHandlers: {
    engine: {postMessage: message => bridge.postMessage(message)},
    inference: {postMessage(job) {
      return new Promise((resolve, reject) => {
        const id = ++nextId;
        waiting.set(id, {resolve, reject});
        bridge.postMessage({type: "infer", id, job});
      });
    }}
  }};
  // A module load failure can happen before the normal "ready" event.
  window.addEventListener("error", event => bridge.postMessage({
    type: "error", message: event.message || "Не удалось открыть файлы движка."
  }), true);
})();
