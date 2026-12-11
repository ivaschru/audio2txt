"use strict";

globalThis.Audio2TXTModelCache = (() => {
  const partSize = 8 * 1024 * 1024;
  const cacheName = "audio2txt-local-model";
  const megabytes = new Intl.NumberFormat("ru-RU", {maximumFractionDigits: 1});
  // The form and both workers must inspect the same versioned URLs and
  // lengths, so a new model release never looks ready due to older weights.
  const models = {
    gigaam: {
      label: "GigaAM",
      directory: new URL("/audio/local-assets/model/f19f6cc/", self.location),
      legacyDirectory: new URL("/test/model/f19f6cc/", self.location),
      files: [
        ["encoder.int8.onnx", 240177640],
        ["decoder.onnx", 4600192],
        ["joiner.onnx", 2712926],
        ["tokens.txt", 9982],
      ],
    },
    nemotron: {
      label: "Nemotron",
      directory: new URL("/audio/local-assets/model/nemotron-353b6f8/", self.location),
      files: [
        ["config.json", 1623],
        ["processor_config.json", 623],
        ["model_quantized.onnx", 364375],
        ["model_quantized.onnx_data", 120479872],
      ],
    },
  };

  function fileUrls(file, directory, legacyDirectory) {
    return [new URL(file, directory).href, legacyDirectory && new URL(file, legacyDirectory).href];
  }

  function partSuffix(start) {
    return "?part=" + start;
  }

  async function missingBytes() {
    // Enumerate only request keys. Reading cached responses here would
    // load hundreds of megabytes just to show a hint on the upload form.
    const cache = await self.caches.open(cacheName);
    const keys = new Set((await cache.keys()).map((request) => request.url));
    const remaining = {};
    for (const [name, {directory, legacyDirectory, files}] of Object.entries(models)) {
      let missing = 0;
      for (const [file, size] of files) {
        const urls = fileUrls(file, directory, legacyDirectory).filter(Boolean);
        // The retired /test/ page could store whole files or individual parts.
        if (urls.some((url) => keys.has(url))) continue;
        if (size <= partSize) {
          missing += size;
          continue;
        }
        for (let start = 0; start < size; start += partSize) {
          if (!urls.some((url) => keys.has(url + partSuffix(start)))) {
            missing += Math.min(size - start, partSize);
          }
        }
      }
      remaining[name] = missing;
    }
    return remaining;
  }

  async function readPart(response, size, report) {
    // Read into one bounded buffer and report actual bytes while the current
    // range is in flight. Only a complete, validated range can enter the cache.
    const bytes = new Uint8Array(size);
    const reader = response.body.getReader();
    let received = 0;
    let lastUpdate = performance.now();
    try {
      for (;;) {
        const {done, value} = await reader.read();
        if (done) break;
        bytes.set(value, received);
        received += value.byteLength;
        const now = performance.now();
        if (received < size && now - lastUpdate >= 200) {
          report(received);
          lastUpdate = now;
        }
      }
      if (received !== size) throw new Error("Получен неполный файл");
      return bytes;
    } catch (failure) {
      await reader.cancel().catch(() => {});
      throw failure;
    } finally {
      reader.releaseLock();
    }
  }

  async function fetchPart(url, start, end, size, report) {
    const range = size > partSize ? `bytes=${start}-${end - 1}` : null;
    // A mobile connection can break mid-model. Retry the affected range
    // and keep completed parts so the next attempt can resume.
    for (let attempt = 0; ; attempt++) {
      // A retry starts at the last complete range. Failed bytes do not
      // count toward the total since the browser cannot reuse them.
      report(0);
      try {
        const response = await fetch(url, {
          headers: range ? {Range: range} : {}, cache: "no-store",
        });
        if (!response.ok || (range && response.headers.get("Content-Range") !==
            `bytes ${start}-${end - 1}/${size}`)) {
          await response.body?.cancel();
          throw new Error("Получен неверный диапазон");
        }
        return await readPart(response, end - start, report);
      } catch {
        if (attempt === 2) throw new Error("Загрузка модели прервалась. Нажмите «Повторить», чтобы продолжить.");
        await new Promise((resolve) => setTimeout(resolve, (attempt + 1) * 500));
      }
    }
  }

  async function load({directory, files, label, progress, legacyDirectory, store}) {
    const cache = await self.caches?.open(cacheName).catch(() => undefined);
    const total = files.reduce((sum, [, size]) => sum + size, 0);
    const match = (key) => cache?.match(key).catch(() => undefined);
    let offset = 0;
    const totalMb = megabytes.format(total / 1e6);

    function reportDownload(loaded) {
      const percent = Math.floor(loaded * 100 / total);
      const downloadedMb = megabytes.format(loaded / 1e6);
      progress(`Скачиваю ${label} · ${percent}% · ${downloadedMb} из ${totalMb} МБ`, loaded, total);
    }

    for (const [file, size] of files) {
      const [url, legacy] = fileUrls(file, directory, legacyDirectory);
      // Builds before range caching may have the whole file under its URL.
      const saved = await match(url) || (legacy && await match(legacy));
      const whole = saved && await saved.arrayBuffer();
      if (whole?.byteLength === size) {
        offset += size;
        progress(`Читаю ${label} из кэша`, offset, total);
        store(file, new Uint8Array(whole));
        continue;
      }

      const bytes = new Uint8Array(size);
      for (let start = 0; start < size; start += partSize) {
        const end = Math.min(start + partSize, size);
        const suffix = partSuffix(start);
        const key = size > partSize ? url + suffix : url;
        const cached = size > partSize && (await match(key) || (legacy && await match(legacy + suffix)));
        let chunk = cached && await cached.arrayBuffer();
        const fromCache = chunk?.byteLength === end - start;
        if (!fromCache) {
          chunk = await fetchPart(url, start, end, size,
            (received) => reportDownload(offset + start + received));
          // Cache Storage does not accept a 206 response. Store the bytes
          // as a complete response under a versioned per-part key.
          if (cache) await cache.put(key, new Response(chunk)).catch(() => {});
        }
        bytes.set(new Uint8Array(chunk), start);
        if (fromCache) {
          progress(`Читаю ${label} из кэша`, offset + end, total);
        } else {
          reportDownload(offset + end);
        }
      }
      store(file, bytes);
      offset += size;
    }
  }

  return {load, missingBytes, models};
})();
