"use strict";
// Reuse the bundled GigaAM decoder. Dictation has its own overlapping
// windows, separate from the non-overlapping recording transcription.
importScripts("./worker-pcm-v3.js", "./dictation.js", "./giga-gpu.js");

async function preparePhrase() {
  // Только сравнительный замер Dev открывает worker с ?cpu. Панель
  // всегда запрашивает WebGPU, если он доступен в этом процессе.
  const pending = self.location.search === "?cpu" ? Promise.resolve(null) : gigaDevice().catch(() => null);
  await createRuntime();
  const files = [];
  const install = (name, bytes) => {
    Module.FS_createDataFile("/", name, bytes, true, false, true);
    files.push(name);
  };
  // Stream from the same phone. The app has verified these weights already.
  // Never populate the browser model cache or download a missing model.
  async function local(url, size) {
    // The encoder alone is 240 MB. Avoid retaining a second full response
    // in WebKit while ONNX Runtime initializes its session.
    const chunk = 8 * 1024 * 1024;
    if (size > chunk) {
      const bytes = new Uint8Array(size);
      for (let start = 0; start < size; start += chunk) {
        const last = Math.min(size, start + chunk) - 1;
        const part = await fetch(url, {headers: {Range: "bytes=" + start + "-" + last}, mode: "same-origin", cache: "no-store"});
        if (part.status !== 206) throw Error("Не удалось прочитать часть модели");
        bytes.set(new Uint8Array(await part.arrayBuffer()), start);
      }
      return bytes;
    }
    const response = await fetch(url, {mode: "same-origin", cache: "no-store"});
    if (!response.ok) throw Error("Локальная модель недоступна");
    return new Uint8Array(await response.arrayBuffer());
  }
  let gpu = null;
  const encoder = "encoder.int8.onnx";
  async function accelerate(bytes) {
    const context = await pending;
    if (!context) return;
    try {
      const description = await local("./gigaam-weight-only.onnx");
      const graph = gigaGraph(description, bytes);
      // Ошибка выделения памяти под веса приходит асинхронно. Пока
      // устройство не подтвердило загрузку, сохраняем исходник для CPU.
      const {device} = context;
      device.pushErrorScope("validation");
      device.pushErrorScope("out-of-memory");
      const encoder = gigaEncoder(context, graph);
      const memory = await device.popErrorScope();
      const validation = await device.popErrorScope();
      if (memory || validation) throw Error((memory || validation).message);
      gpu = {device, ...encoder};
    } catch (error) {
      context.device.destroy();
      progress("gpu-unavailable");
    }
  }
  for (const [file, size] of model.files) {
    let bytes = await local(new URL(file, model.directory), size);
    if (file === encoder) {
      await accelerate(bytes);
      if (gpu) continue;
    }
    install(file, bytes);
    progress(file);
  }
  const config = {
    featConfig: {sampleRate, featureDim: 64},
    modelConfig: {
      transducer: {encoder: "/encoder.int8.onnx", decoder: "/decoder.onnx", joiner: "/joiner.onnx"},
      tokens: "/tokens.txt", modelType: "nemo_transducer", provider: "cpu", numThreads: 1
    },
    decodingMethod: "greedy_search"
  };
  function open() {
    recognizer = new OfflineRecognizer(config, Module);
    if (!recognizer.handle) throw Error("GigaAM");
  }
  function cpu() {
    open();
    for (const name of files) Module.FS_unlink("/" + name);
    progress("created");
  }
  if (!gpu) {
    cpu();
    return null;
  }

  // Соседние блоки передаются последовательно в один порт. При потере
  // устройства повторяем только текущий блок, сохраняя контекст склейки.
  const channel = new MessageChannel();
  const decode = async samples => {
    if (!gpu) return decodePortable(samples);
    let output;
    try {
      output = await gpu.run(samples);
    } catch (error) {
      // WebKit может отозвать устройство под давлением памяти. Повторяем
      // тот же блок на CPU, сохраняя предыдущие блоки и текущий словарь.
      gpu.device.destroy();
      gpu = null;
      progress("gpu-unavailable");
      const size = model.files.find(([name]) => name === encoder)[1];
      install(encoder, await local(new URL(encoder, model.directory), size));
      cpu();
      return decodePortable(samples);
    }
    // Из GPU забираем только признаки текущего блока. Файл живёт в
    // памяти WASM, без записи на диск. Сами коэффициенты энкодера
    // в эту сессию Sherpa не загружаются.
    Module.FS_createDataFile("/", encoder, gpu.encoded(output), true, false, true);
    try {
      open();
      const result = decodePortable(samples);
      progress("gpu-encoded");
      return result;
    } finally {
      if (recognizer?.handle) recognizer.free();
      Module.FS_unlink("/" + encoder);
    }
  };
  channel.port1.onmessage = async ({data}) => {
    try { channel.port1.postMessage({result: await decode(data.samples)}); }
    catch (error) { channel.port1.postMessage({error: String(error)}); }
  };
  progress("gpu-ready");
  return channel.port2;
}

// Инициализация одна на весь срок жизни worker. При отмене и закрытии
// панели родитель завершает worker вместе с незавершённым чтением весов.
const ready = preparePhrase();
const failed = error => self.postMessage({type: "failed", reason: String(error)});
ready.catch(failed);
self.onmessage = async ({data}) => {
  try {
    const inference = await ready;
    progress("decoding");
    const decode = async samples => {
      const result = inference ? await Audio2TXTPCM.infer(inference, {kind: "speech", samples}) : decodePortable(samples);
      return result;
    };
    const document = await Audio2TXTDictation.transcribe(data.samples, data.samples.length,
      decode, (loaded, total) => progress("Распознаю речь", loaded, total), data.blocks);
    self.postMessage({type: "result", text: document.cues.map(cue => cue.text).join(" ")});
  } catch (error) { failed(error); }
};
