"use strict";
const button = document.querySelector("#speak");
const label = document.querySelector("#label");
const notify = (type, text = "") => window.webkit.messageHandlers.phrase.postMessage({type, text});
let current, worker, loadedHints;

// Keep one local GigaAM worker while the same panel is visible. Cancelling
// an active decode terminates the worker, so it cannot answer a later tap.
function release(job) {
  job.stream?.getTracks().forEach(track => track.stop());
  job.stream = null;
}
function reset() {
  const job = current;
  current = null;
  if (job) {
    release(job);
    if (job.recorder?.state === "recording") job.recorder.stop();
  }
  worker?.terminate();
  worker = null;
  button.disabled = false;
  button.className = "";
  label.textContent = "Диктовать";
}
function fail(job, type, detail = "") {
  if (current !== job) return;
  reset();
  // Следующий запуск остаётся обычным нажатием пользователя на этой странице.
  label.textContent = "Повторить";
  notify(type, detail);
}
// Начинаем читать веса при появлении панели. Для этого не нужны
// микрофон, текст редактора или персональные слова. До первого нажатия
// сбой подготовки не мешает удалять символы и повторить попытку.
function preload() {
  if (worker || document.hidden) return;
  const instance = new Worker("/audio/local-assets/phrase.js");
  worker = instance;
  loadedHints = undefined;
  function failed(reason) {
    if (worker !== instance) return;
    if (loadedHints !== undefined && current) {
      fail(current, "failed", reason);
    } else {
      instance.terminate();
      worker = null;
    }
  }
  instance.onerror = event => failed(event.message + " " + event.lineno);
  instance.onmessage = ({data}) => {
    if (worker !== instance) return;
    if (data.type === "failed") failed(data.reason);
    if (data.type === "result" && current) {
      current = null;
      button.disabled = false;
      label.textContent = "Диктовать";
      notify("result", data.text);
    }
  };
}
function prepare(job, hints) {
  if (job !== current) return;
  if (worker && loadedHints === hints) return;
  // После инициализации словарь зашит в распознаватель. Если он
  // изменился, старый worker больше не подходит для следующей фразы.
  if (worker && loadedHints !== undefined) {
    worker.terminate();
    worker = null;
  }
  preload();
  loadedHints = hints;
  worker.postMessage({hints});
}
async function decode(job, blob) {
  if (job !== current) return;
  try {
    // Decode the in-memory fragment directly at GigaAM's 16 kHz. No audio
    // file, upload, playback or live microphone is needed at this point.
    const context = new OfflineAudioContext(1, 1, 16000);
    const pcm = await context.decodeAudioData(await blob.arrayBuffer());
    if (job !== current) return;
    const samples = pcm.getChannelData(0).slice();
    worker.postMessage({samples}, [samples.buffer]);
  } catch (error) { fail(job, "failed", String(error)); }
}

button.onclick = async () => {
  if (current) {
    const job = current;
    button.disabled = true;
    button.className = "";
    label.textContent = "Распознаём…";
    try {
      job.recorder.stop();
      release(job);
      notify("decoding");
    } catch (error) { fail(job, "failed", String(error)); }
    return;
  }
  const job = current = {};
  button.disabled = true;
  label.textContent = "Подключаем…";
  // С появлением запроса на микрофон справа уже нужна отмена. Не ждём
  // ответа от Swift, чтобы не потерять жест пользователя до getUserMedia.
  notify("starting");
  // Ask only on a real press in the visible panel. A delayed permission
  // response must not restart a cancelled or dismissed recording.
  try {
    const stream = await navigator.mediaDevices.getUserMedia({audio: true});
    job.stream = stream;
    if (job !== current || document.hidden) { release(job); return; }
    const recorder = job.recorder = new MediaRecorder(stream);
    const chunks = [];
    recorder.ondataavailable = e => chunks.push(e.data);
    recorder.onstop = () => decode(job, new Blob(chunks, {type: recorder.mimeType}));
    recorder.onerror = () => fail(job, "interrupted");
    stream.getAudioTracks()[0].onended = () => fail(job, "interrupted");
    recorder.start();
    label.textContent = "Вставить текст";
    button.className = "active";
    // Read the snapshot only after permission. Do not expose the original
    // input field, account or spelling rules to the web content process.
    const hints = await notify("listening");
    if (job !== current) return;
    prepare(job, hints);
    button.disabled = false;
  } catch (error) {
    fail(job, error.name === "NotAllowedError" ? "denied" : "unavailable");
  }
};
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) { preload(); return; }
  const interrupted = Boolean(current);
  reset();
  // При кратком перекрытии клавиатуры iOS может сохранить тот же контроллер.
  // После сброса незавершённой фразы крестик больше нечего отменять.
  if (interrupted) notify("idle");
});
window.addEventListener("pagehide", reset);
notify("ready");
preload();
