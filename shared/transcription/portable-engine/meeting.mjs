// Раздельная запись встречи. Оба распознавателя работают на собственных
// моно PCM 16 кГц, с исходной громкостью. Время в документе и смещения – мс.
// Звук в библиотеке не меняем: гасим отражённые копии слов в расшифровке.
const rate = 16;
const step = 40, width = 120, maxLag = 200;
const token = text => text.toLowerCase().replace(/ё/g, "е").replace(/[^\p{L}\p{N}]/gu, "");
const order = (a, b) => a.start - b.start || a.end - b.end;

function onTimeline(items, offset) {
  return items.map(w => ({...w, start: w.start + offset, end: w.end + offset})).sort(order);
}

// Окно микрофона сравниваем только с более ранним системным звуком.
// Сначала ищем задержку по суммам четырёх отсчётов, затем уточняем её
// на исходной частоте. Квадрат корреляции не зависит от полярности.
// Измеряем заново каждые 40 мс: часы устройств расходятся, а при смене
// динамиков может скачком поменяться и задержка воспроизведения.
function energies(mic, ref, pos, coarse) {
  const n = width * rate, margin = maxLag * rate;
  let power = 0;
  for (let i = 0; i < n; i++) power += mic[pos + i] ** 2;
  if (!power) return {power: 0, other: 0, corr: 0, lag: 0};

  let best = 0, shift = 0, other = 0;
  for (let d = 0; d <= margin / 4; d++) {
    let dot = 0, energy = 0;
    // Для поиска пика достаточно половины точек. Полное окно используем
    // для решения об удалении слова, чтобы не спутать шум с отражением.
    for (let i = 0, j = (pos + margin) / 4 - d; i < n / 4; i += 2) {
      const y = coarse.ref[j + i];
      dot += coarse.mic[pos / 4 + i] * y;
      energy += y * y;
    }
    if (energy && dot * dot > best * energy) {
      best = dot * dot / energy;
      shift = d * 4;
    }
  }
  best = 0;
  let lag = 0;
  for (let d = Math.max(0, shift - 4); d <= Math.min(margin, shift + 4); d++) {
    let dot = 0, energy = 0;
    for (let i = 0, j = pos + margin - d; i < n; i++) {
      const y = ref[j + i];
      dot += mic[pos + i] * y;
      energy += y * y;
    }
    if (energy && dot * dot > best * energy) {
      best = dot * dot / energy;
      lag = d;
      other = energy;
    }
  }
  return {power, other, corr: Math.sqrt(best / power), lag: lag / rate};
}

function downsample(samples) {
  const result = new Float32Array(samples.length / 4);
  for (let i = 0; i < result.length; i++) {
    const p = i * 4;
    result[i] = samples[p] + samples[p + 1] + samples[p + 2] + samples[p + 3];
  }
  return result;
}

// Паузы до старта и после остановки одного из устройств заполняем нулями
// только в буфере сравнения. Декодер по-прежнему видит оригинал, без сдвига
// границ блоков. За один раз читаем несколько секунд даже на длинной встрече.
async function windowPCM(track, start, length) {
  const buffer = new Int16Array(length * rate);
  const from = Math.round((start - track.offset) * rate);
  const a = Math.max(0, from), b = Math.min(track.pcm.size / 2, from + buffer.length);
  if (a < b) {
    const bytes = await track.pcm.slice(a * 2, b * 2).arrayBuffer();
    if (bytes.byteLength !== (b - a) * 2) throw Error("Не удалось прочитать дорожку встречи.");
    buffer.set(new Int16Array(bytes), a - from);
  }
  return buffer;
}

async function measure(microphone, system, words, report) {
  // Границы токенов нередко запаздывают относительно самой речи. Учитываем
  // её начало перед токеном и короткий хвост, взвешивая по мощности микрофона.
  const ranges = words.map(w => [Math.floor((w.start - 185) / step), Math.ceil((w.end + 80) / step)]);
  const sums = words.map(() => ({m: 0, s: 0, similarity: 0, direct: 0, delay: 0}));
  let current = 0;
  const frames = 200;
  for (let block = ranges[0][0]; current < ranges.length; block += frames) {
    block = Math.max(block, ranges[current][0]);
    const length = (frames - 1) * step + width;
    const start = block * step - width / 2;
    const mic = await windowPCM(microphone, start, length);
    const ref = await windowPCM(system, start - maxLag, length + maxLag);
    const coarse = {mic: downsample(mic), ref: downsample(ref)};
    for (let frame = block; frame < block + frames; frame++) {
      while (current < ranges.length && ranges[current][1] < frame) current++;
      if (current === ranges.length || ranges[current][0] > frame) continue;
      const {power, other, corr, lag} = energies(mic, ref, (frame - block) * step * rate, coarse);
      for (let i = current; i < ranges.length && ranges[i][0] <= frame; i++) {
        if (frame > ranges[i][1]) continue;
        const s = sums[i];
        s.m += power;
        s.s += other;
        s.similarity += corr * power;
        s.delay += lag * corr * power;
        if (power > .5 * other) s.direct += power;
      }
    }
    report(current, words.length);
  }
  return sums.map(s => ({
    corr: s.m ? s.similarity / s.m : 0,
    lag: s.similarity ? s.delay / s.similarity : 0,
    delta: 10 * Math.log10((s.m + 1) / (s.s + 1)),
    direct: s.m ? s.direct / s.m : 0,
  }));
}

