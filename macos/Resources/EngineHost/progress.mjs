// Время в секундах. Стартовые оценки получены на короткой записи и двух
// двухминутных примерах с одним и двумя голосами на Apple Silicon. На этом
// Mac их постепенно заменят замеры того же режима локального движка.
const startup = {speech: 0.9, voices: 0.1};

function median(values) {
  values.sort((a, b) => a - b);
  const middle = Math.floor(values.length / 2);
  return values.length % 2 ? values[middle] : (values[middle - 1] + values[middle]) / 2;
}

export class LocalProgress {
  constructor(speakers, history, report, now = () => performance.now() / 1000) {
    this.speakers = speakers;
    this.report = report;
    this.now = now;
    this.start = now();
    this.percent = 0;
    this.sample = {};
    // Как на сервере, два исходных значения смягчают влияние первого
    // замера, например если одновременно обрабатывались несколько файлов.
    const rate = (key, initial) => median([initial, initial, ...(history[key] ?? [])]);
    this.speechRate = rate("speech", speakers ? 0.034 : 0.055);
    this.voicesRate = speakers ? rate("voices", 0.023) : 0;
    // Заранее неизвестно, сколько раз собеседники перебьют друг друга.
    // Записи без пересечений не должны обнулять резерв для этого прохода.
    const overlaps = history.overlap ?? [];
    this.overlapRate = speakers ? (overlaps.length ? median(overlaps) : 0.026) : 0;
    this.label = "Подготовка аудио";
    this.report(this.label, 0);
  }

  estimate(seconds) {
    const speech = startup.speech + seconds * this.speechRate;
    const voices = this.speakers ? startup.voices + seconds * this.voicesRate : 0;
    const overlap = seconds * this.overlapRate;
    return {speech, voices, overlap, total: Math.max(speech, voices) + overlap};
  }

  preparing(duration) {
    // Прочитанные байты контейнера ещё предстоит декодировать. Засчитываем
    // только прошедшее время. В CLI длительность станет известна по PCM.
    if (!duration) return;
    const elapsed = this.now() - this.start;
    const remaining = this.estimate(duration).total;
    this.show("Подготовка аудио", remaining, elapsed + remaining);
  }

  prepared(seconds) {
    // После декодирования известны фактическая длительность и затраты
    // на подготовку. Фиксируем оценки на весь проход, чтобы параллельные
    // задания и скачки скорости не сдвигали уже показанную границу.
    this.seconds = seconds;
    this.startedModels = this.now();
    this.plan = this.estimate(seconds);
    this.total = this.startedModels - this.start + this.plan.total;
    this.remaining = {speech: this.plan.speech, voices: this.plan.voices};
    this.models();
  }

  step(key, {loaded, total}) {
    // До начала обработки приходят и события без счётчиков. Остальные
    // отражают число обработанных отсчётов PCM, по одному потоку на модель.
    if (!(total > 0)) return;
    this.remaining[key] = Math.min(this.remaining[key], this.plan[key] * (1 - loaded / total));
    this.models();
  }

  completed(key) {
    // Оба обработчика начинают вместе. Время каждого измеряем до его
    // собственного результата, исключая ожидание второго обработчика.
    this.sample[key] = Math.max(0, this.now() - this.startedModels - startup[key]) / this.seconds;
    this.remaining[key] = 0;
    this.models();
  }

  models() {
    // Сумма времён дважды учла бы одновременную работу. До объединения
    // результатов осталось столько, сколько займёт более длинный остаток.
    const remaining = Math.max(this.remaining.speech, this.remaining.voices);
    this.show(this.speakers ? "Распознавание речи и разметка говорящих" : "Распознавание речи",
      remaining + this.plan.overlap);
  }

  overlaps({loaded, total}) {
    if (!total) return;
    // Проход включает повторное распознавание каждого выделенного участка.
    // При нуле участков итог сразу готов, без фиктивного промежуточного этапа.
    this.startedOverlaps ??= this.now();
    this.show("Разделяю наложения голосов", this.plan.overlap * (1 - loaded / total));
  }

  show(label, remaining, total = this.total) {
    // Последний процент оставляем на получение и сохранение документа.
    const percent = Math.max(this.percent, Math.min(99, Math.floor(100 * (1 - remaining / total))));
    if (percent === this.percent && label === this.label) return;
    this.label = label;
    this.percent = percent;
    this.report(label, percent);
  }

  finish() {
    this.show("Сохраняем расшифровку", 0);
    // На коротких фразах загрузка моделей занимает почти всё время.
    // Такие задания получают прогноз, но не меняют оценок для встреч.
    if (this.seconds < 60) return null;
    if (this.startedOverlaps != null) {
      this.sample.overlap = (this.now() - this.startedOverlaps) / this.seconds;
    }
    return this.sample;
  }
}
