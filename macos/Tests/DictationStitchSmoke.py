"""Exercise the shared timestamp splice and spelling without model downloads."""
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Resources'))
from dictation_dictionary import Spelling, hint_lines
from dictation_stitch import DictationStitcher, join_words, words_text


def word(text, start, end):
    return {'text': text, 'start': start, 'end': end}


# Two decodes of the same audio. The second stream starts at 17.7 s, just
# after the onset of «поддерживает». The first stream heard the whole phrase.
left = [word('поддерживает', 17640, 18280), word('наш', 18440, 18600), word('навык.', 18720, 19040)]
right = [word('Наш', 18500, 18620), word('навык', 18780, 19100), word('—', 19540, 19580)]
joined = join_words(left, right, 17700, 18450, 19200)
assert words_text(joined) == 'поддерживает наш навык —', joined
assert joined[1] == word('наш', 18500, 18620) and right[0]['text'] == 'Наш'

# The time-aligned word keeps its new punctuation. A word at the start of
# the stream may also be a name, an acronym or the start of a real sentence.
for before, first, second, expected in [
    ('проверим', 'этот.', 'Этот,', 'этот,'),
    ('позвони', 'Анне', 'Анне,', 'Анне,'),
    ('напиши', 'Ивану', 'ивану.', 'Ивану.'),
    ('открой', 'Telegram', 'Telegram.', 'Telegram.'),
    ('открой', 'youtube', 'YouTube', 'YouTube'),
    ('выбери', 'iphone', 'iPhone', 'iPhone'),
    ('выбери', 'мгу', 'МГУ', 'МГУ'),
    ('покажи', 'NASA', 'nasa,', 'NASA,'),
    ('открой', 'YouTube', 'youtube.', 'YouTube.'),
    ('готово.', 'наш', 'Наш', 'Наш'),
    ('верно?»', 'он', 'Он', 'Он'),
    ('Стоп!', 'мы', 'Мы', 'Мы'),
    ('позже…', 'она', 'Она', 'Она'),
    ('открой', 'санкт-петербург', 'Санкт-Петербург', 'Санкт-Петербург'),
    ('покажи', 'и', 'И', 'и'),
]:
    left = [word(before, 19100, 19400), word(first, 19800, 20100)]
    right = [word(second, 19840, 20140)]
    actual = words_text(join_words(left, right, 18500, 20000, 21500))
    assert actual == before + ' ' + expected, (first, second, actual)

# If the right stream already heard the preceding word, keep its own casing.
left = [word('это', 19100, 19400), word('роман', 19800, 20100)]
right = [word('Это', 19100, 19400), word('Роман', 19800, 20100)]
assert words_text(join_words(left, right, 18500, 20000, 21500)) == 'это Роман'

# Two real overlaps where both streams heard the preceding word but
# disagreed about the period. Its punctuation comes from the left stream.
for left_pair, right_pair, expected in [
    (('Москву,', 'там'), ('Москву.', 'Там'), 'Москву, там'),
    (('Иван.', 'Мы'), ('Иван,', 'мы'), 'Иван. Мы'),
    (('увидел.', 'Анна'), ('увидел,', 'Анна'), 'увидел. Анна'),
]:
    left = [word(left_pair[0], 19100, 19400), word(left_pair[1], 19800, 20100)]
    right = [word(right_pair[0], 19100, 19400), word(right_pair[1], 19800, 20100)]
    assert words_text(join_words(left, right, 18500, 20000, 21500)) == expected


def decode(text, times):
    head, *rest = text.split()
    return SimpleNamespace(text=text, tokens=[head] + [' ' + part for part in rest], timestamps=times)


# Cross the live-insertion boundary with and without token timing. Once
# emitted, the preceding word can only supply context, never be sent again.
for timed_left in (True, False):
    for timed_right in (True, False):
        for before, expected in [('Проверим', 'наш'), ('Готово.', 'Наш')]:
            stitcher = DictationStitcher()
            first = decode(before + ' наш', [17.0, 18.4] if timed_left else [])
            second = decode('Наш навык.', [0.7, 1.6] if timed_right else [])
            stable = stitcher.append(first, 307200, 0, 24000)
            assert stable == (before if timed_left else '')
            tail = stitcher.append(second, 50000, 24000, 0)
            assert ' '.join(filter(None, (stable, tail))) == f'{before} {expected} навык.'

        # A supplied name can disambiguate a lowercase homonym. The spelling
        # pass must still have the final say, including multiword replacements.
        stitcher = DictationStitcher('Роман Иванов')
        first = decode('Пришёл роман', [17.0, 18.4] if timed_left else [])
        second = decode('Роман Иванов.', [0.7, 1.6] if timed_right else [])
        spelling = Spelling('Роман Иванов = Роман И')
        prefix = spelling.append(stitcher.append(first, 307200, 0, 24000), final=False)
        tail = stitcher.append(second, 50000, 24000, 0)
        assert tail.endswith('Роман Иванов.'), tail
        assert prefix + spelling.append(tail, final=True) == 'Пришёл Роман И.'

# An overlap may contain the entire opening word. Nothing has been
# committed yet, so the first capital still belongs to the dictation.
stitcher = DictationStitcher()
assert stitcher.append(decode('наш', [0.3]), 16000, 0, 16000) == ''
assert stitcher.append(decode('Наш навык.', [0.3, 1.1]), 32000, 16000, 0) == 'Наш навык.'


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
assert hint_lines('  Трелио\nтрелио\nГигаАМ :  ') == ('трелио', 'гигаам')
spelling = Spelling('пул = пулл\nпул реквест = pull request\npull request = каскад')
assert spelling.append('Проверь «пул', final=False) == 'Проверь «'
assert spelling.append('РЕКВЕСТ».', final=True) == 'pull request».'
assert Spelling('кот = $1').append('Кот, котик и кот.', final=True) == '$1, котик и $1.'
spelling = Spelling('пул реквест = pull request')
assert spelling.append('Это пул', final=False) == 'Это '
assert spelling.append('', final=True) == 'пул'
print('Dictation timestamp and spelling smoke passed.')
