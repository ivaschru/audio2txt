"""Feed the same Sherpa decodes to the desktop and phone implementations."""
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'macos/Resources'))
from dictation_stitch import DictationStitcher


def result(text, *timestamps):
    first, *rest = text.split()
    return dict(text=text, tokens=[first] + [' ' + word for word in rest], timestamps=timestamps)


cases = []


def check(expected, first, second, hints='', overlap=24000):
    # The first window ends at 19.2 s (pause) or 21.5 s (continuous).
    # Check every committed prefix too: a correct total may hide a duplicate
    # or a premature insertion that the desktop can no longer retract.
    end = 307200 if overlap == 24000 else 344000
    blocks = [dict(start=0, end=end, leading=0, trailing=overlap),
              dict(start=end - overlap, end=end + (16000 if second else 0), leading=overlap, trailing=0)]
    stitch = DictationStitcher(hints)
    outputs = [stitch.append(SimpleNamespace(**raw) if raw else None,
                             b['end'] - b['start'], b['leading'], b['trailing'])
               for b, raw in zip(blocks, (first, second))]
    assert ' '.join(filter(None, outputs)) == expected, (expected, outputs)
    cases.append(dict(blocks=blocks, results=[first, second], hints=hints, outputs=outputs))


check('Это не поддерживает наш навык —',
      result('Это не поддерживает наш навык.', 17.2, 17.44, 17.64, 18.44, 18.72),
      result('Наш навык —', .8, 1.08, 1.84))
for before, left, right, expected, hints in [
    ('Проверим', 'наш.', 'Наш,', 'наш,', ''),
    ('Готово.', 'наш', 'Наш', 'Наш', ''),
    ('Верно?»', 'он', 'Он', 'Он', ''),
    ('Стоп!', 'мы', 'Мы', 'Мы', ''),
    ('Позже…', 'она', 'Она', 'Она', ''),
    ('Звони', 'Анне', 'анне.', 'Анне.', ''),
    ('Пришёл', 'роман', 'Роман', 'Роман', 'Роман Иванов'),
    ('Открой', 'Telegram', 'Telegram', 'Telegram', ''),
    ('Открой', 'youtube', 'YouTube', 'YouTube', ''),
    ('Выбери', 'мгу', 'МГУ', 'МГУ', ''),
]:
    for a in ((17, 18.4), ()):
        for b in ((.7,), ()):
            check(before + ' ' + expected, result(before + ' ' + left, *a), result(right, *b), hints)

check('Иван. Мы', result('Иван. Мы', 19.1, 19.8), result('Иван, мы', .6, 1.3), overlap=48000)
check('Да, да. Дальше.', result('Да, да.', 19.76, 19.96),
      result('Да, да. Дальше.', 1.28, 1.48, 1.88), overlap=48000)
check('До важное конца', result('До конца', 18.9, 20.4),
      result('важное конца', .9, 1.9), overlap=48000)
check('До середины конца.', result('До середины конца.', 18.2, 19.6, 20.6), None, overlap=48000)
# Subwords include an independently timestamped full stop. A malformed
# timestamp list on the second pass exercises text-only reconciliation.
check('Проверим наш навык.', dict(text='Проверим наш.', tokens=['Про', 'верим', ' наш', '.'],
                                  timestamps=[16.8, 17, 18.4, 19.1]), result('Наш навык.', .7))

subprocess.run(['node', str(Path(__file__).with_suffix('.cjs'))], input=json.dumps(cases),
               text=True, check=True)
print(f'Desktop/mobile dictation parity passed ({len(cases)} joins).')
