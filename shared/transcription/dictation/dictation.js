"use strict";

// Offline counterpart of DictationChunker (Swift/C#) and dictation_stitch.py.
// The iOS app runs this bundled code in JavaScriptCore, the keyboard and
// Android in a worker. No Web APIs are needed by the planner or the join.
globalThis.Audio2TXTDictation = (() => {
  const rate = 16000, frame = 320; // 20 ms per energy sample, mono Float32
  const ms = samples => Math.round(samples * 1000 / rate);
  const textOf = words => words.map(w => w.text).join(" ");
  const key = text => text.toLowerCase().replace(/[^\p{L}\p{N}_]/gu, "");
  const continues = text => Boolean(text) && !/[.!?…][»”’"')\]}]*$/u.test(text);

  // The cut, unlike the detection point, may be in the recent past. Resume
  // scanning at the next unread frame, and include the already scanned tail in
  // the new block. Offsets always refer to the original audio, never to a
  // timeline with the repeated samples counted twice.
  function plan(energy, total) {
    const blocks = [];
    let start, leading = 0, silence = 0, pause = -1;
    function cut(end, trailing) {
      blocks.push({start, end, leading, trailing});
      start = end - trailing;
      leading = trailing;
      pause = -1;
    }
    for (let i = 0; i < energy.length; i++) {
      const at = i * frame, end = Math.min(total, at + frame);
      const signal = energy[i] >= Math.fround(0.000009);
      if (start === undefined) {
        if (!signal) continue;
        start = Math.max(0, at - rate / 4);
      }
      silence = signal ? 0 : silence + end - at;
      if (silence >= 0.12 * rate) pause = end - Math.floor(silence / 2);
      if (end - start < 20 * rate) continue;
      if (pause >= start + 18 * rate) {
        cut(pause, 1.5 * rate);
        silence = Math.min(silence, end - start);
      } else if (end - start >= 21.5 * rate) {
        cut(end, 3 * rate);
      }
    }
    // A final overlap without new samples still flushes the pending words.
    if (start !== undefined) cut(total, 0);
    return blocks;
  }

  // A Blob can reside on disk. Keep only the envelope (50 numbers/second)
  // while planning and materialize just one recognition window at a time.
  async function windows(source, total) {
    const energy = [];
    for (let offset = 0; offset < total; offset += 20 * rate) {
      const samples = await Audio2TXTPCM.read(source, offset, Math.min(total, offset + 20 * rate));
      for (let at = 0; at < samples.length; at += frame) {
        const end = Math.min(samples.length, at + frame);
        let sum = 0;
        for (let i = at; i < end; i++) sum = Math.fround(sum + Math.fround(samples[i] * samples[i]));
        energy.push(Math.fround(sum / (end - at)));
      }
    }
    return plan(energy, total);
  }

  // Sherpa timestamps are relative to one decode. Keep the 40 ms token
  // extent and attach delayed punctuation without extending a spoken word.
  // If tokens don't reproduce the text, use the textual overlap instead.
  function wordsOf({text, tokens, timestamps}, begin, end) {
    if (!tokens?.length || tokens.length !== timestamps?.length) return [];
    const words = [];
    let boundary = true;
    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i], part = token.trim();
      if (!Number.isFinite(timestamps[i])) return [];
      if (!part) {
        boundary ||= Boolean(token);
        continue;
      }
      const start = Math.min(end - 1, begin + Math.max(0, Math.round(timestamps[i] * 1000)));
      const stop = Math.min(end, start + 40);
      if (boundary || /^\s/.test(token)) words.push({text: part, start, end: stop});
      else {
        const word = words.at(-1);
        word.text += part;
        if (/\P{P}/u.test(part)) word.end = Math.max(word.end, stop);
      }
      boundary = /\s$/.test(token);
    }
    return textOf(words) === text.trim().replace(/\s+/g, " ") ? words : [];
  }

  // Recover a word heard by just one pass only where it had real context
  // on both sides and no word from the selected pass occupies that time.
  function recover(kept, alternatives, start, end) {
    for (const word of alternatives) {
      if (word.start >= start + 160 && word.end <= end - 160 &&
          kept.every(other => word.end <= other.start || word.start >= other.end)) kept.push(word);
    }
    return kept.sort((a, b) => a.start - b.start);
  }

  class Session {
    constructor(hints = "") {
      this.hints = new Set(hints.match(/[\p{L}\p{N}_]+/gu) || []);
      this.cues = [];
      this.pending = [];
      this.untimed = "";
      this.continuation = false;
    }

    // Only reconcile an intact matched word. Use the context of the
    // punctuation we kept, not an unconditional lowercasing of new blocks.
    initial(left, right, continuation) {
      const a = /^([\p{L}\p{N}_]+)[^\p{L}\p{N}_]*$/u.exec(left);
      const b = /^([\p{L}\p{N}_]+)([^\p{L}\p{N}_]*)$/u.exec(right);
      if (!a || !b || a[1].toLowerCase() !== b[1].toLowerCase()) return right;
      if (b[1] === b[1].toLowerCase()) return a[1] + b[2];
      if (continuation && a[1] === a[1].toLowerCase() && /^\p{Lu}\p{Ll}*$/u.test(b[1]) &&
          !this.hints.has(b[1])) return a[1] + b[2];
      return right;
    }

    split(previous, current) {
      const left = previous ? previous.split(/\s+/) : [], right = current ? current.split(/\s+/) : [];
      for (let n = Math.min(left.length, right.length); n > 0; n--) {
        if (!left.slice(-n).every((w, i) => key(w) === key(right[i]))) continue;
        const prefix = left.slice(0, -n).join(" ");
        const initial = this.initial(left.at(-n), right[0], prefix ? continues(prefix) : this.continuation);
        return [prefix, initial + current.slice(right[0].length)];
      }
      return [previous, current];
    }

    join(left, right, start, seam, end) {
      if (!left.length || !right.length) return left.length ? left : right;
      // Align by time error first, then choose the matched pair nearest the
      // middle. One-to-one matching keeps two successive «да» distinct.
      const pairs = [];
      for (const [i, a] of left.entries()) {
        const spelling = key(a.text);
        for (const [j, b] of right.entries()) {
          if (b.start >= end) break;
          const ds = Math.abs(a.start - b.start), de = Math.abs(a.end - b.end);
          if (!spelling || Math.max(ds, de) > 240 || spelling !== key(b.text)) continue;
          pairs.push({i, j, error: ds + de, distance: Math.abs(a.start + a.end + b.start + b.end - 4 * seam)});
        }
      }
      if (pairs.length) {
        const leftMatches = new Map(), rightMatches = new Map(), aligned = [];
        for (const pair of pairs.sort((a,b) => a.error - b.error || a.distance - b.distance)) {
          if (leftMatches.has(pair.i) || rightMatches.has(pair.j)) continue;
          leftMatches.set(pair.i, pair.j);
          rightMatches.set(pair.j, pair.i);
          aligned.push(pair);
        }
        const {i,j} = aligned.sort((a,b) => a.distance - b.distance || a.error - b.error)[0];
        const continuation = i ? continues(left[i - 1].text) : this.continuation;
        const suffix = right.slice(j);
        if (!j || (leftMatches.get(i - 1) === j - 1 && continuation !== continues(right[j - 1].text))) {
          suffix[0] = {...suffix[0], text: this.initial(left[i].text, suffix[0].text, continuation)};
        }
        const extras = right.slice(0, j).filter((w, k) => (rightMatches.get(k) ?? i) >= i);
        extras.push(...left.filter((w, k) => k > i && (leftMatches.get(k) ?? -1) < j));
        return recover(left.slice(0, i).concat(suffix), extras, start, end);
      }
      // With no match, prefer the whole word crossing the seam to a
      // truncated token at the end of the left stream.
      const j = right.findIndex(w => w.end > seam);
      if (j < 0) return recover(left.slice(), right, start, end);
      const onset = right[j].start;
      let i = left.findIndex(w => w.start >= onset || w.end > onset + 40);
      if (i < 0) i = left.length;
      return recover(left.slice(0, i).concat(right.slice(j)), right.slice(0, j).concat(left.slice(i)), start, end);
    }

    emit(text, start, end) {
      if (!text) return;
      this.continuation = continues(text);
      this.cues.push({start, end, speaker: null, text});
    }

    append({start, end, leading, trailing}, result) {
      const begin = ms(start), stop = ms(end);
      let text = result?.text?.trim() || "";
      // A single decode has no seam. Keep the recognizer's original cue
      // bounds, including any time carried by the final punctuation token.
      if (!leading && !trailing) {
        const stamps = result?.timestamps;
        const first = stamps?.[0], last = stamps?.at(-1);
        const from = Number.isFinite(first) ? Math.min(stop - 1, begin + Math.max(0, Math.round(first * 1000))) : begin;
        const to = Number.isFinite(last) ? Math.max(from + 1, Math.min(stop, begin + Math.round(last * 1000) + 40)) : stop;
        this.emit(text, from, to);
        return;
      }
      const words = text ? wordsOf(result, begin, stop) : [];
      let prefix = "";
      const from = this.pending[0]?.start ?? this.untimedStart ?? begin;
      if (text && !words.length) {
        [prefix, text] = this.split(this.untimed || textOf(this.pending), text);
        this.pending = [];
        this.untimed = trailing ? text : "";
        this.untimedStart = begin;
        this.emit([prefix, trailing ? "" : text].filter(Boolean).join(" "), from, trailing ? ms(start + leading) : stop);
        return;
      }
      if (this.untimed) {
        [prefix, text] = this.split(this.untimed, text);
        if (words.length) words[0].text = text.split(/\s+/, 1)[0];
        this.untimed = "";
        this.untimedStart = undefined;
      }
      const joined = this.join(this.pending, words, begin, ms(start + leading / 2), ms(start + leading));
      // Like the desktop worker, commit only words entirely outside the
      // next overlap. A noise-only or overlap-only tail flushes them once.
      const edge = ms(end - trailing);
      const cut = trailing ? joined.findIndex(w => w.end > edge) : -1;
      this.pending = cut < 0 ? [] : joined.splice(cut);
      this.emit([prefix, textOf(joined)].filter(Boolean).join(" "),
        prefix ? from : joined[0]?.start, joined.at(-1)?.end ?? edge);
    }
  }

  async function transcribe(source, total, hints, decode, progress, blocks) {
    const session = new Session(hints);
    // Native iOS checks speech during inference. Elsewhere Silero has
    // already planned and classified each block, including silent ones.
    for (const block of blocks ?? await windows(source, total)) {
      const {start, end, leading} = block;
      let result;
      if (block.speech !== false && end - start > leading) {
        const samples = await Audio2TXTPCM.read(source, start, end);
        const input = samples.length < rate / 4 ? new Float32Array(rate / 4) : samples;
        if (input !== samples) input.set(samples);
        result = await decode(input);
      }
      session.append(block, result);
      progress(end, total);
    }
    return {speakers: {}, cues: session.cues};
  }
  return {plan, windows, Session, transcribe};
})();
