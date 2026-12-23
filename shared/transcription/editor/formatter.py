"""Оформление локально, без зависимостей вне стандартной библиотеки Python 3.10+.

JSON содержит разреженные веса линейного CRF. На вход поступает только строка,
ни тип документа, ни границы групп, ни разметку из набора модель не получает.
"""
from pathlib import Path
import argparse
import json
import re
import structure
import spoken
from numbers_ru import normalize, choices, SMALL

MODEL = Path(__file__).with_name("model.json")
WORD = re.compile(r'\d{1,2}:\d{2}|\d+(?:[.,]\d+)+|[\w]+(?:[-’][\w]+)*|[%₽]', re.U)
ORDS = 'первое второе третье четвёртое пятое шестое седьмое восьмое девятое десятое'.split()
QUESTION = set('кто сколько что как где почему когда зачем какая какие какой куда чем чья почём'.split())
SPEECH = set('сказал сказала прошептала попросила передала написал написала написано объявила уточнил ответил сообщил предупредил предупредила гласит'.split())
GREET = set('привет здравствуйте здравствуй добрый доброе'.split())
END = "<end>"


WEEKDAYS = 'понедельник вторник среду четверг пятницу субботу воскресенье'.split()
# Только явная замена элемента тем же типом. «Нет, не бери» и «или»
# не означают, что предыдущее слово следует вычеркнуть.
REPAIRS = [
    re.compile(r'\b('+choices(SMALL)+r')[, ]+нет[, ]+('+choices(SMALL)+r')\b',re.I),
    re.compile(r'\b((?:в|во) '+choices(WEEKDAYS)+r')[, ]+нет[, ]+((?:в|во) '+choices(WEEKDAYS)+r')\b',re.I),
]


def prepare(text):
    """Заменяем только однозначные числовые конструкции и явные команды.

    Вопрос «что значит команда ...» и цитаты остаются обычными словами.
    На входе первая гипотеза GigaAM может уже содержать знаки и регистр.
    """
    text=text.strip()
    if not re.search(r'[«»"]',text):
        for correction in REPAIRS:
            text=correction.sub(lambda m:m[2],text)
    text=normalize(text)
    if not re.search(r'\b(команд\w*|фраз\w*|слова?|означает|значит)\b|[«»"]',text,re.I):
        text=re.sub(r'(?i)\bновый абзац\b[.,]?\s*','\n\n',text)
        text=re.sub(r'(?i)\bначни чек-лист\b[.,:]?\s*','☐ ',text)
        text=re.sub(r'(?i)\bконец списка\b[.,]?\s*','\n\n',text)
        text=re.sub(r'(?i)\bцитирую\b[,:]?\s*(.+?)[, ]+конец цитаты\b',r'«\1»',text)
    # Пара последовательных порядковых слов указывает на нумерацию.
    # Одиночное «первое» часто является частью обычного предложения.
    if re.search(r'\bпервое\b.+?\bвторое\b',text,re.I|re.S) and not re.search(
            r'первое\s+(?:и|или|место|число|впечатление|время|слово|блюдо|занятие)\b',text,re.I):
        pos=0
        for i,ordinal in enumerate(ORDS,1):
            m=re.search(r'\b'+ordinal.replace('ё','[её]')+r'\b\s*[—–-]?\s*',text[pos:],re.I)
            if not m:
                break
            text=text[:pos+m.start()]+str(i)+'. '+text[pos+m.end():]
            pos+=m.start()+len(str(i))+2
    return text


def split(text):
    words,spaces=[],[]
    prev=0
    for m in WORD.finditer(text):
        spaces.append(text[prev:m.start()])
        words.append(m[0])
        prev=m.end()
    return words+[END],spaces+[text[prev:]]


