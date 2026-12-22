"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
require("../../shared/transcription/dictation/dictation.js");
const {plan, Session} = Audio2TXTDictation;

// Same 20 ms frames used by DictationChunker on macOS and Windows. Offsets
// include the retained audio so an overlap is never counted as new time.
const voice = n => Array(n).fill(.04);
const quiet = n => Array(n).fill(0);
assert.deepEqual(plan(quiet(100), 32000), []);
assert.deepEqual(plan([...quiet(25), .04], 8020), [
  {start: 4000, end: 8020, leading: 0, trailing: 0},
]);
assert.deepEqual(plan([...voice(940), ...quiet(10), ...voice(50)], 320000), [
  {start: 0, end: 302400, leading: 0, trailing: 24000},
  {start: 278400, end: 320000, leading: 24000, trailing: 0},
]);
assert.deepEqual(plan(voice(1075), 344000), [
  {start: 0, end: 344000, leading: 0, trailing: 48000},
  {start: 296000, end: 344000, leading: 48000, trailing: 0},
]);
assert.deepEqual(plan(voice(3100), 992000).map(b => [b.start, b.end]),
  [[0, 344000], [296000, 640000], [592000, 936000], [888000, 992000]]);

for (const {blocks, hints, results, outputs} of JSON.parse(fs.readFileSync(0, "utf8"))) {
  const session = new Session(hints);
  for (const [i, block] of blocks.entries()) {
    const before = session.cues.length;
    session.append(block, results[i]);
    const added = session.cues.slice(before);
    assert.equal(added.map(c => c.text).join(" "), outputs[i]);
    for (const cue of added) {
      assert(cue.start >= 0 && cue.start < cue.end && cue.end <= block.end / 16);
      assert.equal(cue.speaker, null);
    }
  }
}
