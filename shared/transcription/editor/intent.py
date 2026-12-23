"""Контекстный классификатор для неоднозначного «новый абзац».

В приложение переносим линейную функцию оценки и её веса. Генерация
учебных примеров и подбор весов выполняются отдельно, только на Mac.
"""
import json
import math
import re
from collections import defaultdict
from functools import cache
from pathlib import Path

HERE=Path(__file__).resolve().parent
MODEL=HERE/'intent.json'
PATTERN=re.compile(r'\bновый абзац\b',re.I)


def pairs(stage):
    source=HERE.parents[1]/'sources'/f'sol-{stage}.json'
    for batch,part in json.loads(source.read_text()).items():
        for i,row in enumerate(part['pairs'],1):
            # У каждого учебного примера ровно одно вхождение, и один ответ.
            # Нельзя обучать модель на фразе с противоречивой меткой.
            t=row['input']
            hits=list(PATTERN.finditer(t))
            positive=row['scenario']==1
            if len(hits)!=1 or (positive and ('\n\n' not in row['target'] or PATTERN.search(row['target']))) or (
                    not positive and (row['scenario']!=2 or row['target']!=t)):
                raise ValueError(f'Проверить разметку {batch}-{i}')
            yield f'{batch}-{i}',t,hits[0],positive


def features(t,m):
    # Разбираем контекст локально. Например, упоминание слова «абзац» в
    # начале сообщения ничего не говорит о второй команде в конце.
    left=t[:m.start()].rstrip()
    right=t[m.end():].lstrip()
    previous=re.findall(r'\w+',left)[::-1]
    following=re.findall(r'\w+',right)
    yield 'bias'
    # Наличие знака с одной стороны само по себе ненадёжно. Если
    # следующий фрагмент начинается со строчной после точки, возможен
    # случай «Закрыли отчёт. Новый абзац выглядит ...».
    if left.endswith(('.', '!', '?')) and right[:1].islower(): yield 'lowerAfterStop'
    if right and right[0].isupper() and left.endswith(('.', '!', '?')): yield 'startsNewThought'
    if re.search(r'\b(?:где|почему|зачем|который|этот|какой|каждый|весь|ещё один)\b[^.!?]*$',left,re.I):
        yield 'reference'
    if re.match(r'(?:есть|бы[лт]|получил|показ|видн|выгляд|будет|содерж|начин|появил|понят|нужен|хорош|очень|кажется|лучше|совсем)',right,re.I):
        yield 'subject'
    if previous and re.search(r'(?:й|нь|шь|йте|ить|еть|ать|н[аы]й|о[йг]|из|под|про|на)$',previous[0],re.I):
        yield 'possibleObject'
    if left.endswith(('.', '!', '?', '…')): yield 'stop'
    if right.startswith(('.', ':', ',')): yield 'pause'
    if following and following[0][0].isupper(): yield 'capital'
    for side,words in (('L',previous),('R',following)):
        if len(words)<2: yield side+'short'
        for i,w in enumerate(words[:2]):
            key=side+str(i)
            w=w.lower().replace('ё','е')
            yield key+'='+w
            if len(w)>3:
                yield key+'~'+w[-2:]
                yield key+'^'+w[:3]
        if words and words[0].lower() in 'в на за с под про о об от для из по между через к у'.split():
            yield side+'prep'
        if any(w.lower()=='не' for w in words[:2]): yield side+'negation'


def score(weights,keys):
    return sum(weights.get(k,0.0) for k in keys)


@cache
def weights():
    return json.loads(MODEL.read_text())['weights']


def is_command(t,m):
    # На краях фразы разделять нечего. Отрицание или явный глагол
    # редактирования перед «новый абзац» относятся к содержанию просьбы.
    left=t[:m.start()].rstrip()
    if not left or not t[m.end():].strip(' ,.!?:'): return False
    if re.search(r'\b(?:начинай|вставляй|добавляй|делай|начинать|вставлять|добавлять|делать|удали|перенеси|выдели|вставь|создай|создавай)$',left,re.I):
        return False
    # Ложная команда удаляет слова. Сохраняем их при слабой уверенности.
    right=t[m.end():].lstrip()
    if re.search(r'\b(?:глянь|взгляни|проверь|посмотри|прочти|прочитай|перечитай|покажи|подчеркни|найди|отметь|обсудим|сравни|исправь|внеси|видишь|(?:увид|замет|прочит|выдел|добав|обнаруж|встав|перенес)(?:ил|ал|ел|ли|или|али|ели|ла|ила|ала|ела|ли)|куда|который|про|под|за|любой|твой|мой|сам|каждый)$',left,re.I):
        return False
    # Сказуемое сразу после упоминания, например «новый абзац
    # видно лучше». При выраженной границе новой мысли важен регистр.
    if re.match(r'(?:есть|имеется|видно|выглядит|занимает|служит|получился|помогает|напечатан|выделен|выделяется|предназначен)\b',right):
        return False
    if left.endswith(('.', '!', '?')) and re.match(r'(?:есть|стоит|снова|тут|всего|теперь|уже|появился|смещён|нужен|выглядит|идёт|лучше|виден|начинается|отмечен|отделён|напечатан|выделен|служит)\b',right):
        return False
    if not left.endswith(('.', '!', '?')) and re.search(r'\b(?:почему|зачем|куда|откуда|кто|где)\b[^.!?]*$',left,re.I):
        # Вопрос о тексте без границы между двумя высказываниями.
        return False
    return score(weights(),features(t,m))>0.2


def fit():
    # Детерминированная логистическая регрессия с L2-регуляризацией.
    # В градиенте нет проверочных примеров и подсказок от редактора.
    x=[]
    from itertools import chain
    for _,t,m,y in chain(pairs('commands'),pairs('context')):
        x.append((tuple(features(t,m)),y))
        # Распознаватель может не поставить точку или не восстановить регистр.
        # У смешанной выборки длина фразы коррелирует с меткой. Варианты
        # коротких команд учат не путать две короткие фразы с упоминанием.
        raw=re.sub('[.,!?:;…]','',t.lower())
        if raw!=t: x.append((tuple(features(raw,PATTERN.search(raw))),y))
        if y:
            before,after=PATTERN.split(raw)
            short=' '.join(before.split()[-2:]+['новый','абзац']+after.split()[:2])
            x.append((tuple(features(short,PATTERN.search(short))),y))
    w=defaultdict(float)
    for _ in range(300):
        g=defaultdict(float)
        for keys,y in x:
            residual=y-1/(1+math.exp(-score(w,keys)))
            for k in keys: g[k]+=residual
        for k,v in g.items():
            w[k]+=0.02*(v-0.65*w[k])
    model={'n':len(x),'weights':{k:round(v,6) for k,v in sorted(w.items())}}
    MODEL.write_text(json.dumps(model,ensure_ascii=False,indent=2)+'\n')
    weights.cache_clear()
    print('Примеров для классификатора',len(x))


if __name__=='__main__':
    fit()