def kind(w):
    if w==END: return 'EOS'
    if ':' in w: return 'time'
    if w[:1].isdigit(): return 'num'
    if w in QUESTION: return 'ask'
    if w in SPEECH or re.fullmatch(structure.TALK,w): return 'say'
    if w in GREET: return 'hello'
    if w.endswith(('ть','ться','ти','чь')): return 'verb'
    if w in ('его','её','ему','им','их','он','она','они','оно','него','неё'): return 'pronoun'
    if w in ('всё','оба','обе','итого','все','вместе'): return 'total'
    if w in ('для','к','на','в','по','от','из','с','до','под','о','у','за'): return 'prep'
    return 'other'


def may_skip(i,ws):
    # Пропуск доступен только для разделительного союза и предлога у времени.
    # Даже ошибочная метка CRF не может выбросить имя, сумму или отрицание.
    return ws[i].lower()=='и' or (ws[i].lower()=='в' and i+1<len(ws) and ':' in ws[i+1])


def gold(text,target):
    """Строим метки из совпадающих слов. Произвольные перефразировки в такой
    постановке не представимы, поэтому не маскируем ошибку генератора."""
    ws,_=split(prepare(text))
    desired,gaps=split(target)
    out=[]
    j=0
    for i,w in enumerate(ws):
        if w.casefold()!=desired[j].casefold():
            if may_skip(i,ws):
                out.append('skip')
                continue
            raise ValueError((text,target,w,desired[j]))
        # Веса сериализуются с безопасными ASCII-именами признаков/классов.
        # Метка описывает пунктуацию перед словом и верхний регистр первой буквы.
        cap='U' if desired[j][0].isupper() else 'L'
        out.append(cap+gaps[j].encode().hex())
        j+=1
    if j!=len(desired):
        raise ValueError((text,target,'lost target'))
    return out


