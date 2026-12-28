// Порядок источников в API всегда «микрофон, система». Только нативный
// рекордер знает смещения часов. Импортированный WAV уже синхронизирован.
// Каждый вызов prepare завершается до следующего: входной файл и память
// FFmpeg можно переиспользовать, готовые PCM хранятся под разными именами.
export async function prepareRecording(prepare, offsets) {
  if (offsets) {
    try {
      const tracks = [];
      for (const [i, name] of ["microphone", "system"].entries()) {
        const {pcm} = await prepare(name, name);
        tracks.push({pcm, offset: offsets[i]});
      }
      return {tracks};
    } catch (e) {
      // Для старой или повреждённой пары остаётся обычный файл просмотра.
      // Ошибки моделей и отмену здесь не обрабатываем.
      if (!e.message.startsWith("Normalization exit") && e.name !== "TrackReadError") throw e;
    }
  }
  return prepare("recording", "pcm", true);
}

export async function recognizeMeeting(tracks, speakers, recognize, once, progress) {
  // На телефоне два одновременных комплекта моделей не помещаются в память.
  // Перед вторым проходом завершаем все воркеры первого. Пустая дорожка
  // допустима: например, собеседник всю встречу слушал.
  const parts = [];
  for (const [i, track] of tracks.entries()) {
    const prefix = i ? "Системный звук" : "Микрофон";
    const report = (label, percent) => progress(prefix + " · " + label, 6 + i * 44 + Math.floor(.44 * percent));
    parts.push({...track, ...await recognize(track.pcm, report)});
  }
  if (parts.every(p => !p.document.cues.length)) throw Error("В записи не обнаружена речь.");
  progress("Подавление эха", 94);
  const {document} = await once("meeting-worker.mjs",
    {microphone: parts[0], system: parts[1], speakers},
    m => progress("Подавление эха", 94 + Math.floor(5 * m.loaded / m.total)));
  return document;
}
