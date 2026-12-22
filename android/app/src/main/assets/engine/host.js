"use strict";
// One isolated WebView per job. It never has the account, library or UI
// bridge. Only the single local recording and the checked model files exist.
const assets = "/audio/local-assets/";
const send = value => AndroidEngine.postMessage(JSON.stringify(value));
let last = -1;
function progress(label, part) {
  const percent = Math.floor(part);
  if (percent <= last) return;
  last = percent;
  send({type:"progress", label, percent});
}
const ratio = m => m.total ? Math.min(1, m.loaded / m.total) : 0;

function request(worker, data, report = () => {}, transfer = []) {
  return new Promise((resolve, reject) => {
    worker.onerror = event => reject(Error(event.message || "Не удалось запустить локальный модуль."));
    worker.onmessage = ({data:m}) => {
      if (m.type === "progress") report(m);
      if (m.type === "result") resolve(m);
      if (m.type === "error") reject(Error(m.message));
    };
    worker.postMessage(data, transfer);
  });
}

// При отмене сначала освобождаем синхронные файловые дескрипторы
// воркеров. Следующий запуск получает другой локальный порт и уже
// не сможет убрать файлы этого WebView.
const workers = new Set();
async function once(name, data, report, transfer) {
  const worker = new Worker(assets + name, {type:"module"});
  workers.add(worker);
  try { return await request(worker, data, report, transfer); }
  finally { worker.terminate(); workers.delete(worker); }
}

function encodeSpeech(samples) {
  const bytes = new Uint8Array(samples.buffer, samples.byteOffset, samples.byteLength);
  if (bytes.toBase64) return bytes.toBase64();
  let binary = "";
  for (let i = 0; i < bytes.length; i += 8192) {
    binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
  }
  return btoa(binary);
}

// Первичный проход и каждая дорожка после разделения наложений должны
// обращаться к одному декодеру с теми же подсказками. Сами интервалы
// и таймкоды отдельных слов по-прежнему вычисляет общий worker.
async function speech(asr, input, useNativeSpeech, report, transfer = []) {
  if (!useNativeSpeech) return request(asr, input, report, transfer);
  const {port1,port2} = new MessageChannel();
  port1.onmessage = ({data}) => {
    try {
      // The private Java bridge sees only the samples of the current
      // block. Settings and paths never enter the page or the worker.
      port1.postMessage(JSON.parse(AndroidEngine.recognizeSpeech(encodeSpeech(data.samples))));
    } catch (error) {
      port1.postMessage({error:String(error)});
    }
  };
  try { return await request(asr, {...input,inference:port2}, report, [port2,...transfer]); }
  finally { port1.close(); }
}

async function recognize(pcm, speakers, useNativeSpeech, dictation) {
  // Avoid overlapping the large WASM initializations on low-memory phones.
  // Nemotron reads the full PCM and releases its heap before GigaAM starts.
  let activity;
  if (speakers) {
    progress("Разметка говорящих", 9);
    activity = await once("diarizer/worker-pcm-v3.js", {pcm,turnsOnly:true},
      m => progress("Разметка говорящих", 9 + (m.label === "Размечаю говорящих" ? 5 + 17 * ratio(m) : 5 * ratio(m))));
  }
  const start = speakers ? 31 : 9;
  const span = speakers ? 49 : 90;
  progress("Распознавание речи", start);
  // Only dictation has a Silero plan. Recordings keep the original
  // segmentation even with speakers disabled or a dictionary enabled.
  const asr = new Worker(assets + (dictation ? "dictation-worker.js" : "worker-pcm-v3.js"));
  const input = dictation ? {pcm, ...dictation} : {pcm,diarize:speakers};
  workers.add(asr);
  try {
    const draft = await speech(asr, input, useNativeSpeech, m => {
      const part = m.label === "Распознаю речь" ? .15 + .85 * ratio(m) : .15 * ratio(m);
      progress("Распознавание речи", start + span * part);
    });
    if (!draft.document.cues.length) throw Error("В записи не обнаружена речь.");
    if (!speakers) return draft.document;

    // Retain the initialized recognizer. Assembly asks it to decode only
    // real overlaps, in the order decided by the common contract worker.
    const {port1,port2} = new MessageChannel();
    port1.onmessage = async ({data:samples}) => {
      try {
        const {words} = await speech(asr, {samples,diarize:true,returnSamples:false},
          useNativeSpeech, undefined, [samples.buffer]);
        port1.postMessage({words});
      } catch (e) {
        port1.postMessage({error:e.message});
      }
    };
    try {
      const result = await once("diarizer/worker-pcm-v3.js", {
        type:"separate-overlaps", pcm, words:draft.words, turns:activity.turns, asrPort:port2
      }, m => {
        if (m.label === "Разделяю наложения голосов") progress(m.label, 80 + 19 * ratio(m));
      }, [port2]);
      return result.document;
    } finally { port1.close(); }
  } finally { asr.terminate(); workers.delete(asr); }
}

