"""Exercise the shared timestamp splice without downloading an ASR model."""
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Resources'))
from dictation_stitch import DictationStitcher, join_words, words_text


def word(text, start, end):
    return {'text': text, 'start': start, 'end': end}


left = [word('Да,', 19760, 19955), word('да.', 19960, 20150)]
right = left + [word('Дальше.', 20380, 20740)]
assert words_text(join_words(left, right, 18500, 19980, 21500)) == 'Да, да. Дальше.'
right = [word('Да,', 19780, 19975), word('да.', 19980, 20170), word('Дальше.', 20380, 20740)]
assert words_text(join_words(left, right, 18500, 19980, 21500)) == 'Да, да. Дальше.'
assert words_text(join_words([word('да', 19880, 19920)], [word('да', 19960, 20000)],
                             18500, 20000, 21500)) == 'да'

left = [word('до', 18900, 19100), word('конца', 20400, 20600)]
for ending in ['конца', 'конца-то']:
    right = [word('важное', 19400, 19650), word(ending, 20400, 20600)]
    assert words_text(join_words(left, right, 18500, 20000, 21500)) == 'до важное ' + ending

left = [word('сказал', 19300, 19500), word('гидро', 19700, 20000)]
right = [word('гидроэлектростанция.', 19720, 20600)]
assert words_text(join_words(left, right, 18500, 20000, 21500)) == 'сказал гидроэлектростанция.'

stitcher = DictationStitcher()
result = SimpleNamespace(text='до середины конца.', tokens=['до', ' середины', ' конца.'],
                         timestamps=[18.2, 19.6, 20.6])
assert stitcher.append(result, 344000, 0, 48000) == 'до'
assert stitcher.append(None, 48000, 48000, 0) == 'середины конца.'
print('Dictation timestamp splice smoke passed.')
