import test from "node:test";
import assert from "node:assert/strict";
import {mergeMeeting} from "./portable-engine/meeting.mjs";
import {isMeeting, meetingHeader, splitMeeting} from "./portable-engine/meeting-wav.mjs";
import {prepareRecording, recognizeMeeting} from "./portable-engine/meeting-host.mjs";

// Синтетический широкополосный сигнал даёт ровно один пик. На синусе
// несколько задержек неотличимы и ошибка направления может остаться незаметной.
function signal(seed, size = 32000) {
  return Int16Array.from({length: size}, () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return (seed >>> 17) - 16384;
  });
}
const ref = signal(17);
const word = (text, start = 500, speaker = "1") => ({text, start, end: start + 200, speaker});
function track(pcm, cues, offset = 0) {
  const speakers = Object.fromEntries(cues.filter(c => c.speaker).map(c => [c.speaker, "Говорящий " + c.speaker]));
  return {pcm: new Blob([pcm]), offset, words: cues.map(({speaker, ...w}) => w), document: {cues, speakers}};
}
test("WAV сохраняет оба канала побайтно, стерео без маркера остаётся стерео", async () => {
  const header = meetingHeader(3);
  const audio = new Blob([header, Int16Array.of(-1, 8, 2, 0, 3, -7)]);
  assert(await isMeeting(audio));
  const out = [];
  await splitMeeting(audio, b => out.push([...new Int16Array(b.buffer)]), b => out.push([...new Int16Array(b.buffer)]));
  assert.deepEqual(out, [[-1, 2, 3], [8, 0, -7]]);
  assert.equal(await isMeeting(new Blob([header.slice(0, 36), header.slice(52), ref])), false);
  await assert.rejects(isMeeting(audio.slice(0, -1)), /Повреждён/);
});

test("Сдвиг старта, акустическая задержка, инверсия и две версии текста", async () => {
  const echo = ref.map((_, i) => -(ref[i - 480] || 0) / 3);
  const mic = track(echo, [word("ДА!", 530), word("варианты", 1030)], 55);
  const sys = track(ref, [word("да"), word("вариант", 1000)]);
  const result = await mergeMeeting(mic, sys, true);
  assert.deepEqual(result.cues, sys.document.cues);
  assert.equal(result.duration_ms, 2055);
  assert.deepEqual(result.speakers, sys.document.speakers);
});

test("Тихое одновременное «да» с другой формой волны сохраняется", async () => {
  const mic = track(signal(581).map(x => x / 6), [word("Да")]);
  const result = await mergeMeeting(mic, track(ref, [word("Да")]), true);
  assert.equal(result.cues.length, 2);
  assert.equal(result.cues[1].speaker, null);
});

test("Номера местных и удалённых голосов не пересекаются, перебивание остаётся", async () => {
  const mic = track(signal(25), [word("Слово"), word("Ответ", 1100, "2")]);
  const result = await mergeMeeting(mic, track(ref, [word("Речь")]), true);
  assert.equal(result.cues.length, 3);
  assert.deepEqual(result.cues.map(c => c.speaker), ["1", "2", "3"]);
  assert.equal(result.cues[0].start, result.cues[1].start);
});

test("Тишина, задержка системной дорожки и отсутствие разметки", async () => {
  const silent = track(new Int16Array(48000), []);
  const other = track(ref, [word("Фраза", 500, null)], 501);
  const result = await mergeMeeting(silent, other, false);
  assert.deepEqual(result, {duration_ms: 3000, speakers: {}, cues: [word("Фраза", 1001, null)]});
  assert.deepEqual(await mergeMeeting(other, silent, false), result);
  const both = await mergeMeeting(track(signal(110), [word("Голос", 100, null)]), other, false);
  assert.equal(both.cues.length, 2);
  assert(both.cues.every(w => w.speaker == null));
  await assert.rejects(recognizeMeeting([silent, silent], true, async () => silent), /не обнаружена речь/);
});

test("Сломанная пара использует смесь, ошибка нехватки места не скрывается", async () => {
  const calls = [];
  const single = await prepareRecording(async name => {
    calls.push(name);
    if (name === "system") throw Error("Normalization exit 1");
    return {pcm: name};
  }, [0, 0]);
  assert.deepEqual(calls, ["microphone", "system", "recording"]);
  assert.equal(single.pcm, "recording");
  await assert.rejects(prepareRecording(async () => { throw Error("Нет места"); }, [0, 0]), /Нет места/);
});
