import assert from "node:assert/strict";
import {LocalProgress} from "../Resources/EngineHost/progress.mjs";

// Подменяем часы, чтобы проверять границы этапов независимо от нагрузки CI.
function start(speakers, history = {}, seconds = 120) {
  let time = 0;
  const events = [];
  const meter = new LocalProgress(speakers, history, (label, percent) => {
    assert(Number.isInteger(percent) && percent >= 0 && percent <= 99);
    assert(percent >= (events.at(-1)?.percent ?? 0));
    events.push({label, percent});
  }, () => time);
  time = 0.1;
  meter.preparing(seconds);
  time = 0.2;
  meter.prepared(seconds);
  return {meter, events, last: () => events.at(-1), at: seconds => { time = seconds; }};
}

// Разметка быстрее речи. Даже её полное завершение не сокращает время
// ожидания медленного прохода. Повторные сообщения не дублируют обновления.
const duo = start(true);
const initial = duo.events.length;
duo.meter.step("speech", {});
duo.meter.step("voices", {loaded: 480000, total: 1920000});
duo.at(3);
duo.meter.completed("voices");
assert.equal(duo.events.length, initial);
duo.meter.step("speech", {loaded: 50, total: 100});
assert.equal(duo.last().percent, 32);
duo.meter.step("speech", {loaded: 40, total: 100});
assert.equal(duo.last().percent, 32);
duo.at(5);
duo.meter.completed("speech");
duo.meter.overlaps({loaded: 0, total: 4});
assert.deepEqual(duo.last(), {label: "Разделяю наложения голосов", percent: 62});
duo.meter.overlaps({loaded: 2, total: 4});
assert.equal(duo.last().percent, 81);
duo.at(8);
duo.meter.overlaps({loaded: 4, total: 4});
const sample = duo.meter.finish();
assert.deepEqual(Object.keys(sample).sort(), ["overlap", "speech", "voices"]);
assert(Math.abs(sample.speech - 3.9 / 120) < 1e-8);
assert(Math.abs(sample.voices - 2.7 / 120) < 1e-8);
assert.equal(sample.overlap, 3 / 120);
assert.deepEqual(duo.last(), {label: "Сохраняем расшифровку", percent: 99});

// На другом Mac дольше работает разметка. Единственный замер-выброс
// не меняет медиану, а более дорогие наложения увеличивают их долю.
const profile = {speech: [0.02, 0.02, 0.02, 1, 0.02], voices: [0.05, 0.05, 0.05]};
for (const [cost, boundary] of [[0.01, 84], [0.05, 51]]) {
  const job = start(true, {...profile, overlap: [cost, cost, 3]});
  job.at(3.5);
  job.meter.completed("speech");
  assert(job.last().percent < 5);
  job.meter.step("voices", {loaded: 1, total: 2});
  assert(job.last().percent > 20 && job.last().percent < boundary);
  job.at(6.3);
  job.meter.completed("voices");
  assert.equal(job.last().percent, boundary);
  job.meter.overlaps({loaded: 0, total: 0});
  assert(!("overlap" in job.meter.finish()));
  assert(!job.events.some(event => event.label.includes("наложения")));
  assert.equal(job.last().percent, 99);
}

// Без разметки нет резерва на голоса и пересечения. Ровно минута уже
// учитывается в профиле, короткие клипы не меняют будущие прогнозы.
for (const seconds of [5, 59.99, 60]) {
  const job = start(false, {}, seconds);
  job.meter.step("speech", {loaded: 9, total: 10});
  assert(job.last().percent >= 90);
  job.at(5);
  job.meter.completed("speech");
  assert.equal(job.last().percent, 99);
  const sample = job.meter.finish();
  if (seconds < 60) assert.equal(sample, null);
  else assert.deepEqual(Object.keys(sample), ["speech"]);
}
console.log("OK local progress, parallel models, overlaps, history and short recordings");