window.runAudio2TXT = async (speakers, dictation, useNativeSpeech = false, caseHints = "") => {
  let response;
  try {
    progress("Подготовка аудио", 1);
    const {pcm} = await once("prepare.js",{url:new URL("recording",location.href).href,memory:dictation},
      m => progress("Подготовка аудио", 1 + 6 * ratio(m)));
    let plan;
    if (dictation) {
      progress("Проверка речи", 8);
      const {blocks} = await once("silero.js", {pcm});
      if (!blocks.some(block => block.speech)) throw Error("Речь не обнаружена. Попробуйте продиктовать ещё раз.");
      plan = {blocks, caseHints};
    }
    const document = await recognize(pcm, speakers && !dictation, useNativeSpeech, plan);
    document.duration_ms = Math.round(pcm.size / 32);
    response = {type:"result", document};
  } catch (e) {
    response = {type:"error",message:e.message || String(e)};
  } finally {
    if (!dictation) await window.clearPCM();
  }
  send(response);
};

// Тот же FFmpeg выбирает 0:a:0 с -vn. Возвращаем только PCM, без исходного
// контейнера и его метаданных. Мост WebView принимает строки, поэтому читаем
// Blob частями и дожидаемся записи каждого блока в приватный кэш приложения.
window.extractAudio = async () => {
  let response;
  try {
    const {pcm} = await once("prepare.js",{url:new URL("recording",location.href).href},
      m => progress("Извлечение звука", 50 * ratio(m)));
    const blockSize = 192 * 1024;
    for (let offset = 0; offset < pcm.size; offset += blockSize) {
      const part = pcm.slice(offset, offset + blockSize);
      const url = await new Promise((resolve, reject) => {
        const reader = new FileReader();
        reader.onload = () => resolve(reader.result);
        reader.onerror = () => reject(reader.error);
        reader.readAsDataURL(part);
      });
      send({type:"pcm",chunk:url.slice(url.indexOf(",")+1)});
      progress("Извлечение звука", 50 + 50 * (offset + part.size) / pcm.size);
    }
    response = {type:"result"};
  } catch (e) {
    response = {type:"error",message:e.message || String(e)};
  } finally {
    await window.clearPCM();
  }
  send(response);
};

window.clearPCM = async () => {
  const root = await navigator.storage?.getDirectory?.().catch(() => undefined);
  if (!root) return;
  await Promise.all(["source","pcm"].map(async name => {
    try { await root.removeEntry(name); }
    catch (error) {
      // terminate() может вернуться до снятия блокировки SyncAccessHandle.
      if (error.name === "NoModificationAllowedError") {
        await new Promise(resolve => setTimeout(resolve, 50));
        await root.removeEntry(name).catch(() => {});
      }
    }
  }));
};
window.cancelAudio = async () => {
  for (const worker of workers) worker.terminate();
  workers.clear();
  try { await window.clearPCM(); }
  finally { AndroidEngine.cleaned(); }
};
send({type:"ready"});
