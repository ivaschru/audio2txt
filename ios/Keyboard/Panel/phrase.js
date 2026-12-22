"use strict";
// Reuse the bundled GigaAM decoder. Dictation has its own overlapping
// windows, separate from the non-overlapping recording transcription.
importScripts("./worker-pcm-v3.js", "./dictation.js", "./giga-gpu.js");

// The native BPE loader creates threads unavailable to the single-thread
// WebAssembly build. Merge the same vocabulary pairs in score order here.
// Represent each model ID by one private-use character for Sherpa's
// single-character tokenizer. Only the in-memory string table changes.
// The acoustic model, blank ID, beam search and contextual bias stay intact.
let restore = token => token;
let caseHints = "";
function encodeHints(vocab, tokens, hints) {
  const scores = new Map(vocab.trim().split("\n").map(line => {
    const [word, score] = line.split("\t");
    return [word, Number(score)];
  }));
  const symbols = new Map(), pieces = new Map();
  const table = tokens.trim().split("\n").map(line => {
    const [word, id] = line.split(" ");
    if (word === "<unk>" || word === "<blk>") return line;
    const code = String.fromCharCode(0xe000 + Number(id));
    symbols.set(word, code);
    pieces.set(code, word);
    return code + " " + id;
  });
  function tokenize(word) {
    const parts = Array.from("▁" + word);
    for (;;) {
      let best = -Infinity, index = -1;
      for (let i = 0; i + 1 < parts.length; i++) {
        const score = scores.get(parts[i] + parts[i + 1]);
        if (score > best) { best = score; index = i; }
      }
      if (index < 0) return parts;
      parts.splice(index, 2, parts[index] + parts[index + 1]);
    }
  }
  const lines = [];
  for (const line of hints.split("\n")) {
    const phrase = line.split(" ").flatMap(tokenize).map(part => symbols.get(part));
    // GigaAM cannot bias a word containing a character outside its alphabet.
    // Other lines remain valid, as do the user's exact spelling rules.
    if (phrase.every(Boolean)) lines.push(phrase.join(""));
  }
  restore = text => Array.from(text, c => pieces.get(c) ?? c).join("").replaceAll("▁", " ");
  return {tokens: table.join("\n") + "\n", hints: lines.join("\n")};
}

// Подсказки передаём только после явного запуска микрофона. Если
// пользователь заговорил до окончания чтения файлов, обещание уже
// выполнено к моменту обработки последнего файла tokens.txt.
let provideHints;
const requestedHints = new Promise(resolve => { provideHints = resolve; });
async function preparePhrase() {
  let hints;
  // Компилируем шейдеры параллельно с чтением файлов. Микрофон
  // и подсказки пользователя для подготовки GPU не нужны.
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
    if (file === "tokens.txt") hints = await requestedHints;
    if (file === "tokens.txt" && hints) {
      const decoder = new TextDecoder();
      const encoded = encodeHints(decoder.decode(await local("./bpe.vocab")), decoder.decode(bytes), hints);
      hints = encoded.hints;
      bytes = new TextEncoder().encode(encoded.tokens);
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
  // Same BPE vocabulary and context score as SpeechHints.hpp. Hints exist
  // in the worker's memory only. Swift applies spelling after all chunks.
  if (hints) {
    install("hints.txt", new TextEncoder().encode(hints + "\n"));
    Object.assign(config.modelConfig, {modelingUnit: "cjkchar"});
    Object.assign(config, {hotwordsFile: "/hints.txt", hotwordsScore: 1.5, decodingMethod: "modified_beam_search"});
  }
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
  if ("hints" in data) {
    caseHints = data.caseHints ?? data.hints;
    provideHints(data.hints);
    return;
  }
  try {
    const inference = await ready;
    progress("decoding");
    const decode = async samples => {
      const result = inference ? await Audio2TXTPCM.infer(inference, {kind: "speech", samples}) : decodePortable(samples);
      // A BPE hint replaces model pieces with private-use characters. Undo
      // that mapping on both text and tokens BEFORE aligning the streams.
      // Leading spaces in tokens delimit words and must not be trimmed.
      return {...result, text: restore(result.text).trim(), tokens: result.tokens?.map(restore)};
    };
    const document = await Audio2TXTDictation.transcribe(data.samples, data.samples.length, caseHints,
      decode, (loaded, total) => progress("Распознаю речь", loaded, total), data.blocks);
    self.postMessage({type: "result", text: document.cues.map(cue => cue.text).join(" ")});
  } catch (error) { failed(error); }
};