function pairs(mic, sys, features) {
  // Один системный токен не может «объяснить» сразу два ответа у микрофона.
  // При повторах сначала занимаем ближайшую пару с поправкой на задержку.
  const options = [], present = new Set();
  const tokens = sys.map(w => token(w.text));
  let first = 0;
  for (let i = 0; i < mic.length; i++) {
    const t = mic[i].start - features[i].lag, word = token(mic[i].text);
    while (first < sys.length && sys[first].end < mic[i].start - maxLag - 250) first++;
    for (let j = first; j < sys.length && sys[j].start <= mic[i].end + 250; j++) {
      if (sys[j].end >= t - 250) present.add(i);
      const distance = Math.abs(sys[j].start - t);
      if (distance <= 250 && word && word === tokens[j]) options.push({i, j, distance});
    }
  }
  const matched = new Set(), taken = new Set();
  for (const {i, j} of options.sort((a, b) => a.distance - b.distance)) {
    if (matched.has(i) || taken.has(j)) continue;
    matched.add(i);
    taken.add(j);
  }
  return {matched, present};
}

function labels(words, cues) {
  // После повторного распознавания наложений диктор может измениться.
  // Берём метку только у совпавшего слова в том же временном интервале.
  let first = 0;
  const sets = cues.map(c => new Set(c.text.split(/\s+/).map(token)));
  return words.map(word => {
    while (first < cues.length && cues[first].end <= word.start) first++;
    const found = new Set();
    for (let i = first; i < cues.length && cues[i].start < word.end; i++) {
      const c = cues[i];
      if (c.end > word.start && c.speaker && sets[i].has(token(word.text))) found.add(c.speaker);
    }
    return found.size === 1 ? [...found][0] : null;
  });
}

export async function mergeMeeting(microphone, system, speakers, report = () => {}) {
  const mic = onTimeline(microphone.words, Math.round(microphone.offset));
  const sys = onTimeline(system.words, Math.round(system.offset));
  const duration_ms = Math.round(Math.max(...[microphone, system].map(t => t.offset + t.pcm.size / 32)));
  const remote = onTimeline(system.document.cues, Math.round(system.offset));
  const result = {duration_ms, speakers: {...system.document.speakers}, cues: remote};
  if (!mic.length) return result;
  if (!sys.length) {
    // В наушниках системная дорожка иногда полностью пуста. Сохраняем
    // разделение нескольких людей у микрофона, включая исходные наложения.
    return {...microphone.document, duration_ms,
      cues: onTimeline(microphone.document.cues, Math.round(microphone.offset))};
  }
  const features = await measure(microphone, system, mic, report);
  const {matched, present} = pairs(mic, sys, features);
  const evidence = labels(mic, onTimeline(microphone.document.cues, Math.round(microphone.offset)));
  const states = features.map(({corr, delta, direct}, i) => {
    if (!present.has(i)) return "direct";
    // Сходство волны обязательно и при совпадении текста: тихий ответ
    // в наушниках нельзя выкинуть только из-за разницы громкости.
    if (matched.has(i) && ((delta < 0 && corr >= .25) || corr >= .8)) return "echo";
    // В отражении модель может услышать другое слово. Здесь требуем более
    // сильное сходство и отсутствие заметной собственной речи в окне.
    if (delta < -3 && corr >= .45 && direct < .2) return "echo";
    if (delta >= 0 || direct > .5 || (delta > -5 && corr < .3)) return "direct";
    return "unknown";
  });
  const local = new Map();
  for (const [i, speaker] of evidence.entries()) {
    if (!speaker) continue;
    const votes = local.get(speaker) ?? {direct: 0, echo: 0};
    if (states[i] !== "unknown") votes[states[i]]++;
    local.set(speaker, votes);
  }
  // Номера Nemotron на двух независимых запусках никак не связаны.
  // Различаем и несколько голосов у одного микрофона. Не переносим
  // номера, под которыми разметчик преимущественно слышал динамики.
  const known = [...local].filter(([, v]) => v.direct > v.echo).map(([id]) => id);
  let next = Math.max(0, ...Object.keys(result.speakers).map(Number)) + 1;
  const ids = new Map();
  const output = [];
  let previous = -2;
  for (const [i, w] of mic.entries()) {
    if (states[i] === "echo") continue;
    const confirmed = known.includes(evidence[i]);
    let speaker = null;
    if (speakers && (confirmed || (states[i] === "direct" && known.length <= 1))) {
      const key = confirmed ? evidence[i] : known[0] ?? "mic";
      if (!ids.has(key)) {
        const id = String(next++);
        ids.set(key, id);
        result.speakers[id] = known.length <= 1 ? "Микрофон" : "Микрофон " + ids.size;
      }
      speaker = ids.get(key);
    }
    // Сохраняем границу вырезанного повтора, иначе текст может склеиться
    // через чужую реплику до сортировки дорожек по общей шкале.
    const last = output.at(-1);
    if (previous !== i - 1 || last.speaker !== speaker || w.start - mic[previous].end > 3000 ||
        w.end - last.start > 15000 || last.text.length > 240) {
      output.push({...w, speaker});
    } else {
      last.text += " " + w.text;
      last.end = Math.max(last.end, w.end);
    }
    previous = i;
  }
  result.cues = remote.concat(output).sort(order);
  return result;
}