def features(ws,gaps):
    # Все признаки вычисляются заново по исходной строке и её соседям.
    # Форма и окончания дают сигнал и для слов, которых не было в обучении.
    low=[w.lower() for w in ws]
    tags=[kind(w) for w in low]
    marks=[g.strip() if '\n' not in g else 'break' for g in gaps]
    marks=[g.encode().hex() or 'none' for g in marks]
    caps=['U' if w[0].isupper() else 'L' for w in ws]
    common=['bias']
    for t in ['time','hello','say','ask','num','verb']:
        common.append('n'+t+str(min(tags.count(t),3)))
    for w in ('для','первый','ответ','вопрос','до','и','спасибо','уважением','что','не','дела','это','привет'):
        if w in low:
            common.append('has'+w+str(min(low.count(w),2)))
    for symbol in ('?','☐',':','—','«','\n'):
        c=sum(s.count(symbol) for s in gaps)
        if c: common.append('has'+symbol.encode().hex()+str(min(c,3)))
    ordered='1' in low and '2' in low
    if ordered: common.append('ordered')
    # Узнаваемые позиции в тексте. Эти признаки доступны при диктовке,
    # не требуют знания категории и используются только через обученные веса.
    verbs=[j for j,t in enumerate(tags) if t=='verb']
    addr=any(w in GREET or w in ('день','утро','вечер') for w in low[:4])
    repeated=low[0] in ('для','к','на','в','по') and low.count(low[0])==2
    if repeated: common.append('parallel')
    if addr: common.append('address')
    fields=sum(':' in s or '—' in s for s in gaps)>=2
    if fields: common.append('pairs')
    if len(verbs)>=2 and verbs[0]<=3 and not ordered:
        common.append('actions')
    signoffs=('с уважением','спасибо','заранее спасибо','с благодарностью',
              'до связи','до встречи','до вечера','увидимся','с наилучшими',
              'целую','с приветом','ваш','ваша','хорошего дня','буду благодар')
    suffixes=('всё это','оба ','обе ','и то и другое','все ','это всё','на этом',
              'таким образом','в итоге','в общем','и ещё','а теперь','кстати','ещё одна')
    if all(t=='none' for t in marks): common.append('bare')
    # Глобальные связи помогают отличить карточку, письмо и связную речь.
    # Условие проверяется на обычном входе после числовой нормализации.
    if low[0] in ('я','мы','они','он','она','мне','ты','вы','нужно','не','если'):
        common.append('proseStart')
    if verbs and verbs[0]==0: common.append('startsInf')
    if low[0]=='вопрос' and 'ответ' in low: common.append('dialog')
    if any(t=='say' for t in tags) and 'что' in low: common.append('perhapsIndirect')
    if '1' in low and '2' in low and len(verbs)>=2: common.append('ordActs')
    # Метка конца документа связана с контекстом всей фразы. Без этого
    # признака после цитаты или пояснения к делу легко потерять точку.
    context=[]
    if 'ordered' in common: context.append('list')
    if tags.count('time')>1: context.append('schedule')
    if addr and any(' '.join(low[j:j+3]).startswith(signoffs) for j in range(max(len(ws)-6,0),len(ws))):
        context.append('mail')
    if any(t=='say' for t in tags) and not 'что' in low: context.append('quote')
    if 'actions' in common or '☐' in gaps[0]: context.append('todo')
    if 'вопрос' in low and 'ответ' in low: context.append('qa')
    if tags.count('ask')>=2: context.append('dialogue')
    if any(w in ('см','кг','км','%','л','минут','рублей') for w in low) and 'num' in tags:
        context.append('quantity')
    if fields: context.append('fields')
    if repeated: context.append('repeat')
    if not context: context.append('default')
    n=len(ws)
    # Для законченной прозы конкурируют гипотезы «оставить как есть»
    # и «создать структуру». Связка темы и местоимения меняет их вес.
    if any(w in ('мы','ты','я','мне','тебе','нам','вы','они') for w in low): common.append('personal')
    if 'и' in low and repeated and low[low.index(low[0],1)-1]=='и': common.append('joinedTopics')
    if low.count('и')==2 and len(verbs)==0: common.append('twoGroups')
    if low[0] in ('как','можно','поможешь','зачем','что','когда','почему','кто'): common.append('questionFirst')
    if n>2 and low[1] in ('можешь','знаешь','помнишь','можно'): common.append('questionSecond')
    if re.search(r'\d',low[0]) and low[1].endswith(('я','а')): common.append('leadingDate')
    # После точки обстоятельство места чаще начинает другую тему, если
    # у этой фразы нет общей лексики с предыдущей. Признак заново
    # рассчитывается по самому тексту на каждом устройстве.
    stops=[i for i in range(1,n-1) if gaps[i].strip() in ('.','!','?')]
    for i in range(n):
        feat=common.copy()
        ahead=' '.join(low[i:i+4])
        if tags.count('ask')>=2 or 'сколько' in low:
            feat.append('pairStart'+str(low[i] in QUESTION or ahead.startswith('во сколько')))
            if i and tags[i-1]=='ask': feat.append('qVerb')
            if i and tags[i-1]=='verb': feat.append('qAfterVerb'+tags[i])
            if i and low[i-1] in ('сколько','чем','где','как'): feat.append('afterAsk')
        # Повторяющееся именное словосочетание перед прилагательным,
        # числом или предлогом часто означает новое поле карточки.
        if low[i].endswith(('ая','ое','ий','ая','ые','ый','ён','ен','ой')): feat.append('adjEnding')
        if i and low[i-1] in ('тип','номер','дата','место','форма','размер','вид','цвет','время','способ'):
            feat.append('keyExtension'+str(low[i].endswith(('и','я','а','ы')))+tags[i])
        if i and low[i] in ('чтобы','пока','если','но','когда','что','который','которые','которую'):
            feat.append('subClause'+marks[i])
        if i and low[i] in ('тогда','так','итого','вместе') and len(verbs)>1:
            feat.append('resultAfterActions'+marks[i])
        if i and low[i]=='не' and tags[i+1]=='verb': feat.append('negativeAction')
        if i and len(stops)>=2:
            feat.append('sentenceNo'+str(sum(j<=i for j in stops))+str(gaps[i].strip()=='.'))
        if i and tags[0]=='ask':
            feat.append('inQuestion'+str(i)+tags[i])
            if low[0] in ('где','куда','когда','сколько','зачем','почему','чем'):
                feat.append('answerCue'+low[0]+tags[i]+str(i>=2))
        if i and tags[i-1]=='say' and low[i] not in ('что','чтобы','где','если'):
            feat.append('directQuote')
        if i in stops:
            left={w[:4] for w in low[:i] if len(w)>4}
            right={w[:4] for w in low[i:i+10] if len(w)>4}
            place=low[i] in ('по','на','в','во','вдоль','у','к','за','около','рядом','под','сегодня')
            feat+=['newPlace'+str(place)+str(not bool(left & right)),
                   'topicPosition'+str(stops.index(i))+'_'+str(place)]
        if low[i] in ('в','у','после','к','завтра','вечером','сегодня','утром','на','через','под'):
            feat.append('possibleAnswer'+str(tags.count('ask'))+str(min(i,3)))
        for group in context:
            key='doc'+group
            feat.extend([key,key+tags[i],key+'gap'+marks[i],key+'start'+str(min(i,4)),
                         key+'end'+str(min(n-i,4)),key+'prev'+tags[i-1],key+'word'+low[i].replace(':','_')])
            if i and tags[i-1]=='say': feat.append(key+'said')
            if ahead.startswith(suffixes): feat.append(key+'total')
            if i+1<n: feat.append(key+'next'+tags[i+1])
        if i==n-1 and verbs:
            feat.extend(['finalDistance'+str(min(8,i-verbs[-1])),
                         'containsPronoun'+str('pronoun' in tags[verbs[-1]:]),
                         'afterSentence'+str(any(g.strip()=='.' for g in gaps[verbs[-1]:-1]))])
        if i and (gaps[i-1].strip() or gaps[i].strip()):
            feat.append('punctPair'+marks[i-1]+'.'+marks[i])
        if tags[i]=='verb':
            feat.append('verbCount'+str(min(len(verbs),4))+str(verbs[0]==0))
        if i and i in verbs and i>=2 and tags[i-1]=='prep':
            feat.append('afterPrepVerb')
        if i and tags[i-1]=='say':
            feat.append('afterSay'+str(low[i] in ('что','чтобы','как','где','когда')))
        if ahead.startswith(('кстати','тем временем','ещё одно','теперь о','а теперь','заодно','на этом','всё это','это всё')):
            feat.append('topicChange')
        if i and tags[i] in ('verb','ask','say'):
            feat.append('sentenceRole'+tags[i]+str(low[0] in ('я','мы','мысль','ты','не','если')))
        if i==n-1:
            for t in common:
                feat.append('endsWith'+t)
        if addr:
            if i>=n-6 and ahead.startswith(signoffs):
                feat.append('closing')
            if i==n-2:
                feat.append('possibleSignature')
            if i and low[i-1] in GREET|{'день','утро','вечер'}:
                feat.append('afterHello')
        if ordered and tags[i]=='pronoun':
            feat.append('orderedPronoun')
        if i and tags[i]=='verb' and tags[i-1]!='verb' and i in verbs:
            feat.append('actionStart'+str(verbs.index(i)))
        if ahead.startswith(suffixes):
            feat.append('discourse')
        if gaps[i].strip() in ('.','!','?'):
            feat.append('break'+tags[i])
        if ordered:
            if tags[i]=='num':
                feat.append('firstNo' if low[i]=='1' else 'nextNo')
            if i and tags[i-1]=='num':
                feat.append('afterNo')
        if i in verbs:
            feat.append('vpos'+str(min(verbs.index(i),2)))
            if verbs[0]<=3 and len(verbs)>1:
                feat.append('vord'+str(verbs.index(i))+str(ordered))
        if low[i]=='и' and i+1 in verbs:
            feat.append('verbLink')
        if repeated:
            dist=i-(low.index(low[0],1) if i>=low.index(low[0],1) else 0)
            feat.append('parallelDist'+str(min(dist,6)))
            if i and low[i]==low[0]:
                feat.append('repeatedPrep')
        if fields:
            feat.append('fieldMark'+marks[i])
        if i and low[i-1]=='и':
            feat.append('followingAnd'+str(repeated))
        feat.extend(['start'+str(min(i,5)), 'end'+str(min(n-i-1,4))])
        for offset in range(-2,3):
            j=i+offset
            if not 0<=j<n:
                continue
            a=str(offset)+'_'
            w=low[j]
            feat.extend([a+'w'+w.replace(':','_'),a+'k'+tags[j],a+'p'+marks[j],
                         a+'c'+caps[j],a+'s'+w[-2:].replace(':','_'),
                         a+'t'+w[-3:].replace(':','_')])
        if i:
            feat.extend(['kk'+tags[i-1]+tags[i], 'nk'+marks[i]+tags[i],
                         'pair'+low[i-1].replace(':','_')+'_'+low[i].replace(':','_')])
        if i+1<n:
            feat.extend(['kn'+tags[i]+tags[i+1], 'next'+marks[i+1]+tags[i]])
        if may_skip(i,ws):
            feat.append('optional')
        yield feat


