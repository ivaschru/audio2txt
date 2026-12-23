// Portable reading/export view of the unedited Audio2TXT document.
// Keep recognition evidence intact. In particular, a contextual label must
// never become evidence about an adjacent speaker gap or a cabinet edit.
const answers = new Set('да нет ага угу неа ок окей ладно хорошо понятно конечно спасибо'.split(' '));
const prepositions = new Set('в во к ко с со у о об из на по за от до для под при без про над через'.split(' '));
const sentenceEnd = text => /[.!?…][»”’"')\]]*$/u.test(text.trim());
const known = cue => Boolean(cue.speaker?.trim());

function bridge(left, gap, right, monologue) {
  const text = gap.text.trim();
  const word = text.toLowerCase();
  const before = gap.start - left.end, after = right.start - gap.end;
  const duration = gap.end - gap.start;
  if (monologue && prepositions.has(word)) return true;
  if (duration > 1000) return false;
  // Preserve digit groups even when the speaker paused inside a number.
  if (/^\p{N}{3}$/u.test(text) && /\p{N}$/u.test(left.text.trim())) return true;
  if (Math.min(before, after) > 400) return false;
  if (/\s/u.test(text) && (/^\p{Lu}/u.test(text) || Math.max(before, after) > 400)) return false;
  if (answers.has(word.replace(/^[ ,:;–—«»“”"'().!?…-]+|[ ,:;–—«»“”"'().!?…-]+$/gu, ''))) {
    return text === 'да,' && left.text.trim().endsWith(',') && duration === 40 && before <= 400;
  }
  if (text.endsWith('.') && before <= 400 && /^\p{Lu}/u.test(right.text.trim())) {
    return !/[.!?…]/u.test(text.slice(0, -1));
  }
  return !/[.!?…]/u.test(text);
}

export function joinedCues(cues) {
  const monologue = new Set(cues.filter(known).map(cue => cue.speaker)).size === 1;
  let latestEnd = 0;
  const view = cues.map((gap, index) => {
    const left = cues[index - 1], right = cues[index + 1];
    const clear = latestEnd <= gap.start;
    latestEnd = Math.max(latestEnd, gap.end);
    if (!clear || !left || !right || known(gap) || !known(left) || left.speaker !== right.speaker
        || gap.start >= gap.end || gap.end > right.start || right.start - left.end > 3000) return gap;
    const word = gap.text.trim();
    // A capitalized leading word belongs to the next sentence. Short answers
    // and simultaneous speech must retain their own intervals.
    const join = sentenceEnd(left.text)
      ? gap.end - gap.start <= 250 && right.start - gap.end <= 200 && /^\p{Lu}\p{L}*$/u.test(word)
        && !answers.has(word.toLowerCase()) && /^\p{Ll}/u.test(right.text.trim())
      : bridge(left, gap, right, monologue);
    return join ? {...gap, speaker: left.speaker} : gap;
  });
  const paragraphs = [];
  for (let start = 0; start < view.length;) {
    const first = view[start];
    let end = first.end, stop = start + 1;
    while (stop < view.length && known(first) && view[stop].speaker === first.speaker
           && view[stop].start - view[stop - 1].end <= 3000 && !sentenceEnd(view[stop - 1].text)) {
      end = Math.max(end, view[stop++].end);
    }
    paragraphs.push(stop === start + 1 ? first :
      {...first, end, text: view.slice(start, stop).map(part => part.text.trim()).join(' ')});
    start = stop;
  }
  return paragraphs;
}
