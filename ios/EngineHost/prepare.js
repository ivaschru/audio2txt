import {isMeeting, splitMeeting} from "./meeting-wav.mjs";
import createFFmpegCore from "./decoder/ffmpeg-core.js";
import {normalize} from "./decoder/portable-normalize.mjs";

class TrackReadError extends Error {
  constructor(message) { super(message); this.name = "TrackReadError"; }
}

// Keep the input and normalized PCM on disk. A Blob refers to that file while
// the common workers read just a window. Even large imports avoid a full
// WebKit process-sized allocation.
self.onmessage = async ({data}) => {
  try {
    const root = await navigator.storage.getDirectory();
    const source = await root.getFileHandle("source", {create: true});
    const response = await fetch(data.url);
    if (!response.ok) throw new TrackReadError("Не удалось открыть локальную запись.");
    const total = Number(response.headers.get("content-length"));
    const input = await source.createSyncAccessHandle();
    input.truncate(0);
    const reader = response.body.getReader();
    let size = 0;
    try {
      for (;;) {
        const {done, value} = await reader.read();
        if (done) break;
        const written = input.write(value, {at: size});
        if (written !== value.length) throw new Error("Не удалось подготовить запись.");
        size += written;
        self.postMessage({type: "progress", loaded: size, total});
      }
    } finally {
      input.close();
      reader.releaseLock();
    }
    if (size !== total) throw new TrackReadError("Локальная запись прочитана не целиком.");
    const file = await source.getFile();
    if (data.split && await isMeeting(file)) {
      const entries = [], handles = [];
      try {
        for (const name of ["microphone", "system"]) {
          const entry = await root.getFileHandle(name, {create: true});
          entries.push(entry);
          const handle = await entry.createSyncAccessHandle();
          handles.push(handle);
          handle.truncate(0);
        }
        const writer = handle => bytes => {
          if (handle.write(bytes) !== bytes.length) throw Error("Не удалось сохранить дорожку встречи.");
        };
        await splitMeeting(file, ...handles.map(writer));
      } finally {
        for (const handle of handles) handle.close();
      }
      const tracks = await Promise.all(entries.map(async entry => ({pcm: await entry.getFile(), offset: 0})));
      self.postMessage({type: "result", tracks});
      return;
    }
    const core = await createFFmpegCore();
    const entry = await root.getFileHandle(data.output || "pcm", {create: true});
    const output = await entry.createSyncAccessHandle();
    let position = 0;
    try {
      output.truncate(0);
      normalize(core, file, bytes => {
        const written = output.write(bytes, {at: position});
        if (written !== bytes.length) throw new Error("Не удалось сохранить аудиодорожку.");
        position += written;
      });
      output.flush();
    } finally {
      output.close();
    }
    await root.removeEntry("source");
    if (!position) throw new TrackReadError("В записи нет звука.");
    if (position / 2 > 6 * 3600 * 16000) throw new Error("Запись длится больше 6 часов.");
    self.postMessage({type: "result", pcm: await entry.getFile()});
  } catch (error) {
    // Происхождение ошибки передаём структурно, локализация текста
    // не должна влиять на возможность повторить чтение из смеси.
    self.postMessage({type: "error", message: error.message, sourceFailure: error.name === "TrackReadError"});
  }
};
