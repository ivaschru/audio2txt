"""Совместимый с plain text декодер. Обученные оценки выбирают границы,
а грамматика задаёт допустимый порядок элементов внутри одного документа.
Например, после новой подписи анкеты должно быть значение. Два заголовка
подряд оставили бы пользователя с пустым полем.
"""
import re
from formatter import split, END
from neural import SKIP, render
from structure import cap, SUM
from spoken import punctuation


def sentence_case(s):
    # Решение о точке важнее локального регистра. Не меняем букву
    # после точки внутри числа, времени или сокращения.
    return re.sub(r'(^|\n(?:  ◦ |[•☐] )?|[.!?] |: «|(?:Вопрос|Ответ): )([а-яё])',
                  lambda m:m[1]+m[2].upper(),s)


def grammar(x,tags,edge,upper,kind):
    """Метки – префиксы следующего слова, в том числе пустого конца.
    Конечный автомат по состояниям разметки, в каждом состоянии хранится
    только лучший путь. Усиление уже проставленных границ сохраняет работу
    распознавателя, когда рядом со знаком уверенность сети невелика.
    """
    ws,gs=split(x)
    choices={p:i for i,p in enumerate(tags)}
    def options(i,state):
        w=ws[i].lower()
        if kind==6:  # Ключ, двоеточие, затем значение. Разрывы только перед ключом.
            if i==0:
                yield '',0,0
            elif ws[i]==END:
                if state==1: yield '',1,0
            else:
                punct=gs[i].strip()
                yield ' ',state,0
                if not state:
                    yield ': ',1,4 if punct==':' else 0
                else:
                    yield '\n',0,3 if punct in (';',',','.') else 0
                    if punct==',': yield ', ',1,0
        elif kind==5:
            if i==0:
                yield '• ',0,0
            elif ws[i]==END:
                if state==1: yield '',1,0
            else:
                punct=gs[i].strip()
                if state!=2:
                    yield ' ',state,0
                    if state==1 and w=='и': yield SKIP,2,0
                    if state==1:
                        yield '\n• ',0,3 if punct in (';','.') else 0
                        if punct==',': yield ', ',1,0
                if ws[i-1].lower() not in ('или','либо','и','не','с','для','в','на','без','под','к','от','из') or state==2:
                    if w not in ('или','и','если','либо','но'):
                        yield '\n  ◦ ',1,4 if punct==':' else 0
        elif kind==7:
            # Применяется только при отсутствии произнесённых меток.
            if i==0:
                yield 'Вопрос: ',0,0
            elif ws[i]==END:
                if state==1: yield '.',1,0
            else:
                punct=gs[i].strip()
                yield ' ',state,0
                yield ', ',state,3 if punct==',' else 0
                if state==0:
                    yield '?\nОтвет: ',1,7 if punct=='?' else 0
                else:
                    yield '.\n\nВопрос: ',0,5 if punct=='.' else 0
    paths={0:(0,[])}
    for i,w in enumerate(ws):
        nxt={}
        for state,(score,marks) in paths.items():
            for p,to,bonus in options(i,state):
                if p not in choices: continue
                value=score+edge[i][choices[p]]+bonus
                if to not in nxt or value>nxt[to][0]: nxt[to]=(value,marks+[p])
        paths=nxt
    if not paths: return
    marks=max(paths.values())[1]
    return sentence_case(render(x,marks,upper))


def decode(x,tags,edge,upper,kind):
    ws,gs=split(x)
    if kind in (5,6) or (kind==7 and not re.search(r'\b(?:вопрос|ответ)\b',x,re.I)):
        constrained=grammar(x,tags,edge,upper,kind)
        if constrained: return punctuation(constrained)
    marks=[tags[max(range(len(row)),key=row.__getitem__)] for row in edge]
    for i,(w,g) in enumerate(zip(ws,gs)):
        # Оставляем исходные запятые и двоеточия внутри предложений.
        if i and w!=END and g.strip() in (',',':',';') and marks[i]==' ' and kind in (1,2,8,10):
            marks[i]=g.strip()+' '
        if w!=END and i>0 and w[0].isupper() and not gs[i-1].endswith('\n') and not re.search(r'[.!?]\s*$',g):
            upper[i]=1
        if kind==2 and i and g.strip() in ('.','?','!'):
            marks[i]=g.strip()+('\n\n' if '\n\n' in marks[i] else ' ')
        if kind==8 and w==END and marks.count('«')+marks.count(': «')==1:
            if not any('»' in p for p in marks):
                marks[i]='?»' if re.search(r'\b(?:спросил[аи]?|поинтересовал[а-я]+)\b',x,re.I) or x.endswith('?') else '».'
            elif any('»' in p for p in marks[:i]) and '»' in marks[i]: marks[i]='.'
    out=sentence_case(render(x,marks,upper))
    if kind==10:
        # Произнесённый порядковый номер – явный разделитель.
        out=re.sub(r'(?m)^(\d+)\. ([а-яё])',lambda m:m[1]+'. '+m[2].upper(),out)
    if kind in (4,5):
        out=re.sub(r' и\n(?=  ◦ |☐ |• )','\n',out)
    if kind==8 and re.search(r'\b(?:спросил[аи]?|поинтересовал[а-я]+)\b',x,re.I):
        out=re.sub('»\\.$','?»',out) if not out.endswith(('!»','?»')) and ': «' in out else out
    return punctuation(out)
