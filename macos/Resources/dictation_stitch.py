"""Join adjacent dictation decodes while keeping previously emitted text immutable."""
import re

from recognition_rules import milliseconds, timed_words

RATE = 16000


def words_text(words):
    return ' '.join(word['text'] for word in words)


def spelling(text):
    return re.sub(r'[^\w]+', '', text.casefold())


def continues_sentence(text):
    # A closing quote or bracket belongs to the sentence it closes. No
    # preceding text means the beginning of the dictation, not a continuation.
    return bool(text) and not text.rstrip("»”’\"')]}").endswith(('.', '!', '?', '…'))


def contextual_initial(left, right, continues, capitalized_hints):
    # Alignment ignores punctuation everywhere. For casing require the same
    # intact word and keep the new suffix, e.g. «наш.» + «Наш,» -> «наш,».
    # Don't transfer casing between differently split or hyphenated words.
    old = re.fullmatch(r'(\w+)\W*', left)
    new = re.fullmatch(r'(\w+)(\W*)', right)
    if not old or not new or old[1].lower() != new[1].lower():
        return right
    # Trust a lowercase reading only in a continuing sentence and only
    # against a plain initial capital. Preserve names already capitalized
    # in context, acronyms and mixed-case spellings from either decode.
    if new[1].islower():
        return old[1] + new[2]
    if continues and old[1].islower() and new[1].istitle() and new[1] not in capitalized_hints:
        return old[1] + new[2]
    return right


def split_untimed(previous, current, continues, capitalized_hints):
    # The recognizer can omit timestamps on unusual output. Preserve both
    # strings in that case, removing only a matching suffix and prefix.
    left, right = previous.split(), current.split()
    for count in range(min(len(left), len(right)), 0, -1):
        if [spelling(w) for w in left[-count:]] == [spelling(w) for w in right[:count]]:
            prefix = ' '.join(left[:-count])
            if prefix:
                continues = continues_sentence(prefix)
            initial = contextual_initial(left[-count], right[0], continues, capitalized_hints)
            return prefix, initial + current[len(right[0]):]
    return previous, current


def recover_words(kept, alternatives, overlap_start, overlap_end):
    # The less suitable decode may still have heard a separate word that the
    # chosen decode omitted. Recover it only inside the shared audio with
    # context on both sides, and only when its time does not conflict.
    output = list(kept)
    for word in alternatives:
        if word['start'] < overlap_start + 160 or word['end'] > overlap_end - 160:
            continue
        if all(word['end'] <= kept_word['start'] or word['start'] >= kept_word['end'] for kept_word in output):
            output.append(word)
    return sorted(output, key=lambda word: word['start'])


