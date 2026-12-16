"use strict";
// The bundled Audio2TXT worker owns PCM chunking, pause boundaries and
// GigaAM decoding. Keep that code unchanged for ordinary transcriptions.
importScripts("./worker-pcm-v3.js");

// The native BPE loader creates threads unavailable to the single-thread
// WebAssembly build. Merge the same vocabulary pairs in score order here.
// Represent each model ID by one private-use character for Sherpa's
// single-character tokenizer. Only the in-memory string table changes.
// The acoustic model, blank ID, beam search and contextual bias stay intact.
let restore = text => text;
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
  restore = text => Array.from(text, c => pieces.get(c) ?? c).join("").replaceAll("▁", " ").trim();
  return {tokens: table.join("\n") + "\n", hints: lines.join("\n")};
}

// Подсказки передаём только после явного запуска микрофона. Если
// пользователь заговорил до окончания чтения файлов, обещание уже
// выполнено к моменту обработки последнего файла tokens.txt.
let provideHints;
const requestedHints = new Promise(resolve => { provideHints = resolve; });
async function preparePhrase() {
  let hints;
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
  for (const [file, size] of model.files) {
    let bytes = await local(new URL(file, model.directory), size);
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
  recognizer = new OfflineRecognizer(config, Module);
  progress("created");
  for (const name of files) Module.FS_unlink("/" + name);
  if (!recognizer.handle) throw Error("GigaAM");
}

// Инициализация одна на весь срок жизни worker. При отмене и закрытии
// панели родитель завершает worker вместе с незавершённым чтением весов.
const ready = preparePhrase();
const failed = error => self.postMessage({type: "failed", reason: String(error)});
ready.catch(failed);
self.onmessage = async ({data}) => {
  if ("hints" in data) {
    provideHints(data.hints);
    return;
  }
  try {
    await ready;
    progress("decoding");
    const {document} = await transcribe(data.samples, data.samples.length, false);
    self.postMessage({type: "result", text: document.cues.map(cue => restore(cue.text)).join(" ").trim()});
  } catch (error) { failed(error); }
};
