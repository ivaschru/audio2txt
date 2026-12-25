"use strict";
const button = document.querySelector("#speak");
const label = document.querySelector("#label");
const notify = (type, text = "") => window.webkit.messageHandlers.phrase.postMessage({type, text});
let current, worker;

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
    job.detector?.terminate();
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
  function failed(reason) {
    if (worker !== instance) return;
    if (current) {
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
      // Не запускаем вторую фразу до ответа расширения на первую.
      notify("result", data.text).finally(() => {
        if (worker !== instance) return;
        button.disabled = false;
        label.textContent = "Диктовать";
      });
    }
  };
}
// Модель общая для всех фраз. Снимок замен остаётся в расширении
// клавиатуры, в worker передаются только границы блоков и звук.
function prepare(job) {
  if (job === current) preload();
}
async function decode(job, blob) {
  if (job !== current) return;
  try {
    // Decode the in-memory fragment directly at GigaAM's 16 kHz. No audio
    // file, upload, playback or live microphone is needed at this point.
    const context = new OfflineAudioContext(1, 1, 16000);
    const pcm = await context.decodeAudioData(await blob.arrayBuffer());
    if (job !== current) return;
    // decodeAudioData меняет частоту, но оставляет каналы исходного
    // файла. На гарнитуре голос может приходить только справа.
    const samples = pcm.getChannelData(0).slice();
    for (let channel = 1; channel < pcm.numberOfChannels; channel++) {
      const source = pcm.getChannelData(channel);
      for (let i = 0; i < samples.length; i++) samples[i] += source[i];
    }
    if (pcm.numberOfChannels > 1) {
      for (let i = 0; i < samples.length; i++) samples[i] /= pcm.numberOfChannels;
    }
    // The panel has no native speech detector. Transfer ownership of the
    // samples to the same Silero worker as Android, then to the warm ASR.
    // Cancelling the job releases both workers without a late insertion.
    const detector = job.detector = new Worker("/audio/local-assets/silero.js", {type: "module"});
    detector.onerror = error => fail(job, "failed", error.message);
    detector.onmessage = ({data}) => {
      detector.terminate();
      job.detector = null;
      if (job !== current) return;
      if (data.type === "error") return fail(job, "failed", data.message);
      worker.postMessage({samples: data.samples, blocks: data.blocks}, [data.samples.buffer]);
    };
    detector.postMessage({pcm: samples}, [samples.buffer]);
  } catch (error) { fail(job, "failed", String(error)); }
}

function cancel() {
  // Поздний ответ getUserMedia или worker увидит, что его фраза отозвана.
  reset();
  notify("idle");
}

function finish(job) {
  // Если микрофон ещё не подключился, звука для вставки нет. Не оставляем
  // запрос активным после того, как пользователь уже отпустил кнопку.
  if (!job.recorder) { cancel(); return; }
  button.disabled = true;
  button.className = "";
  label.textContent = "Распознаём…";
  try {
    job.recorder.stop();
    release(job);
    notify("decoding");
  } catch (error) { fail(job, "failed", String(error)); }
}

async function start(press) {
  const job = current = {press};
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
    recorder.onstop = async () => {
      // При быстром отпускании останавливаем микрофон сразу. Распознавать
      // собранный звук можно только после получения словаря из приложения.
      await job.ready;
      if (current === job) decode(job, new Blob(chunks, {type: recorder.mimeType}));
    };
    recorder.onerror = () => fail(job, "interrupted");
    const track = stream.getAudioTracks()[0];
    // При системном отключении MediaRecorder может продолжать выдавать
    // блоки тишины. Прерванную фразу не отправляем на вставку.
    track.onmute = track.onended = () => {
      if (job.stream === stream) fail(job, "interrupted");
    };
    if (track.muted || track.readyState === "ended") return fail(job, "interrupted");
    recorder.start();
    label.textContent = "Вставить текст";
    button.className = "active";
    // Read the snapshot only after permission. Do not expose the original
    // input field, account or spelling rules to the web content process.
    job.ready = notify("listening").then(() => prepare(job))
      .catch(error => fail(job, "failed", String(error)));
  } catch (error) {
    fail(job, error.name === "NotAllowedError" ? "denied" : "unavailable");
  }
}

// Длительность определяет действие при отпускании, а не момент запуска
// микрофона. Поэтому начало слова не теряется в ожидании длинного нажатия.
const holdMs = 400;
const swipeDistance = 64;
button.addEventListener("touchstart", event => {
  if (button.disabled) return;
  // Повторный тап «Вставить текст» обрабатывает обычный click. Во время
  // удержания второй палец не должен закончить или перезапустить фразу.
  if (current && !current.press) return;
  event.preventDefault();
  if (current) return;
  const touch = event.changedTouches[0];
  start({id: touch.identifier, x: touch.clientX, time: event.timeStamp});
}, {passive: false});

function trackPress(event) {
  const job = current;
  const press = job?.press;
  if (!press) return;
  const touch = Array.from(event.changedTouches).find(t => t.identifier === press.id);
  if (!touch) return;
  if (event.type === "touchcancel" || Math.abs(touch.clientX - press.x) >= swipeDistance) {
    cancel();
  } else if (event.type === "touchend") {
    job.press = null;
    if (event.timeStamp - press.time >= holdMs) finish(job);
  }
}
for (const type of ["touchmove", "touchend", "touchcancel"]) {
  button.addEventListener(type, trackPress);
}

// Для первого касания preventDefault исключает синтетический click.
// Активация через VoiceOver и указатель сохраняет режим двух нажатий.
button.onclick = () => {
  if (!current) start();
  else if (!current.press) finish(current);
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
