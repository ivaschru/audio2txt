import {isMeeting, splitMeeting} from "./meeting-wav.mjs";
import createFFmpegCore from "./decoder/ffmpeg-core.js";
import {normalize} from "./decoder/portable-normalize.mjs";

// A synchronous disk handle only exists inside a dedicated worker. On older
// WebViews Blob parts are copied instead, as FFmpeg reuses its output buffer.
// In either case both downstream passes see exactly the same bytes.
async function sink(root, name) {
  if (!root || !self.FileSystemFileHandle?.prototype.createSyncAccessHandle) {
    const parts = [];
    return {
      write: bytes => parts.push(bytes.slice()),
      close: () => {},
      get: () => new Blob(parts)
    };
  }
  const file = await root.getFileHandle(name, {create:true});
  const handle = await file.createSyncAccessHandle();
  let position = 0;
  // A killed worker can leave the end of a much longer previous recording.
  handle.truncate(0);
  return {
    write(bytes) {
      const n = handle.write(bytes, {at:position});
      if (n !== bytes.length) throw Error("Не хватает места для обработки записи.");
      position += n;
    },
    close: () => handle.close(),
    get: () => file.getFile()
  };
}

self.onmessage = async ({data}) => {
  try {
    // Для диктовки и исходные байты, и PCM остаются в памяти.
    // Для длинной записи используем временные файлы текущего задания.
    const root = data.memory ? null : await navigator.storage?.getDirectory?.();
    const response = await fetch(data.url, {cache:"no-store"});
    if (!response.ok) throw Error("Не удалось открыть запись.");
    const total = Number(response.headers.get("content-length"));
    const source = await sink(root, "source");
    let size = 0, last = -1;
    const reader = response.body.getReader();
    try {
      for (;;) {
        const {done, value} = await reader.read();
        if (done) break;
        source.write(value);
        size += value.length;
        const percent = Math.floor(size * 100 / total);
        if (percent !== last) self.postMessage({type:"progress",loaded:size,total});
        last = percent;
      }
    } finally {
      source.close();
      reader.releaseLock();
    }
    if (total && total !== size) throw Error("Не удалось прочитать запись целиком.");
    const input = await source.get();
    if (data.split && await isMeeting(input)) {
      const outputs = [];
      try {
        for (const name of ["microphone", "system"]) outputs.push(await sink(root, name));
        await splitMeeting(input, ...outputs.map(out => out.write));
      } finally {
        for (const out of outputs) out.close();
      }
      const tracks = await Promise.all(outputs.map(async out => ({pcm: await out.get(), offset: 0})));
      self.postMessage({type:"result", tracks});
      return;
    }
    const core = await createFFmpegCore();
    const output = await sink(root, "pcm");
    try {
      normalize(core, input, bytes => output.write(bytes));
    } catch (e) {
      if (String(e).includes("Normalization exit")) throw Error("Не удалось прочитать звуковую дорожку файла.");
      throw e;
    } finally {
      output.close();
    }
    const pcm = await output.get();
    if (!pcm.size) throw Error("В записи нет звука.");
    if (pcm.size > 21600 * 32000) throw Error("Запись длится больше 6 часов.");
    self.postMessage({type:"result",pcm});
  } catch (e) {
    self.postMessage({type:"error",message:e.message || String(e)});
  }
};
