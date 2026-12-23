"""Мобильная часть neural.py. При экспорте ниже добавляются правила из оригинала."""
from array import array
from functools import lru_cache
import json
import math
from pathlib import Path
import re
from struct import iter_unpack
from types import SimpleNamespace
from unicodedata import category

import _editor
import spoken
import structure

HERE = Path(__file__).resolve().parent
spec = json.loads((HERE / "spec.json").read_text())
vocab = spec["vocab"]
specials = re.compile("|".join(map(re.escape, spec["special"])))

def ideograph(n):
    return (0x4e00 <= n <= 0x9fff or 0x3400 <= n <= 0x4dbf or 0xf900 <= n <= 0xfaff
            or 0x20000 <= n <= 0x2a6df or 0x2a700 <= n <= 0x2b73f
            or 0x2b740 <= n <= 0x2b81f or 0x2b820 <= n <= 0x2ceaf
            or 0x2f800 <= n <= 0x2fa1f)

def pieces(text):
    """BertNormalizer и BertPreTokenizer с исходными смещениями Unicode.
    Регистр, ё и ударения остаются значимыми для словаря ruBERT-tiny2.
    """
    i, word = 0, []
    while i < len(text):
        token = specials.match(text, i)
        if token:
            if word:
                yield word
                word = []
            yield [(c, i+j) for j,c in enumerate(token.group())]
            i = token.end()
            continue
        c, n = text[i], ord(text[i])
        kind = category(c)
        i += 1
        if c in "\x00\ufffd" or (kind.startswith("C") and c not in "\n\r\t"):
            continue
        single = (kind.startswith("P") or 33 <= n <= 47 or 58 <= n <= 64
                  or 91 <= n <= 96 or 123 <= n <= 126 or ideograph(n))
        if c.isspace() or single:
            if word:
                yield word
                word = []
            if single:
                yield [(c, i-1)]
        else:
            word.append((c, i-1))
    if word:
        yield word

def wordpieces(group):
    # WordPiece выбирает самый длинный префикс. Если оставшийся суффикс
    # не представим, один UNK покрывает слово целиком, включая начало.
    word = "".join(c for c,_ in group)
    start, parts = 0, []
    while start < len(word) <= spec["max_chars"]:
        for end in range(len(word), start, -1):
            key = ("##" if start else "") + word[start:end]
            if key in vocab:
                parts.append((vocab[key], (group[start][1], group[end-1][1]+1)))
                start = end
                break
        else:
            break
    if start < len(word):
        return [(vocab["[UNK]"], (group[0][1], group[-1][1]+1))]
    return parts

def tokenizer():
    def tokenize(text, **options):
        ids, offsets = [vocab["[CLS]"]], [(0, 0)]
        for group in pieces(text):
            for index, span in wordpieces(group):
                ids.append(index)
                offsets.append(span)
        ids.append(vocab["[SEP]"])
        offsets.append((0, 0))
        return dict(input_ids=ids, offset_mapping=offsets)
    return tokenize

def restore(folder):
    # hybrid проверяет окно до вызова сети и для длинного текста сохраняет
    # полный результат первого этапа. Здесь не обрезаем вход самостоятельно.
    cfg = SimpleNamespace(max_position_embeddings=spec["limit"])
    return SimpleNamespace(encoder=SimpleNamespace(config=cfg)), spec["tags"]

def predictions(net, tags, texts, device="cpu", constrained=False):
    from decode import decode
    for text in texts:
        ids, loc, left, aux = encode(text)
        # Входы передаются компактными буферами без JSON и строковых команд.
        mode, edge, upper = _editor.run(
            *(array("q", row) for row in (ids, loc, left)),
            array("f", (x for row in aux for x in row)))
        logits = array("f", mode)
        kind = max(range(len(logits)), key=logits.__getitem__)
        confidence = 1 / sum(math.exp(x-logits[kind]) for x in logits)
        case = [int(b > a) for a,b in iter_unpack("ff", upper)]
        edges = [list(row) for row in iter_unpack(f"{len(tags)}f", edge)]
        if constrained:
            result = decode(text, tags, edges, case, kind)
        else:
            result = render(text, [tags[row.index(max(row))] for row in edges], case)
        yield dict(text=result, kind=kind, confidence=round(confidence, 4))

from formatter import END, WORD, may_skip, prepare, split

SPLITMARKS = ['', '.', ',', '?', '!', ':', ';', '—', '-', '«', '»', '…', '\n', '\n\n', '×']

SKIP = '<skip>'

def canonical(text):
    """Сохраняем структуру, которая уже известна до запуска сети.
    Для устных команд оставляем исходные слова в контексте. Вызов сети
    не должен лишать пользователя фразы при упоминании команды.
    """
    s = structure.repair(text.strip())
    s = structure.quantities(spoken.measures(s))
    if not re.search('новый абзац|конец списка|цитирую', s, re.I):
        s = prepare(s)
    return s

def encode(text):
    enc = tokenizer()(text, return_offsets_mapping=True, verbose=False)
    ids = enc['input_ids']
    offsets = enc['offset_mapping']
    matches = list(WORD.finditer(text))
    pos = []
    j = 1
    for m in matches:
        while j < len(ids) - 1 and offsets[j][1] <= m.start():
            j += 1
        pos.append(j)
    words, gaps = split(text)
    pos.append(len(ids) - 1)
    auxiliary = []
    previous = []
    for i, (w, g) in enumerate(zip(words, gaps)):
        idx = pos[i] - 1
        while idx > 0 and i and (offsets[idx][0] >= matches[i - 1].end()):
            idx -= 1
        previous.append(idx if i else 0)
        sym = g if '\n' in g else g.strip()
        auxiliary.append([float(sym == s) for s in SPLITMARKS] + [float(w[0].isupper()), float(w[0].isdigit()), float(w == END), float(i == 0), float(w.lower() == 'и'), float(':' in w), float(w.lower().endswith(('ть', 'ти', 'ться')))])
    return (ids, pos, previous, auxiliary)

def render(text, preds, upper):
    """Восстанавливаем текст копированием исходных слов.
    Разделительный союз можно убрать перед новым пунктом, но нельзя
    удалять «и» между определениями или частями одного названия.
    """
    words, gaps = split(text)
    output = []
    for i, (w, p, u) in enumerate(zip(words, preds, upper)):
        if p == SKIP:
            nxt = preds[i + 1] if i + 1 < len(preds) else ''
            if may_skip(i, words) and (w.lower() == 'в' or '\n' in nxt):
                continue
            p = gaps[i]
        if w == END:
            output.append(p.rstrip())
            continue
        if gaps[i].strip() == '×':
            p = ' × '
        if not output:
            p = p.lstrip()
        elif not p:
            p = ' '
        if u:
            w = w[0].upper() + w[1:]
        elif w[0].isupper() and (not w.isupper()) and (not any((c.isupper() for c in w[1:]))):
            w = w[0].lower() + w[1:]
        output.append(p + w)
    return ''.join(output).strip()