def join_words(previous, current, overlap_start, seam, overlap_end, continues=False, capitalized_hints=()):
    if not previous or not current:
        return previous or current

    # Align each word at most once, starting with pairs whose timestamps
    # agree most closely. Then choose a seam near the middle of the overlap.
    # This preserves successive identical words such as «да, да», even
    # when matching two different instances would lie nearer the seam.
    candidates = []
    for left_index, left in enumerate(previous):
        key = spelling(left['text'])
        for right_index, right in enumerate(current):
            if right['start'] >= overlap_end:
                break
            start_delta = abs(left['start'] - right['start'])
            end_delta = abs(left['end'] - right['end'])
            if key and key == spelling(right['text']) and max(start_delta, end_delta) <= 240:
                distance = abs(left['start'] + left['end'] + right['start'] + right['end'] - 4 * seam)
                candidates.append((start_delta + end_delta, distance, left_index, right_index))
    if candidates:
        left_matches, right_matches = {}, {}
        aligned = []
        for error, distance, left_index, right_index in sorted(candidates):
            if left_index not in left_matches and right_index not in right_matches:
                left_matches[left_index] = right_index
                right_matches[right_index] = left_index
                aligned.append((distance, error, left_index, right_index))
        _, _, left_cut, right_cut = min(aligned)
        # The word before the cut comes from the left (or was already
        # emitted). The right decode may have started here, or given that
        # same preceding word different sentence punctuation: «Иван. Мы»
        # and «Иван, мы» must not produce «Иван. мы».
        if left_cut:
            continues = continues_sentence(previous[left_cut - 1]['text'])
        suffix = current[right_cut:]
        if right_cut == 0 or (left_matches.get(left_cut - 1) == right_cut - 1 and
                              continues != continues_sentence(current[right_cut - 1]['text'])):
            initial = contextual_initial(previous[left_cut]['text'], suffix[0]['text'], continues, capitalized_hints)
            suffix[0] = dict(suffix[0], text=initial)
        # Matched words must not be reinserted during gap recovery, even when
        # a small shift in their timestamps makes the intervals disjoint.
        alternatives = [word for i, word in enumerate(current[:right_cut])
                        if right_matches.get(i, left_cut) >= left_cut]
        alternatives += [word for i, word in enumerate(previous[left_cut + 1:], left_cut + 1)
                         if left_matches.get(i, -1) < right_cut]
        return recover_words(previous[:left_cut] + suffix, alternatives, overlap_start, overlap_end)

    # With no matching word, take the right decode from the first whole word
    # crossing the seam. Move the left boundary back to that word's onset so
    # a conflicting partial word from the left decode is not also inserted.
    for index, word in enumerate(current):
        if word['end'] > seam:
            cut = next((i for i, left in enumerate(previous)
                        if left['start'] >= word['start'] or left['end'] > word['start'] + 40), len(previous))
            return recover_words(previous[:cut] + current[index:], current[:index] + previous[cut:],
                                 overlap_start, overlap_end)
    return recover_words(previous, current, overlap_start, overlap_end)


class DictationStitcher:
    def __init__(self, hints=''):
        # A name may be lowercased in one decode («роман» / «Роман»).
        # A capitalized hint protects the recognized capital at the join,
        # without turning a hint into a mandatory spelling replacement.
        self.capitalized_hints = {word for word in re.findall(r'\w+', hints) if word.istitle()}
        self.next_origin = 0
        self.pending = []
        self.untimed = ''
        self.continues = False

    def emit(self, text):
        # Remember only whether the committed prefix ended a sentence. An
        # empty preview commits nothing and must keep the previous boundary.
        if text:
            self.continues = continues_sentence(text)
        return text

    def append(self, result, frames, leading, trailing):
        # A normal pause closes the previous block completely. A nonzero
        # leading overlap carries exactly the samples the capture sent twice.
        start = self.next_origin if leading else 0
        end = start + frames
        self.next_origin = end - trailing
        if not leading:
            self.pending = []
            self.untimed = ''
            self.continues = False
        text = result.text.strip() if result is not None else ''
        if not leading and not trailing:
            return text

        words = timed_words(result, milliseconds(start / RATE), milliseconds(end / RATE)) if text else []
        prefix = ''
        if text and not words:
            prefix, text = split_untimed(self.untimed or words_text(self.pending), text,
                                         self.continues, self.capitalized_hints)
            self.pending = []
            self.untimed = text if trailing else ''
            return self.emit(' '.join(filter(None, (prefix, '' if trailing else text))))
        if self.untimed:
            prefix, text = split_untimed(self.untimed, text, self.continues, self.capitalized_hints)
            if words:
                words[0]['text'] = text.split(maxsplit=1)[0]
            self.untimed = ''

        joined = join_words(self.pending, words, milliseconds(start / RATE),
                            milliseconds((start + leading / 2) / RATE), milliseconds((start + leading) / RATE),
                            self.continues, self.capitalized_hints)
        if trailing:
            # Keep only the tail that the next decode can revise. The text
            # returned here can already be pasted into the destination field.
            edge = milliseconds((end - trailing) / RATE)
            count = next((i for i, word in enumerate(joined) if word['end'] > edge), len(joined))
            self.pending = joined[count:]
            joined = joined[:count]
        else:
            self.pending = []
        return self.emit(' '.join(filter(None, (prefix, words_text(joined)))))