def encode(text):
    ws,gaps=split(prepare(text))
    return list(features(ws,gaps))


def render(ws,gaps,labels):
    parts=[]
    # Два номера, уже распознанные как порядковые, позволяют проверить
    # разметку списка. Модель по-прежнему выбирает, где заканчивается
    # последний пункт и начинается заключительный абзац.
    ordered=any(w=='1' and gaps[i+1].lstrip().startswith('.') for i,w in enumerate(ws[:-1])) and '2' in ws
    next_no=1
    after_number=False
    for i,(word,label) in enumerate(zip(ws,labels)):
        if label=='skip':
            if may_skip(i,ws):
                continue
            label='L20'
        prefix=bytes.fromhex(label[1:]).decode()
        if word==END:
            if gaps[i].strip() in ('?', '!') and not ordered and '»' not in prefix:
                prefix=gaps[i].strip()
            parts.append(prefix.rstrip())
            continue
        if ordered and word==str(next_no) and gaps[i+1].lstrip().startswith('.'):
            prefix=(':\n' if parts else '') if next_no==1 else '.\n'
            next_no+=1
            after_number=True
        elif after_number:
            prefix='. '
            label='U'
            after_number=False
        elif i and gaps[i].strip()=='×':
            prefix=' × '
        elif i and word[0].isdigit() and ws[i-1][-1].isdigit() and not gaps[i].strip():
            # Пробелы внутри групп цифр (например, «1 500») не границы фраз.
            prefix=gaps[i]
        elif gaps[i].strip() in ('.','!','?') and not prefix.strip() and '\n' not in prefix:
            prefix=gaps[i].strip()+' '
            label='U'
        if '\n\n' in gaps[i] and parts and '\n' not in prefix:
            # Не теряем явно продиктованную границу абзаца.
            prefix=prefix.rstrip()+'\n\n'
            label='U'
        if label[0]=='U':
            word=word[0].upper()+word[1:]
        elif word[0].isupper() and not word.isupper() and prefix.strip() in ('—','◦','☐'):
            # Имена сохраняются. Для строчной буквы после тире есть сигнал
            # только у инфинитива в расписании.
            if kind(word.lower())=='verb' and prefix.strip()=='—':
                word=word[0].lower()+word[1:]
        if parts and not prefix:
            prefix=' '
        parts.extend([prefix,word])
    return ''.join(parts).strip()


class Formatter:
    def __init__(self,path=MODEL):
        self.data=json.loads(Path(path).read_text(encoding='utf-8'))

    def predict(self,x):
        """Витерби в логарифмах. Для каждого предыдущего класса храним оценку
        лучшего пути. Нулевые веса отсутствующих признаков не материализуем."""
        labels=self.data['labels']
        state=self.data['state']
        trans=self.data['trans']
        n=len(labels)
        prev=None
        back=[]
        for feats in x:
            scores=[0.0]*n
            for name in feats:
                for j,value in state.get(name,()):
                    scores[j]+=value
            if prev is not None:
                trace=[]
                for j,col in enumerate(trans):
                    options=[s+t for s,t in zip(prev,col)]
                    best=max(options)
                    trace.append(options.index(best))
                    scores[j]+=best
                back.append(trace)
            prev=scores
        index=prev.index(max(prev))
        path=[labels[index]]
        for step in reversed(back):
            index=step[index]
            path.append(labels[index])
        return path[::-1]

    def __call__(self,text,*,guard=True):
        if not guard or not text.strip() or re.search(r'://|@|[☐•◦]|\n',text):
            return self._format(text,guard=guard)
        normalized=spoken.measures(text.strip())
        ready=spoken.explicit(normalized)
        if ready is not None:
            return ready
        return spoken.finish(normalized,self._format(normalized))

    def _format(self,text,*,guard=True):
        # Уже размеченный документ, ссылки и почта содержат значимые символы,
        # которые нельзя безопасно пересобрать как устную фразу.
        if not text.strip() or re.search(r'://|@|[☐•◦]|\n\n',text):
            return text
        if re.search(r'(?<!\d)\+?\d{1,4}(?:[ ()-]+\d{2,4}){2,}(?!\d)',text):
            return text
        # Короткие приветствия без подписи модель иногда принимала за
        # карточку с полями и теряла восклицательный знак. Готовую реплику
        # «приветствие! одно предложение» можно вернуть без изменений.
        if re.fullmatch(r'[^.!?]*\b(?:привет|здравствуй(?:те)?|добрый (?:день|вечер)|доброе утро)\b[^.!?]*!\s+[^.!?\n]+[.?…!]',text,re.I):
            return text
        if guard:
            if '\n' in text: return text
            edited=structure.repair(text.strip())
            # Сохраняем уже набранную пунктуацию, если нет явной смены структуры.
            prepared=structure.quantities(edited)
            parsed=structure.explicit(prepared)
            if parsed: return parsed
            if structure.preserve(edited):
                if prepared==edited: return edited
                return prepared
            text=prepared
        ws,gaps=split(prepare(text))
        if len(ws)==1:
            return text
        result=render(ws,gaps,self.predict(features(ws,gaps)))
        if not guard: return result
        # Модель иногда проводит кавычки через слова автора. Уточняем
        # конец прямой речи только при видимом тире и глаголе речи.
        if result.startswith('«') and result.count('«')==1 and '»' not in result.split(' — ')[0]:
            match=re.fullmatch(r'«(.+?)([,!?]) — ('+structure.TALK+r' .+?)»?\.?',result,re.I)
            if match:
                end='», ' if match[2]==',' else match[2]+'» '
                result='«'+match[1]+end+'— '+match[3]+'.'
        if result.count('«')!=result.count('»'):
            # Открытая кавычка без закрывающей – неполная разметка.
            if result.count('«')==1 and '»' not in result and not result.endswith('?'):
                result=result.rstrip('.')+'».'
            else: return text
        if re.search(r'(?m)^\d+\. ',result):
            # Начало итога надёжнее отдельной точки после имени предмета.
            last=result.rfind('\n')
            if re.match(r'\d+\. ',result[last+1:]):
                result=result[:last+1]+re.sub(r'(?<=\.) +(?='+structure.SUM+r')','\n\n',result[last+1:],flags=re.I)
        checked=structure.check_proposal(text,result)
        return structure.faithful(prepare(text),checked) or structure.sentence(text)


if __name__=='__main__':
    p=argparse.ArgumentParser()
    p.add_argument('text',help="Русская диктовка после распознавания")
    print(Formatter()(p.parse_args().text))
