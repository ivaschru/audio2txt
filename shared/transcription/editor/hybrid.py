"""Локальный редактор для одной диктовки. Никаких вызовов сервиса:
к моменту первого запуска предобученный словарь должен быть на устройстве.
"""
import argparse
import re
from decode import sentence_case
from formatter import Formatter, split
from neural import HERE, canonical, encode, predictions, restore
from spoken_values import schedule, values, HOURS
from spoken import BREAK, TOPIC, punctuation
from structure import cap, sentence, SUM, TALK, repair


def join_paragraphs(source,proposal):
    # При готовой пунктуации переносим только границу темы, не заменяем
    # двоеточия и запятые, не меняем регистр внутри предложений.
    words,marks=split(source)
    other,gaps=split(proposal)
    if len(words)!=len(other): return proposal
    if source[:1].isupper() and source.endswith(('.','?','!')) and re.search(r'[.!?] ',source):
        choices=[i for i,g in enumerate(marks) if i<len(words)-1 and g.strip() in ('.','!','?') and '\n\n' in gaps[i]]
        if len(choices)>1 and len(re.findall(r'[.!?] ',source))==3:
            # Сохраняем примыкающее пояснение. При равной уверенности
            # берём границу между парами предложений, если рядом
            # со вторым или четвёртым есть местоименная отсылка.
            idx=[i for i,g in enumerate(marks) if i<len(words)-1 and g.strip() in ('.','!','?')]
            if len(idx)==3 and idx[1] in choices and words[idx[1]].lower() in ('на','в','за','теперь','дома','у','про','отдельно','завтра'):
                choices=[idx[1]]
            if len(idx)==3 and idx[1] in choices and re.search(r'\b(?:его|её|он[аи]?|их|уже|там|них|них|это|на каждом|этот|этом)\b',source,re.I):
                choices=[idx[1]]
        if len(choices)>1 and len(re.findall(r'[.!?] ',source))==2:
            # При трёх коротких фразах модель иногда ставит две
            # границы. Новое обстоятельство места или даты сильнее,
            # чем отсылка к предыдущему предложению.
            starts=[i for i in choices if words[i].lower() in ('дома','завтра','вчера','кстати','на','к','в','для','про','отдельно','вечером','утром','сегодня')]
            if starts: choices=[starts[-1]]
        if not choices: return source
        # Ссылка на предыдущую мысль – признак продолжения темы.
        for i in choices:
            if words[i].lower() in ('это','его','её','их','он','она','они','теперь','поэтому','так','там','здесь') and len(choices)>1: continue
            marks[i]=marks[i].rstrip()+'\n\n'
        return ''.join(g+w for g,w in zip(marks,words[:-1]))+marks[-1]
    return sentence_case(proposal)


def dialog(s):
    # Явную смену «вопрос – ответ» в уже распознанной речи достаточно
    # обозначить метками, сохраняя оригинальные слова и запятые.
    chunks=re.split(r'(?<=\?)\s+',s)
    if not 2<=len(chunks)<=4 or not s.endswith(('.','!')): return
    pairs=[]
    q=chunks[0]
    for i,chunk in enumerate(chunks[1:]):
        a=chunk
        if i<len(chunks)-2:
            parts=re.split(r'(?<=[.!]) +',a,maxsplit=1)
            if len(parts)!=2: return
            a,nxt=parts
        q=re.sub(r'^вопрос[.,:—– -]+','',q,flags=re.I)
        a=re.sub(r'^(?:[—–-] )?(?:ответ[.,:—– -]+)?','',a,flags=re.I)
        if not a or not q: return
        pairs.append('Вопрос: '+cap(q)+'\nОтвет: '+cap(a))
        if i<len(chunks)-2: q=nxt
    return punctuation('\n\n'.join(pairs))


def intact(source,proposed):
    """Форма документа не должна менять произнесённые факты.
    Сверяем последовательность слов после преобразования единиц.
    Заголовок ответа может быть добавлен только как метка строки.
    """
    def sequence(t):
        t=re.sub(r'(?im)^(?:вопрос|ответ): +','',t)
        return [w.casefold() for w in split(t)[0] if w.casefold()!='и']
    return sequence(source)==sequence(proposed) and proposed.count('«')==proposed.count('»')


def choose(raw,x,old,p):
    # Аргументы включают только фактический вход и два локальных
    # предсказания. Тип из размеченной выборки редактору неизвестен.
    k,y,prob=p['kind'],p['text'],p['confidence']
    if BREAK.search(raw) or TOPIC.search(raw):
        if '\n\n' in old or BREAK.search(raw) and len(re.findall('[.!?] ',raw))<2: return old
    if re.search(r'\bпервое (?:из|место|блюдо|и|слово|или|впечатление|время)\b',raw,re.I): return old
    if 'конец списка' in raw.lower() or 'цитирую' in raw.lower(): return old
    if raw.count(': ')>=2 and old.count('• ')==raw.count(': ') and '  ◦ ' in old:
        if ' и ' in raw and not re.search(r'(?m)◦ (?:Если|Или|И |Но |А |Не$)',old): return old
    if raw.startswith(('«','"')) and raw.count('«')>1: return old
    if re.search(r'(?m)^1\. ',old) and re.search(r'\bпервое\b.+\bвторое\b',raw,re.I) and '—' in raw: return old
    if re.search(r'\? [—–-] (?!ответ\b)',x,re.I) and '«' in old: return old
    if old.count('• ')>=2 and old.count('  ◦ ')>=4 and re.search(r'\bдля \w+ .+ для \w+ ',x,re.I) and not re.search('[,:]',x): return old
    if (k==7 and prob>.65 or re.match(r'^(?:когда|как|кому|кто|куда|зачем|почему|где|сколько|что|какой)\b[^?!]*\? [^?]+[.!]$',x,re.I)) and not re.search(r'\b'+TALK+r'\b',raw,re.I):
        direct=dialog(x)
        if direct: return direct
    if k==1 and prob>.7 and y.count('\n\n')==2 and ',\n' in y and intact(x,y):
        if ',\n' in old and re.search(r'[.!?] ',x) and old.count('\n\n')==2:
            return old
        return y
    if k==2 and prob>.75 and '\n\n' in y and intact(x,y):
        return join_paragraphs(x,y)
    if k==5 and prob>.60 and y.count('• ')>=2 and intact(x,y):
        if x.count(': ')>=2 and old.count('• ')==x.count(': '):
            # Вложенный список с явными разделителями уже разбит
            # надёжнее, чем свободное перечисление без знаков.
            if not re.search(r'(?m)◦ (?:Если|Или|И |Но |А |Не$)',old): return old
        return y
    if old.count('• ')>=2 and old.count('• ')==raw.count(': ') and '  ◦ ' in old and not re.search(r'(?m)◦ (?:Если|Или|И |Но |А |Не$)',old): return old
    if k==6 and prob>.66 and len(y.splitlines())>=3 and intact(x,y):
        if '«' in x and '«' in old: return old
        if x.count(': ')>=3 and old.count('\n')>=2: return old
        # Восстанавливаем распространённые имена собственные после
        # поля. Составные коды при этом остаются в исходном регистре.
        y=re.sub(r'(?m)^((?:Город|Кличка|Имя|Фамилия|Модель|Сорт|Название|Получатель|Заказчик|Марка|Отправитель)(?: [а-яё]+)?: )([а-яё])',
                 lambda m:m[1]+m[2].upper(),y)
        if re.search(r'\bдом \w+$',x,re.I) and old.endswith(tuple('0123456789')): return old
        return y
    if k==4 and prob>.65 and y.count('☐ ')>=2 and intact(x,y):
        if ':\n☐' in old or ';' in x and old.count('☐')>y.count('☐'): return old
        return y
    if k==10 and '1. ' in x and '2. ' in x:
        if re.search(r'(?m)^1\. ',old) and re.search(r'[.!?] |—',raw): return old
        if intact(x,y) and re.search(r'(?m)^1\. ',y) and '\n2. ' in y:
            return re.sub(r'(?<=\.) +(?='+SUM+r')','\n\n',y,flags=re.I)
    if k==7 and prob>.7 and y.startswith('Вопрос: ') and '\nОтвет: ' in y:
        if re.search(r'\b(?:вопрос|ответ)\b',x,re.I) and 'Ответ: ' in old: return old
        if old.count('Ответ: ')>y.count('Ответ: '): return old
        if intact(x,y): return y
    if re.search(r'\b(?:ответил[аои]?|спросил[аои]?|добавил[аои]?|уточнил[аои]?|напомнил[аои]?)\b',raw,re.I) and '«' not in raw:
        quoted=re.fullmatch(r'(.+[.!?] [^.!?]{1,38}\b(?:ответил[аои]?|спросил[аои]?|добавил[аои]?|уточнил[аои]?|напомнил[аои]?))(?:: | (?=(?:я|мы|ты|вы) ))([^.!?]+)([.!?])',raw,flags=re.I)
        if quoted:
            lead=re.sub(r'\b('+TALK+r') что ',r'\1, что ',quoted[1],flags=re.I)
            return lead+': «'+cap(quoted[2])+('».' if quoted[3]=='.' else quoted[3]+'»')
    if k==8 and '«' in y and intact(x,y):
        if '«' in x or re.search(r'[, ]что ',x) and not re.search(r'[, ]и (?:добав|уточн|спрос)',x): return old
        if '«' in old and old.count('«')==old.count('»') and old!=x:
            if '?' in old and '?' not in y and not re.search(r'\b(?:спрос|поинтерес|уточн)|\?',x,re.I): return y
            if not re.search(r'\b(?:что|так как|потому что)\b',x,re.I): return old
        return y
    if k in (0,3,6) and ':' in old and '\n' in old and re.search(r'\b\d\d\.\d\d\.\d{4}\b',x):
        return sentence(x)
    return old


def refine(raw,s):
    """Частые противоречия между морфологией и отдельной меткой.
    Условия и отрицания остаются частью своего пункта, слова автора
    выносим за пределы кавычек. В готовые адреса и обычные короткие
    фразы никаких служебных заголовков не добавляем.
    """
    if s==raw: return s
    s=re.sub(r'(?m)^☐ И\n(?=☐ )','',s)
    s=re.sub(r'(?<=\w) даже если ', ', даже если ',s)
    s=re.sub(r'(?m)^Ответ: [—–-] (.)',lambda m:'Ответ: '+m[1].upper(),s)
    s=re.sub(r'Уточнил([аи]?): «((?:Вы|Ты|Кто|Куда|Где|Почему|Как|Когда|Сколько|Нужн\w+|Можно|Есть|Мы|Будет) [^»?!]+)»\.',r'Уточнил\1: «\2?»',s)
    s=re.sub(r'(\bуточнил[аи]?): «((?:Вы|Ты|Кто|Куда|Где|Почему|Как|Когда|Сколько|Нужн\w+|Можно|Есть|Мы|Будет) [^»?!]+)»\.',r'\1: «\2?»',s)
    s=re.sub(r'», — ('+SAID+r' [А-ЯЁ][а-яё-]+), (если|пока|когда|чтобы|даже если|так как) (.+)\.$',r', — \1, — \2 \3».',s)
    if s!=raw:
        s=re.sub(r'\b(не|ни|для|под|на|без|или), (?=\w)',r'\1 ',s,flags=re.I)
    s=re.sub(r'\b(объяснил[аи]?|рассказал[аи]?|ответил[аи]?|предупредил[аи]?|заметил[аи]?|признал(?:ся|ась)|пояснил[аи]?|сказал[аи]?|решил[аи]?|сообщил[аи]?) что ',r'\1, что ',s,flags=re.I)
    s=re.sub(r'(?<!только)(?<!даже)(?<=\w) если (?!бы\b)',', если ',s)
    s=re.sub(r'(?<=\w) (?=а (?:не|мы|я|он[аи]?|ты|затем|после|вы|теперь) )',', ',s)
    s=re.sub(r'\b([Сс]просил[аи]?|[Пп]оинтересовал(?:ся|ась)): «([^»!?]+)»\.',r'\1: «\2?»',s)
    if s.startswith('«') and s.count(' — ')==2 and s.count('»')==1 and '», — ' in s:
        s=s.replace('», — ',', — ',1).rstrip('.')+'».'
    if s.startswith('«') and s.count(' — ')==1:
        s=re.sub(r', — ('+TALK+r' [А-ЯЁ][а-яё-]+)»\.$',r'», — \1.',s)
    if '\n' in s:
        s=re.sub(r'(?m)^(Ответ: (?:Нет|Да)) (?=(?:не |они |я |мы |он[аи]? |уже |сейчас |только |это ))',r'\1, ',s)
        s=re.sub(r'(?m)^(Ответ: (?:Нет|Да), )([А-ЯЁ])(?=[а-яё])',lambda m:m[1]+m[2].lower(),s)
        if '\nОтвет: ' in s:
            s=re.sub(r'(?m)^(Ответ: [^\n]+), (Когда|Где|Почему|Как|Кто|Зачем|А) ([^?\n]+?)(?:, |\. )((?:если|да|нет|только|в |на )[^\n]*)$',
                     lambda m:m[1]+'.\n\nВопрос: '+m[2]+' '+m[3]+'?\nОтвет: '+cap(m[4]),s)
        if '☐ ' in s and '\n\n' in s:
            first,sep,last=s.rpartition('\n\n')
            if '☐ ' not in last: s=first+sep+sentence(last)
        if re.search(r'(?m)^1\. ',s):
            s=re.sub(r'(?<=\.)\n\n(?=(?:Он[аои]? |Его |Её |Они ))',' ',s)
            s=re.sub(r'(?<=[.!?]) +(?=(?:Остальн(?:ое|ые) |На сегодня всё|'+SUM+r'))','\n\n',s,flags=re.I)
            s=re.sub(r'(?<=\w) (?=На сегодня вс[её][.!]?$)','.\n\n',s)
        if '• ' in s:
            s=re.sub(r'(?<=\w) (На|Под|С|К|Для|Или|Из|Со|Без|По|От|Не|В) ',lambda m:m[0].lower(),s)
        if ',\n' in s and s.count('\n\n')==2 and not raw.endswith('.'): s=s.rstrip('.')
    return s


def explicit_paragraphs(raw,old,net,tags):
    """Команда уже распознана отдельным классификатором. Оставляем
    позицию разрыва фиксированной. Ищем только знаки *внутри* абзаца,
    сохраняя контекст соседней мысли. Слова «новый абзац» для этого
    в сеть уже не попадают.
    """
    if '\n\n' not in old or not BREAK.search(raw) or re.search(r'[.!?] ',raw): return old
    parts=old.split('\n\n')
    plain=' '.join(parts).lower()
    words,marks=split(plain)
    # Разметка возможна только для тех же слов. Если в числе или
    # идентификаторе есть разделитель, не делим его по символам.
    if len(encode(plain)[0])>net.encoder.config.max_position_embeddings: return old
    p=next(predictions(net,tags,[plain],constrained=True))
    if p['kind'] not in (0,2): return old
    other,gaps=split(p['text'])
    if words!=[w.lower() for w in other]: return old
    pos=0
    out=[]
    for paragraph in parts:
        ws,gs=split(paragraph)
        for i in range(1,len(ws)-1):
            if gs[i]!=' ': continue
            symbol=gaps[pos+i].strip()
            if symbol in ('.',',',':','—',';') and ws[i-1].lower() not in ('в','для','под','со','с','не','из','по','над','до','от','на','без','про'):
                gs[i]=symbol+' '
                if symbol=='.': ws[i]=cap(ws[i])
        out.append(''.join(g+w for g,w in zip(gs,ws[:-1]))+gs[-1])
        pos+=len(ws)-1
    return '\n\n'.join(out)


def polish(source,s):
    """Проверяем согласованность типографики с синтаксисом.
    Прописная после двоеточия или запятой могла появиться при переносе
    знака. Название или имя, уже распознанное с заглавной, сохраняем.
    """
    s=re.sub(r'\b([Тт]олько|[Дд]аже), если\b',r'\1 если',s)
    s=re.sub(r'(?<=\w) (?=только если\b)',', ',s)
    # Не расщепляем «только если», не ставим запятую между
    # дополнением и управляющим глаголом, восстанавливаем написание
    # составных цветов и предлогов.
    s=re.sub(r'\b([Ии]з) (за|под)\b',r'\1-\2',s)
    s=re.sub(r'\b(светло|т[её]мно|ярко|бледно) ((?:син|зел[её]н|красн|сер|ж[её]лт|розов|голуб|бежев|фиолетов)\w+)\b',r'\1-\2',s,flags=re.I)
    s=re.sub(r'(?<=\w) пока (?!\w+ть(?:ся)? )(?=[а-яё-]+(?: [а-яё-]+)? не \w+\b)',', пока ',s)
    s=re.sub(r'(?<=\w) пока (?=не \w+(?:нет|ется|утся|ит|ят|ат|ут|ют)\b)',', пока ',s)
    s=re.sub(r'(?m)^(Ответ: (?:Да|Нет)) (?=(?:пока|когда|даже|сейчас|сначала|потому|если|только)\b)',r'\1, ',s)
    s=re.sub(r'(?m)^(Если [^,.\n]+?) ((?:по|у|за|от|при|вы|с|до|про)?(?:гуляем|откроем|встретимся|звони|делай|долей|сходи|напиши|зайди|сообщи|заходи|отмени|напомни|пришли|перенеси|проверь|позвони|пойдём|оставь(?:те)?|забери(?:те)?|возьми(?:те)?|принеси(?:те)?|увидимся))\b',r'\1, \2',s)
    if not re.search(r'[\n«»]',s) and len(re.findall(r'[.?!] ',s))==2:
        # Две фразы с явной анафорой, затем самостоятельная мысль.
        s=re.sub(r'([.!?] (?:Его|Её|Это|Их|Он[аи]?|Там|Здесь) [^.!?]*[.!?]) (?!(?:Или|И |Поэтому|Тоже|А |Но |Зато |Его |Он[аи]? |У него |Ещё |Там |В нём |Это ))',r'\1\n\n',s)
    if 'пока не' in source and ', пока не' not in source:
        s=re.sub(r', пока не (?=\w+(?:й|йт[еьи]|ь|жь|шь|те)\b)', ' пока не ',s)
    s=re.sub(r'(?<=[.!?]) (?=А (?:в |на |для |у |про |насчёт |насчет |теперь ))','\n\n',s)
    if 'там же' not in source.lower() and re.search(r'[.!?] (?:Про |Насчёт |Кстати, |Отдельно |Что касается |Насчет )',s):
        s=re.sub(r'(?<=[.!?]) (?=Про |Насчёт |Кстати, |Отдельно |Что касается |Насчет )','\n\n',s)
    if source.endswith(('.','?','!')) and '\n' not in s and not s.endswith(('.','?','!','»')):
        s+=source[-1]
    if '\n' not in s: return s
    if ',\n' in s and s.count('\n\n')==2:
        s=re.sub(r' (ваш[аи]?|тво[йяи])\s*,\n',lambda m:',\n'+cap(m[1])+' ',s,flags=re.I)
        s=re.sub(r' (крепко|нежно|искренне|сердечно|очень|горячо)\.\n\n(Обнимаю|Целую|Благодарю|Жду)\b',lambda m:'.\n\n'+cap(m[1])+' '+m[2].lower(),s)
    # После запятой у деепричастного оборота и у частиц
    # сохраняем строчную букву из диктовки.
    s=re.sub(r'(?<=, )(Не|Но|Даже|Если|Когда|А|Только|Пока) ',lambda m:m[0].lower(),s)
    if re.match(r'^(?:\w[\w-]* ){0,3}\w+: ',s) and s.count(': ')>=3:
        def field(m):
            key,value=m[1],m[2]
            if re.search(r'имя|кличка|город|фамилия|название|пункт|получатель|организация|адрес|станция|отправитель|страна|улица|мастер|заказчик|модель|площадка|серия|сорт|производитель|группа|марка|контакт|персонаж',key,re.I): return m[0]
            if value in source or value.isupper() or value.startswith('«'): return m[0]
            if re.search(r'цвет|тип|вид|статус|номер|форма|вес|размер|материал|одежда|убор|тип|состояние|оплат|товар|количество|признак|игрушка|категория|тара|условие|описание|способ|назначение',key,re.I):
                return key+': '+value.lower()
            return m[0]
        s=re.sub(r'(?m)^([^:\n]+): ([А-ЯЁ][а-яё-]+)',field,s)
    s=re.sub(r'(?<=: )(Оно|Она|Он|Они|Это|Его|Её|Там|Их)\b',
             lambda m:m[0].lower() if m[0] not in source else m[0],s) if re.search(r'(?m)^1\. ',s) else s
    if '  ◦ ' in s:
        # Прилагательное-подпункт без существительного перед соседним
        # существительным – артефакт слишком ранней границы.
        def connect(m):
            phrase=m[1].lower()+' '+m[2].lower()
            if phrase in source.lower():
                return m[1]+' '+m[2].lower()
            return m[0]
        s=re.sub(r'(?m)(?<=  ◦ )([А-ЯЁ][а-яё]+(?:ые|ие|ая|яя|ую|юю|ой|ый|ий|ое|ее))\n  ◦ ([А-ЯЁ][а-яё-]+)',connect,s)
    if re.search(r'(?m)^1\. ',s):
        s=re.sub(r'(?<=\w) (на сегодня вс[её]|на этом вс[её]|вот и вс[её]|это вс[её] (?:надо|нужно))\b',lambda m:'.\n\n'+cap(m[1]),s,flags=re.I)
        s=re.sub(r'(?<=[.!?]) (?=Остальн(?:ая|ой|ые|ое)\b|В остальном\b|А дальше\b|В общем\b)','\n\n',s)
    return s


def boundaries(raw,result):
    """Проверяем речь на очевидные разрывы между связанными словами.
    После команды или при определении темы соседняя точка иногда
    отделяет одно дополнение от глагола. Не склеиваем ответы и списки.
    """
    # У предлога не бывает самостоятельной конечной точки.
    # Возвращаем границу к началу обстоятельства с местоимением.
    if not re.search(r'[.!?] ',raw) and not re.search('[•◦☐]',result):
        result=re.sub(r'(?<=\w) (через|возле|от|на|под|по|без|для|до|перед|после|за)\.\s+(Неё|Него|Ними|Нему|Ней|Ним|Этого|Этим|Них)\b',
                      lambda m:'. '+cap(m[1])+' '+m[2].lower(),result)
        # Дательный адресат и личное местоимение после законченной
        # части часто открывают следующую мысль.
        result=re.sub(r'(?<=\w) ((?:бабушке|дедушке|маме|папе|сестре|брату|сыну|дочери|другу|жене|мужу|друзьям|родителям|коллегам) (?:я|мы) )',
                      lambda m:'.\n\n'+cap(m[1]),result) if not '\n' in result and len(result.split())>=12 else result
    if '\n\n' in result and not re.search(r'[☐•◦]|(?m:^\d+\. )|Вопрос:|,\n',result):
        if not re.search(r'[.!?] ',raw):
            result=re.sub(r'(?<=\w)\.\s+([А-ЯЁ][а-яё]+)\.(?= [А-ЯЁ])',
                          lambda m:' '+m[1].lower()+'.' if m[1].lower() not in ('да','нет','хорошо','всё','спасибо','конечно','ладно') else m[0],result)
        result=re.sub(r'\n\n(?=(?:На нём|На ней|Из-за этого|Поэтому|Такая|Именно поэтому|Дело в том|В ней|Его |Её |Они |Это |Он |Она ))',' ',result)
        result=re.sub(r'(?i)(новый абзац) (его|её|он|она|они|их|это) (?=(?:ещё|уже|пока|сейчас|мы|я)\b)',
                      lambda m:m[1]+'. '+cap(m[2])+' ',result)
    if '◦ ' in result:
        result=re.sub(r'(?m)^(  ◦ (?:Проверь(?:те)?|Уточни(?:те)?|Узнай(?:те)?|Спроси(?:те)?))\n  ◦ (\w+) (ли |будь )',lambda m:m[1]+', '+m[2].lower()+' '+m[3],result)
    if '☐ ' in result:
        result=re.sub(r'(?m)^☐ И (\w)',lambda m:'☐ '+m[1].upper(),result)
        result=re.sub(r'\.(?=\n☐ )','',result)
        result=result.replace('\n☐ Только не ', ', только не ')
        result=re.sub(r'(?m)^(☐ [^\n]+)\n☐ (Не \w+ (?:его|её|еще|их|туда|этот|эту)\b.*)$',lambda m:m[1]+' и '+m[2].lower() if ' и '+m[2].lower() in raw else m[0],result)
    if '☐ ' in result and '\n\n' in result:
        first,sep,last=result.rpartition('\n\n')
        # Уточнение с явным повтором объекта предыдущего действия
        # остаётся в том же пункте: «Проверить замок. Без замка ...».
        if last.startswith('Без ') and len(last.split())>=3:
            word=last.split()[1].lower()[:5]
            if len(word)>=4 and word in first.splitlines()[-1].lower():
                result=first.rstrip('.')+'. '+last.rstrip('.')
    if '• ' in result and ' и ' in raw:
        def join_objects(m):
            if m[1].lower()+' и '+m[2].lower() in raw.lower() and not re.match(VERB+r'\b',m[2],re.I):
                return m[1]+' и '+m[2].lower()
            return m[0]
        result=re.sub(r'(?m)(?<=  ◦ )((?:не )?'+VERB+r' [^\n]+)\n  ◦ (\w+)$',join_objects,result,flags=re.I)
    if '• ' in result:
        # Парные временные разделы «до/после», «к/после» нельзя
        # разорвать одиночным предлогом места между ними.
        groups=result.split('• ')
        if len(groups)==4 and re.match(r'(?:К|До|Перед) ',groups[1]) and groups[3].startswith('После '):
            if re.match(r'(?:В|На|С|Под|Из|Для) \w+\n',groups[2]) and '  ◦ ' in groups[1]:
                result='• '+groups[1].rstrip()+' '+groups[2][0].lower()+groups[2][1:]+'• '+groups[3]
    if re.search(r'(?m)^1\. ',result):
        result=re.sub(r'(?<=\.) (?=(?:Теперь (?!он|она|оно|этот|эта)|Потом вс[её]|Пока ничего|В итоге|Больше ничего|Дальше вс[её]|После этого вс[её]))','\n\n',result)
        result=re.sub(r'(?<=\.)\n\n(?=Это (?:важно|нужно|обязательно|лучше))',' ',result)
        result=re.sub(r'\n\n(Не \w+ [^.\n]+\.)(?=\n\n(?:Этого|Это вс|На этом|Больше|Остальн))',r' \1',result)
        result=re.sub(r'(?<=\.) (Без этого |Этого (?:пока |вполне |уже )?(?:достаточно|хватит)|На сегодня |А остальное|На этом )',r'\n\n\1',result)
        result=re.sub(r'(?<=\.)\n\nТолько (?=(?:у |на |под |в |если ))',' Только ',result)
    if re.search(r'(?m)^1\. ',result):
        result=re.sub(r'(?<=\.) (?=Больше [^.\n]*ничего|Вот и всё|Итого |Итак |Затем вс[её]|Теперь вс[её])','\n\n',result)
    if 'Ответ: ' in result:
        result=re.sub(r'(?m)^(Ответ: (?:Да|Нет)) (?=\w+ (?:ещё|пока|уже|не|сейчас|сегодня|теперь)\b)',r'\1, ',result)
        # Второй вопрос, начинающийся с инфинитива, и краткое «да»
        # либо «нет» не должны поглощать предыдущую пару целиком.
        match=re.fullmatch(r'Вопрос: ((?:Где|Когда|Куда|Во сколько) [а-яё-]+) ((?:в|на|у|к|около|через|после|под) .+?) (\w+(?:ть|ти)(?:ся)? \w+)\?\nОтвет: ((?:Нет|Да)[,. ].*)',result)
        if match:
            result='Вопрос: '+match[1]+'?\nОтвет: '+cap(match[2])+'.\n\nВопрос: '+cap(match[3])+'?\nОтвет: '+match[4]
    if result.startswith('«') and '» — ' in result and raw.islower():
        result=re.sub(r'(— (?:поинтересовал(?:ся|ась)|спросил[аи]?|уточнил[аи]?|объяснил[аи]?) )([а-яё-]+)\.$',lambda m:m[1]+cap(m[2])+'.',result)
    if result.startswith('«'):
        # Если после слов автора следует глагол прошедшего времени,
        # это продолжение ремарки, а не команда внутри цитаты.
        result=re.sub(r', — ('+TALK+r' [А-ЯЁ][а-яё-]+), — (и \w+л[аио]? .+?)»\.$',r'», — \1 \2.',result)
    if result.count('\n')==1 and re.search(r'\d+ (?:статус|номер|состояние|тип|срок|цвет|размер) [а-яё-]+ (?:не |уже )',result):
        result=re.sub(r'(\d+) (статус|номер|состояние|тип|срок|цвет|размер) ([а-яё-]+) ((?:не |уже ).+)\.?$',
                      lambda m:m[1]+'\n'+cap(m[2])+' '+m[3]+': '+m[4].rstrip('.'),result)
    result=re.sub(r'\b(не хватает|не хватило|осталось|нужно): (?=\d)',r'\1 ',result)
    result=re.sub(r'^(Если [^,;\n]+(?: мл| кг| г| л| см| мм| км)) (?=[а-яё-]+(?:и|й|те)\b)',r'\1, ',result)
    result=re.sub(r'(?<=\w)\n(Код(?: [а-яё-]+)?: \d+)$',r'. \1.',result) if result.count('\n')==1 and not re.search('[:•☐]',result.partition('\n')[0]) else result
    if raw[:1].islower() and '\n' in result:
        result=re.sub(r'(?i)(\bдо (?:обеда|ужина|вечера|утра|завтра)), не ',r'\1 не ',result)
    return result


# Повторение падежной рамки и самостоятельных действий внутри неё
# сильнее локального решения «продолжение первого пункта». Условие
# «если» и альтернативы оставляем целиком, не объявляем их действиями.
# Названия вещей в списках на «-ть» не служат началом
# нового действия. Особенно важно при инверсии «кисть положи».
VERB=(r'(?:(?!(?:кисть|память|кровать|сеть|нить|тетрадь|ёмкость|кость|печать|часть|шерсть|жидкость|площадь|соль|трость|локоть|нефть|скорость|мощность|влажность|стоимость|почта|гость)\b)[а-яё-]{2,}(?:ть(?:ся)?|сти|чь)|(?:по|за|при|вы|пере|у|на|от)йти|проверь(?:те)?|возьми(?:те)?|положи(?:те)?|'
      r'забери|отнеси|принеси|отвези|привези|постели|разогрей|нарежь|достань|подтяни|покрути|сверни|разверни|поверни|накрой|попроси|подтверди|заполни|замерь|прикрепи|выключи|передай|запиши|купи|заверни|поправь|упакуй|приклей|раскрой|запри|запомни|повесь|смени|закрой|открой|долей|оставь|сними|собери|'
      r'повтори|перечитай|прочитай|открывай|бери|скачай|отправь|перепиши|подчеркни|собирай|отправляй|выбрасывай|отметь|сделай|поставь|подпиши|протри|убери|выключи|включи|прикрой|сложи|'
      r'прореди|найди|подсыпь|насыпь|вынеси|отнеси|подмети|заправь|разложи|разложите|подшей|зашей|заберите|проверьте|выбери|вымой|подготовь|возьми|сверь|посмотри|жди|закрепи|подожди|заходи|принеси|забудь|открой|приготовь|добавь|замени|меняй|трогай|снимай|забудь|ускоряй|полей|сохрани)')
SPLIT_ACTION=re.compile(r'(?:^| (?:и )?)((?:не )?'+VERB+r')(?= )',re.I)


def action_groups(t):
    """Только однородные конструкции с действиями после каждого заголовка.
    Произвольное совпадение предлога не завершает предыдущую группу.
    """
    if re.search(r'[,.:?!;]|\b(?:или|если|когда|пока|чтобы|либо|после того)\b',t,re.I): return
    heads=list(re.finditer(r'\b((?:у|для|на|в|перед|после|вдоль|около|под|за|к) [а-яё-]+) (?=(?:не )?'+VERB+r' )',t,re.I))
    if not heads or heads[0].start()!=0 or len(heads)<2: return
    lines=[]
    for i,m in enumerate(heads):
        segment=t[m.end():heads[i+1].start() if i+1<len(heads) else None].strip()
        acts=list(SPLIT_ACTION.finditer(segment))
        if not acts or acts[0].start(): return
        lines.append('• '+cap(m[1]))
        for j,a in enumerate(acts):
            part=segment[a.start(1):acts[j+1].start() if j+1<len(acts) else None].strip()
            if len(part.split())<2: return
            lines.append('  ◦ '+cap(part))
    if len(lines)>len(heads)*2: return '\n'.join(lines)



# У распознавателя точка после первой реплики может быть заменой
# вопросительного знака. Явное «Ответ …» даёт вторую опору. В середине
# рассказа слово «ответ» само по себе такой границей не считается.
def marked_dialog(s):
    if not re.search(r'[.?!]\s+(?:[—–-] )?ответ\b',s,re.I): return
    parts=re.split(r'(?<=[.?!])\s+(?:[—–-] )?ответ(?:[.:,–—-])? +',s,flags=re.I)
    if not 2<=len(parts)<=5: return
    q=parts[0]
    out=[]
    for i,a in enumerate(parts[1:],1):
        if i<len(parts)-1:
            pair=re.split(r'(?<=[.!?]) +(?=(?:Вопрос\b|[А-ЯЁ]))',a)
            if len(pair)<2: return
            a,nxt=' '.join(pair[:-1]),pair[-1]
        q=re.sub(r'^вопрос[.,:—– -]+','',q,flags=re.I)
        if not q.strip(' .?!') or not a: return
        out.append('Вопрос: '+cap(q.rstrip('.?!'))+'?\nОтвет: '+sentence(a))
        if i<len(parts)-1: q=nxt
    return '\n\n'.join(out)


# Слова автора ограничены запятыми или именем, а не началом следующей
# синтаксической части. Не заключаем в кавычки пересказ со словом «что».
SAID=r'(?:'+TALK.replace('|было','')+r'|переспросил[аи]?|осведомил(?:ся|ась|ись)|поинтересовал(?:ся|ась|ись)|выяснял[аи]?|перебил[аи]?|продолжил[аи]?|пояснил[аи]?|заявил[аи]?|заметил[аи]?|заключил[аи]?|отозвал(?:ся|ась|ись)|откликнул(?:ся|ась|ись)|рассказал[аи]?|подсказал[аи]?|пробормотал[аи]?|объяснил[аи]?|проговорил[аи]?|поинтересовал(?:ся|ась|ись)|воскликнул[аи]?|буркнул[аи]?|ответствовал[аи]?|выдохнул[аи]?|заметил[аи]?|возразил[аи]?|крикнул[аи]?|пообещал[аи]?|повторил[аи]?|подтвердил[аи]?|признал(?:ся|ась)|удивил(?:ся|ась)|предложил[аи]?)'
ASK=r'(?:спросил|поинтересовал|переспросил|осведомил)'
REMARK=re.compile(r'^(?P<speech>[^«».!?]+?)(?P<mark>[,?!]?) (?:— )?(?P<verb>'+SAID+r') (?P<who>[А-ЯЁ][а-яё-]+|он[аи]?|я|мы|ты|вы)(?P<rest>.*)$')
GREET=r'(?:[Пп]ривет|[Зз]дравствуй(?:те)?|[Дд]оброе утро|[Дд]обрый (?:день|вечер)|[Дд]оброго (?:дня|вечера|утра|времени суток))'


def attribution(s):
    if '«' in s or '»' in s or '"' in s: return
    # После границы реплики субъектом может быть должность или
    # родство, со строчной буквы. До глагола речи должна стоять
    # явная граница, иначе дополнение не отличить от автора.
    m=REMARK.fullmatch(s) or re.fullmatch(
        r'([^«».!?]+?)([,?!]) (?:— )?('+SAID+r') ([а-яё-]+)(.*)',s)
    if not m: return
    said,mark,verb,who,rest=m.groups()
    if re.search(r'\b(?:что|как|будто|чтобы|котор\w*|где|если бы)\b',said[1:],re.I) and not mark: return
    if len(said.split())<2 and not mark:
        # Вынесенное дополнение с разрывом «Сумку, – сказала
        # Ира, – возьмём ...». Если нет формы первого лица
        # или объект неоднозначен, оставляем разбор остальным правилам.
        if (re.fullmatch(r'[А-ЯЁ][а-яё-]+(?:у|ю|ы|и|ь)',said) and who[:1].isupper()
                and re.match(r'^[, ]+(?:не )?\w+(?:ем|ём|им)\b',rest)):
            return '«'+said+', — '+verb+' '+who+', — '+sentences(rest.lstrip(', ').rstrip('.?'))+('?»' if rest.endswith('?') else '».')
        return
    if who in ('что','чтобы','как','где','когда','почему','ли','зачем','о','об','про','мне','нам','ей','его','ему','в','на','не'): return
    # Развилка, сформулированная инфинитивом, при «уточнил»
    # обозначает вопрос говорящего. «Оставь чай или кофе» –
    # повеление, к которому правило не применяется.
    if (' или ' in said and verb.startswith('уточнил') and re.match(r'^\w+ть(?:ся)? ',said)
            and not rest.strip(' .?') and mark!= '!'): mark='?'
    author=verb+' '+who
    lead=cap(said)
    tail=rest.strip(' ,—–.!?')
    if tail:
        # «Если ..., — сказала она, — ...» составляет одну фразу.
        # При продолжении ремарки связка «и» остаётся за кавычками.
        # Деепричастие после имени относится к автору.
        # Вопрос заканчивается до него, а не после ремарки.
        if rest.startswith((' и попросил',' и добавил',' и велел',' и пошёл',' и ушёл',' и начал',' и продолжил',' и предложил',' и показал',' и напомнил')):
            end='?' if re.match(ASK,verb) or mark=='?' else ''
            return '«'+lead+end+'»'+('' if end else ',')+' — '+author+sentences(rest).rstrip('.')+'.'
        # Второе повеление нельзя потерять за кавычкой после
        # имени. Третье лицо прошедшего времени осталось бы
        # продолжением ремарки: «… и закрыл дверь».
        if re.match(r'и (?:не )?(?:'+VERB+r'|\w+(?:й|йте|ите|ь)) ',tail,re.I) and re.match(r'^(?:попросил|напомнил|предупредил|сказал|велел|посоветовал)',verb) and not re.search(r'[.!?] ',tail):
            return '«'+lead+', — '+author+', — '+tail+'».'
        # Первое лицо за второй запятой после имени относится к
        # говорящему. Без этой проверки «и я…» попадало в ремарку,
        # как если бы рассказчик добавил её к действию персонажа.
        if (rest.startswith(', ') and re.match(r'^(?:и|но|а) (?:я|мы|мне|нам|меня|нас|мой|наши|у меня|у нас)\b',tail)
                and not re.search(r'[.?!] ',tail)):
            return '«'+lead+', — '+author+', — '+tail+('?»' if rest.endswith('?') else '».')
        if rest.startswith((', а ', ', но ', ', и ')) and re.search(r'\b'+SAID+r'\b',tail):
            end='?' if re.match(ASK,verb) or mark=='?' else ''
            return '«'+lead+end+'»'+('' if end else ',')+' — '+author+sentences(rest).rstrip('.')+'.'
        if rest.startswith(', ') and re.match(r'(?:(?:уже|ещё|всё ещё|снова|тут же|при этом|быстро|едва|почти|тихо|слегка|медленно|так и) )?(?:не )?\w+(?:ивая|яя|ая|нув|вшись|шись|ясь|ав|ив)\b',tail):
            end=mark if mark in ('?','!') else '?' if re.match(ASK,verb) else ''
            return '«'+lead+end+'»'+('' if end else ',')+' — '+author+rest.rstrip('.')+'.'
        if mark in ('?','!'):
            return '«'+lead+mark+'» — '+author+rest.rstrip('.')+'.'
        if re.match(r'^(?:Если|Когда|Пока|Как только|Раз|Чтобы|Хотя|Даже если|Поскольку|После того как)\b',lead) or rest.startswith((', — ', ', ')) and not tail.startswith(('и ','не ','что ')):
            return '«'+lead+', — '+author+', — '+tail+('?»' if rest.endswith('?') else '».')
        if re.match(r'^(?:если|хотя|когда|чтобы|пока|потому что|но|даже если)\b',tail):
            return '«'+lead+', — '+author+', — '+tail+('?»' if rest.endswith('?') else '».')
        if not re.match(r'^(?:и |у |в |на |перед |после |по |из |с |от |через |мне\b|нам\b|ей\b|его\b|вчера\b|утром\b|тихо\b|снова\b)',tail): return
        author+=' '+tail
    mark=mark if mark in ('?','!') else '?' if re.match(ASK,verb) or rest.endswith('?') else ''
    return '«'+lead+mark+'»'+('' if mark else ',')+' — '+author+'.'


def letter(s):
    # Только в выделенном приветствии письма. Упоминание «передал
    # привет» внутри обычной фразы не даёт повод менять пунктуацию.
    head,sep,body=s.partition('\n\n')
    if not sep or not re.fullmatch(r'[^,?!.\n]{1,66}[?!.]',head): return s
    head=re.sub(r'^('+GREET+r') (?=\w)',r'\1, ',head)
    head=re.sub(r'(?<=\w) ('+GREET+r')([.?!])$',r', \1\2',head)
    return head+sep+body


def label_fields(x,y):
    """Точки, стоящие между полями, не открывают цитату.
    Если модель уверенно разделила ключи и названия, слова уже
    совпали с исходными. Иначе лучше оставить исходный текст.
    """
    if y.count(': ')<3 or not intact(x,y): return
    # Явные сокращения в нумерации и кодах не трогаем.
    lines=y.splitlines()
    if not all(row.count(': ')==1 for row in lines): return
    if '«' not in x and '«' in y: return
    # Первая буква значения анкеты не обязана быть прописной.
    # При надёжном исходном регистре имена сохраняются буквально.
    out=[]
    for row in lines:
        key,v=row.split(': ',1)
        if v[0].isalpha() and v not in x and (v[0].swapcase()+v[1:]) in x and x[:1].isupper():
            if not re.search(r'имя|кличка|город|станция|адрес|название|псевдоним|получатель|отправитель|фамилия|страна|мастер|контакт|автор|герой|улица',key,re.I) or v[0].islower():
                v=v[0].swapcase()+v[1:]
        if re.match(r'^(Число|Количество) ',key) and re.fullmatch('[а-яё]+',v):
            from numbers_ru import NUM
            v=str(NUM.get(v,v))
        out.append(key+': '+v)
    return '\n'.join(out)


def sentences(s):
    # Подчинительные и противительные союзы в середине предложения.
    # Составной союз «только если» и «не потому что» остаются целыми.
    s=re.sub(r'(?<!\bне)(?<=\w) (потому что|так как|но|однако|хотя(?! бы)) ',r', \1 ',s)
    s=re.sub(r'(?i)\b(объясн(?:ю|им|ите|и|ил[аи]?)|расскаж(?:у|и|ите|ем)|выясн(?:ю|им|ите|и)|уточн(?:ю|им|ите|и)) (почему|когда|зачем|куда|где|откуда|кто|сколько|какой|как)\b',r'\1, \2',s)
    s=re.sub(r'(?i)\b(уточни(?:л[аи]?|те)?|спросил[аи]?|узна(?:л[аи]?|й|ть)|объяснил[аи]?) (есть|будет|был[аи]?|можно|нужн[аоы]?|успеем) ли ',r'\1, \2 ли ',s)
    s=re.sub(r'(?m)(^|[.?!] )(Кстати|Впрочем|Во-первых|Во-вторых) ',r'\1\2, ',s)
    s=re.sub(r'\b('+SAID+r') (что|чтобы) ',r'\1, \2 ',s,flags=re.I)
    return s


def punctuated_dialog(s):
    """Опоры на границах двух пар: либо два вопросительных знака,
    либо отдельное произнесённое слово «Вопрос» перед новой репликой.
    При неполной паре не поглощаем соседний вопрос как часть ответа.
    """
    s=re.sub(r'(?i)\bвопрос[ .:,—–-]+ +(?=\w)','Вопрос ',s)
    s=re.sub(r'(?i)\bответ[ .:,—–-]+ +(?=\w)','Ответ ',s)
    if '?' in s and re.match('^[Вв]опрос ',s):
        s=re.sub(r'\. (?=[Оо]твет )','? ',s)
    if s.count('?')>=2:
        full=dialog(s)
        if full and full.count('Ответ: ')==s.count('?'): return full
    segments=re.split(r'(?<=[.?!]) +(?=[Вв]опрос )',s)
    if not all(re.match(r'(?:[Вв]опрос |.+[?,.] [Оо]твет )',v) for v in segments): return
    lines=[]
    for segment in segments:
        q=re.sub('^[Вв]опрос +','',segment)
        qa=re.split(r'[,?.!]? +(?:[—–-] )?[Оо]твет +',q,maxsplit=1)
        if len(qa)==1: qa=re.split(r'[?.] +(?:[—–-] )?',q,maxsplit=1)
        if len(qa)==1:
            qa=re.split(r', (?=(?:да|нет|точно|возможно|конечно|вряд ли)\b)',q,maxsplit=1,flags=re.I)
        if len(qa)<2 or not qa[1] or '?' in qa[1]: return
        question=qa[0].rstrip(',.?! ')
        if len(question.split())<2: return
        answer=qa[1].lstrip('—–- ')
        lines.append('Вопрос: '+cap(question)+'?\nОтвет: '+sentence(answer))
    return '\n\n'.join(lines)


def quote_chain(s):
    """Ищем рамку для каждой цитаты отдельно. У глагола с «что»
    может быть соседняя прямая реплика. Не объединяем их кавычками.
    """
    if re.search('[«»"]',s) or not re.search(r'\b'+SAID+r'\b',s,re.I): return
    parts=re.split(r'(?<=[?!\.]) +(?=[А-ЯЁ])',s)
    out=[]
    i=0
    while i<len(parts):
        item=parts[i]
        nxt=parts[i+1] if i+1<len(parts) else ''
        # Вопрос-предложение вместе с мотивировкой одного
        # говорящего. При явных маркерах второго автора не склеиваем.
        if item.endswith('?') and re.fullmatch(r'Предложил[аи]? [А-ЯЁ][а-яё-]+\.',nxt) and i+2<len(parts) and re.match(r'(?:Мы тогда|Тогда мы|Так мы|Я тогда|Так будет|У нас тогда|Так у нас|Ведь мы)\b',parts[i+2]):
            follow=parts[i+2]
            out.append('«'+item+' — '+nxt[0].lower()+nxt[1:]+' — '+follow.rstrip('.')+'»'+('.' if follow.endswith('.') else ''))
            i+=3
            continue
        # Смена интонации после слов автора иногда превращает
        # предикат главного предложения в отдельное предложение.
        interrupted=re.fullmatch(r'((?:Если|Пока|Как только|Когда|Хотя|Раз|Поскольку|Чтобы) [^,.?!]+),? (?:— )?('+SAID+r' (?:[А-ЯЁ][а-яё-]+|он[аи]?|мы|я))\.',item)
        # «Когда» может открывать вопрос о времени. После
        # «спросила» и имени новое высказывание от первого лица
        # не является продолжением придаточного условия.
        if (interrupted and interrupted[1].startswith('Когда ') and re.match(ASK,interrupted[2])
                and re.match(r'^(?:Я|Мы|Мне|Нам|У меня|У нас) ',nxt) and not re.search(r'\b'+SAID+r'\b',nxt)):
            out.append('«'+interrupted[1]+'? — '+interrupted[2]+'. — '+nxt.rstrip('.')+'»'+('.' if nxt.endswith('.') else ''))
            i+=2
            continue
        if interrupted and nxt and not re.match(r'^(?:Но|И|А|Если|Затем|Потом)\b',nxt) and not re.search(r'\b'+SAID+r'\b',nxt):
            second=nxt[0].lower()+nxt[1:] if re.match(r'^\w+(?:[её]мся|имся|ем|ём|им|у|ю|йте|й|ите|ит|ёт|ет|ь)\b|^(?:То|Не|Я|Мы|Ты|Вы|Он|Она|Они|Надо|Нужно|Можно|Тогда|Пусть|Всё|Буду|Будем)\b',nxt) else nxt
            out.append('«'+interrupted[1]+', — '+interrupted[2]+', — '+second.rstrip('.')+'»'+('.' if second.endswith('.') else ''))
            i+=2
            continue
        match=re.search(r'\b('+SAID+r')\.$',item,re.I)
        if match and nxt and len(item.split())<=4 and not re.search(r'\b(?:уже|вчера|про|раньше|давно|всё|это|ему|мне)\b',item,re.I) and not re.search(r'\b(?:что|чтобы|когда|зачем|как|если|где)\b',item,re.I) and not re.match(r'^(?:Что |Если же |Но )',nxt):
            end=nxt[-1] if nxt[-1] in '?!' else '?' if re.match(ASK,match[1],re.I) else ''
            out.append(item[:-1]+': «'+cap(nxt.rstrip('.!?'))+end+'»'+('' if end else '.'))
            i+=2
            continue
        # Границу вопроса нельзя сдвигать за последующую
        # косвенную речь другого человека.
        leading=re.fullmatch(r'((?:\w+ ){1,4}(?:'+SAID+r'))[,:]? ([^?.!]+)([?!])',item,re.I)
        if leading and not re.match(r'^(?:Если|Пока|Как только|Когда|Раз|Хотя|Чтобы|Мы|Ты|Я|Вы|Они)\b',item) and re.search(r'\b(?:спросил[аи]?|поинтересовал(?:ся|ась|ись)|уточнил[аи]?|переспросил[аи]?|ответил[аи]?|прошептал[аи]?|добавил[аи]?|сказал[аи]?|попросил[аи]?)$',leading[1],re.I) and not re.match(r'(?:что|чтобы|когда именно он)\b',leading[2],re.I):
            out.append(leading[1]+': «'+cap(leading[2])+leading[3]+'»')
            i+=1
            continue
        if item.endswith('.') and re.fullmatch(SAID+r' [А-ЯЁ][а-яё-]+(?:[ ,].+)?[.]?',nxt,re.I) and not re.search(r'\b(?:что|чтобы|когда|если)\b',nxt,re.I):
            # Точка распознавателя отделила ремарку от реплики.
            # Соединяем только при наличии глагола речи и субъекта.
            # Деепричастие уточняет действие автора. При разборе
            # «Сказала Лена, закрывая дверь» не продолжаем реплику
            # внутри кавычек со слова «закрывая».
            if (re.match(r'^(?:Я|Мы|Вы|Ты|Не|Это|Как|Почему|Кто|Где|Когда|Давайте|Пусть|Куда|Зачем|Пока|Сегодня|Завтра)\b',item)
                    or re.match(SAID+r' [А-ЯЁ][а-яё-]+, (?:не )?\w+(?:ая|яя|ясь|вшись|ив|нув|ав)\b',nxt,re.I)):
                mark='?»' if re.match(ASK,nxt,re.I) else '»,'
                out.append('«'+item[:-1]+mark+' — '+nxt[0].lower()+nxt[1:])
                i+=2
                continue
        if item.endswith(('?','!')) and re.fullmatch(SAID+r' \w+(?:[ ,].+)?[.]?',nxt,re.I):
            out.append('«'+item+'» — '+sentences(nxt[0].lower()+nxt[1:]))
            i+=2
            continue
        out.append(attribution(item) or sentences(item))
        i+=1
    if any('«' in x for x in out): return ' '.join(out)


def topics(s):
    # Разговорные переходы в законченной речи можно выделять,
    # не затрагивая сам текст и его разбивку на предложения.
    if re.search(r'(^|\n)(?:Вопрос:|Ответ:|[☐◦•]|\d+\. )|,\n|«',s): return s
    s=re.sub(r'(?<=[.?!]) (?=(?:Что (?:до |касается )|Насч[её]т |По поводу |Теперь (?:про |об? )|Про |Кстати(?:,| о | об )|А теперь ))','\n\n',s)
    s=re.sub(r'(?m)^(Что касается [а-яё-]+) ((?:её|его|еще|их|я|мы|сегодня|давайте) )',r'\1, \2',s)
    # «Поэтому» при одном сказуемом может идти за подлежащим.
    # Ставим запятую, лишь когда слева есть отдельная предикация.
    s=re.sub(r'(?i)(\b\w+(?:ли|ла|ло|лся|лась|лись|ет|ёт|ит|ут|ют|ем|ём|им|тся|лись|ано|ено|ьно)(?: [\w-]+){0,2}) поэтому ',r'\1, поэтому ',s)
    s=re.sub(r'(?m)^(Что до [а-яё-]+) (?=(?:их|мне|нам|я|они|он|её|его|она|мы|здесь|давайте|уже|пока|тут) )',r'\1, ',s)
    s=re.sub(r'(?m)^((?:Про |Что до |Насч[её]т |Что касается |Кстати о )[^.?!\n]+[.!?])\n\n',r'\1 ',s)
    return s


def spoken_headers(s):
    """Двоеточием диктующий явно отделяет группу от её содержимого.
    Читаем точки как границы групп. Подпункты не делим перед условием
    или зависимым оборотом с «который», даже если произнесена пауза.
    """
    rows=re.split(r'[.;] +',s.rstrip('.'))
    result=[]
    for row in rows:
        pair=re.fullmatch(r'((?:[\w-]+ ){0,3}[\w-]+)[, ]+двоеточие[, ]+(.+)',row,re.I)
        if not pair: return
        title,body=pair.groups()
        if re.search(r'\b(?:слово|знак|написать|нужно|ставить|стоит|произнес\w+)\b',title,re.I): return
        result.append('• '+cap(title)+':')
        for it in re.split(r', (?!если |котор|пока |хотя |чтобы |когда |но |либо |или |если |а |то )',body,flags=re.I):
            result.append('  ◦ '+cap(it))
    return '\n'.join(result) if len(rows)>=2 else None


def prose(s):
    """Сохраняем связанную пару соседних предложений. Например, в
    «Вчера выдался жаркий день. Поэтому ... . Завтра ...» второе
    предложение относится к первому. При двух возможных связях
    оставляем выбор модели. Команд и маркированных списков тут нет.
    """
    parts=re.split(r'(?<=[.!?])\s+',s)
    if len(parts)!=3 or any(not p.endswith(('.','!','?')) for p in parts): return s
    related=r'^(?:Так (?:что|ей|ему|нам|мы|они|им|я|он|она|проще)|Поэтому|Иначе|Из-за этого|Потому что|Благодаря этому|Там|Её|Его|Их|Теперь (?:они|мы|он|она|можно)|На н[её]м|В н[её]м|На ней|Они|Она|Он)\b'
    a,b,c=parts
    if re.match(r'^(?:Что до |Что касается |Теперь про |Теперь об? |Насч[её]т |А теперь )',b):
        return a+'\n\n'+b+' '+c
    left,right=(bool(re.match(related,x)) for x in (b,c))
    if re.search(r'\bновый абзац\b',b,re.I) and not right and not re.match(r'^(?:В нём|В нем|Он|А в нём|Надо|Нужно|Пусть|Это|К нему)\b',c): return a+' '+b+'\n\n'+c
    if left and not right and re.match(r'^(?:[А-ЯЁ][а-яё-]{2,}|[ВУК]) ',c) and not re.match(r'^(?:А |Но |И |Если |Зато |Ещё |Тогда |Чтобы |Пока |Так )',c):
        return a+' '+b+'\n\n'+c
    if right and not left and re.match(r'^(?:Дома |Завтра |Сегодня |Отдельно |Вечером |Утром |На работе |В школе |На даче )',b):
        return a+'\n\n'+b+' '+c
    return s


def paragraphs(raw):
    """В контексте сказуемого сохраняем дополнение «новый абзац».
    На границе предложений команда может начинаться с прописной,
    а продолжение диктовки распознаватель оставляет со строчной.
    """
    if not BREAK.search(raw): return
    # Самостоятельная команда может следовать за упоминанием
    # абзаца документа. Выделяем её по двум границам предложения.
    if len(BREAK.findall(raw))>1 and re.search(r'(?<=[.!?]) Новый абзац\. (?=[А-ЯЁ])',raw):
        return '\n\n'.join(prose(t) for t in re.split(r'(?<=[.!?]) Новый абзац\. (?=[А-ЯЁ])',raw))
    # Формы третьего лица будущего времени относятся к
    # самому абзацу, как и их аналоги в настоящем времени.
    nominal=re.search(r'(?:^|(?<=[.!?]) )Новый абзац (?:начн[её]тся|закончится|появится|останется|займ[её]т|свяжет|откроет|потребуется|поместится|объяснит|уточнит|сохранится|войд[её]т|отделит|продолжит)\b',raw)
    if nominal and len(BREAK.findall(raw))==1:
        if nominal.start()>0 and raw[:nominal.start()].count('.')>=2:
            return raw[:nominal.start()]+'\n\n'+raw[nominal.start():].lstrip()
        return raw
    # При инверсии объект проверки или редактирования предшествует
    # глаголу. Если после глагола только время или место, удаление
    # «новый абзац» лишит сказуемое единственного дополнения.
    obj=re.search(r'(?:^|(?<=[.!?]) )Новый абзац (?:проверь|исправь|допиши|перечитай|сократи|выдели|вставь|убери|замени|удали|отредактируй|перенеси)(?:те)?(?=[.?!]| (?:позже|сейчас|завтра|сегодня|утром|вечером|пожалуйста|потом|на|в|после|перед|до|с|по|для)\b)',raw)
    if obj and len(BREAK.findall(raw))==1:
        before=raw[:obj.start()]
        return before+'\n\n'+raw[obj.start():].lstrip() if before.count('.')>=2 else raw
    # Смысловые связи по обе стороны слов «новый абзац» дают
    # более сильный сигнал, чем частота команд в учебных данных.
    if len(BREAK.findall(raw))==1:
        # Ссылка «в нём» указывает на документ из предыдущего
        # предложения. Команда абзаца должна допускать удаление
        # без потери подлежащего.
        if re.search(r'\bновый абзац (?:в (?:н[её]м|ней|них|этом|этой)\b|здесь|тут|там|пока) [^.!?]*\b(?:нужен|будет нужен|необходим|уместен|лишний|лишним|не помешает|не просили|не требуется)\b',raw,re.I):
            return re.sub(r'^([^.?!]+[.?!]) (?=[^.?!]*\b(?:письмо|текст|отч[её]т|заметка|книга|документ|страница|объявление|статья)\b[^.!?]*[.!?] Новый абзац)',r'\1\n\n',raw,flags=re.I)
        if re.match(r'^(?:[^.!?]+[.!?] ){2}(?:В|Для|На|К) [^.!?]+ нужен новый абзац\b',raw):
            return re.sub(r'^((?:[^.!?]+[.!?] ){2})',lambda m:m[1].rstrip()+'\n\n',raw)
        if re.match(r'^Новый абзац [^.?!]+\. (?:У меня|Что до|А теперь|Тем временем) ',raw):
            return raw.replace('. ','.\n\n',1)
        # Две фразы об абзаце, затем другая тема. В первой паре
        # уточнение объясняет название или назначение самого абзаца.
        context=re.fullmatch(r'([^.!?]+ новый абзац[^.!?]*[.!?] (?:Иначе|Сейчас|Там|В н[её]м|Его|Их|Они|Так|Поэтому) [^.!?]+[.!?]) (.+)',raw)
        if context and not re.match(r'(?:Там|В н[её]м|Его|Это|Он|Я|Мы|Поэтому|Затем|Ведь|Тогда|К нему)\b',context[2]):
            return context[1]+'\n\n'+context[2]
        if re.search(r'\w новый абзац, (?:чтобы|поскольку|так как|ведь|потому что|котор|где|в котором|а |но )',raw,re.I):
            return re.sub(r'(?<=\.) (?=(?:А |На |В |К |Завтра |Теперь |Сегодня |Для ))','\n\n',raw,count=1)
        subject=re.fullmatch(r'([^.?!]+[.!?]) (Новый абзац [^.!?]+\.) ((?:Там|В н[её]м|Его|Он) .+)',raw)
        if subject: return subject[1]+'\n\n'+subject[2]+' '+subject[3]
        if re.search(r'\w новый абзац[ .]',raw) and re.search(r'\. А (?:на |в |у |к |тем временем |насчёт |завтра |сегодня )',raw):
            return raw.replace('. А ','.\n\nА ',1)
    # Императив после обстоятельства – командная конструкция.
    # В «Новый абзац про ... . В нём ...» местоимение явно
    # ссылается на абзац, поэтому эти две фразы не разделяем.
    if len(BREAK.findall(raw))==1:
        subj=re.fullmatch(r'(Новый абзац [^.?!]+\. (?:В н[её]м|Он|Его|Там) [^.?!]+\.) (.+)',raw)
        if subj: return subj[1]+'\n\n'+subj[2]
        cmd=re.fullmatch(r'(.+[.!?]) Новый абзац ((?:на|в|к|для|за|при|после|перед|по|с|у) (?:[\w-]+ ){1,3}(?:не )?(?:'+VERB+r'|нужно|надо|давай) .+)',raw)
        if cmd: return cmd[1]+'\n\n'+cap(cmd[2])
    # Упоминание именной группы внутри законченного предложения
    # с продолжением «он ...» или «в нём ...» не является диктовкой команды.
    if re.search(r'\w новый абзац\. (?:Он|В нём|В нем|Его|Там|Этот абзац)\b',raw) and not re.search(r'[.!?] новый абзац\. ',raw):
        return topics(raw)
    if re.search(r'\b(?:упомяну\w*|обсужда\w*|замети\w*|отмети\w*|показал\w*|прочита\w*|вижу|нашл\w*|наш[её]л|исправи\w*|прави\w*|провер\w*|подчеркну\w*|убра\w*|выдели\w*|рассмотр\w*|пропусти\w*|законч\w*) новый абзац[.?!]',raw,re.I):
        return topics(raw)
    chunks=re.split(r'(?<=[.?!]) ',raw)
    if len(chunks)==4 and len(BREAK.findall(raw))==1 and re.search(r'новый абзац',chunks[0],re.I) and re.search(r'\b(?:нём|нем|его|этого|там|нужен|это)\b',chunks[1],re.I):
        return ' '.join(chunks[:2])+'\n\n'+' '.join(chunks[2:])
    # После обстоятельства в начале фразы «в отчёте новый абзац
    # посвящён...» есть собственное сказуемое. У команды напротив
    # встречается начало следующего высказывания от первого лица.
    if len(BREAK.findall(raw))==1:
        if re.search(r'\bновый абзац (?:посвящ[её]н|содержит|нужен|получился|относится|будет|стоит|объясняет|начинается|ид[её]т|описывает|остался|можно|должен|оказался|добавлен|занимает|здесь|предусмотрен|отделяет|появился)\b',raw,re.I):
            return re.sub(r'(?<=\.) (?=А (?!в нём |в нем |это |он |там |вот |у него |начинается ))','\n\n',prose(raw))
        command=re.fullmatch(r'(.+[.?!]) Новый абзац ((?:на|в|к|для|перед|после|у|с|за|по|от) [^.!?]+)([.!?].*)',raw)
        if command and re.search(r'\b(?:мы|я|вы|они|ты|нам|вам|мне|этот|эту|эти|сегодня|завтра|не|[а-яё-]{3,}(?:[её]м|им|айте|ите|емcя|имся|или|али|яли|ули))\b',command[2],re.I):
            return command[1]+'\n\n'+cap(command[2])+command[3]
    # Родительный падеж названия документа после «абзац»
    # связывает его с конкретным текстом. Такую именную группу
    # сохраняем, даже когда перед ней распознаватель поставил точку.
    if re.search(r'\bновый абзац (?:предисловия|положения|договора|закона|письма|статьи|поста|текста|главы|инструкции|книги|документа|заявления|описания|введения|решения|отч[её]та|рассказа|справки|объявления|резюме|анкеты|раздела|черновика|соглашения|правил|конспекта|памятки|доклада|повести|регламента|обзора|сценария|сказки|очерка|романа|рукописи|сообщения|плана)\b',raw,re.I):
        return prose(raw)
    # Отдельное подлежащее с зависимыми словами или сказуемым
    # сохраняем даже посреди диктовки. Предшествующий текст уже
    # может быть закончен. Одинокую команду «Новый абзац.» исполняем.
    noun=re.search(r'(?:^|(?<=[.!?]) )Новый абзац (?:в |на |под |о |про |для |из |есть |с |будет |уже |пока |ещё |нуж|начи|заним|объясн|содерж|помо|долж|не |описы|отдел|получи|здесь|ид[её]т|посвя|называ)',raw)
    if noun and len(BREAK.findall(raw))==1:
        if noun.start()>0 and raw[:noun.start()].count('.')>=2:
            return raw[:noun.start()]+'\n\n'+raw[noun.start():].lstrip()
        if noun.start()==0 and raw.count('.')==3 and not re.match(r'[^.]+\. (?:Его|В нём|В нем|Это|Он|К нему|Начну|Там|Добавлю|Напишу|Пусть|Пока|Я|Сначала)\b',raw):
            return raw.replace('. ','.\n\n',1)
        if noun.start()==0 and raw.count('.')>=3:
            return re.sub(r'(?<=\.) (?=(?:На |К |Завтра |Теперь |Для |У |В |А |Что до |Что касается |Отдельно |Насчёт ))','\n\n',raw,count=1)
        return raw
    # У глаголов просьбы и редактирования «абзац» может быть
    # прямым дополнением с уточнением места. Это не пауза диктующего.
    if len(BREAK.findall(raw))==1 and re.search(
            r'\b(?:проси\w*|попрос\w*|предлож\w*|запрос\w*|потребова\w*|придума\w*|обсуди\w*|добав\w*|встав\w*|созда\w*|появи\w*|\w*пис\w*|\w*пиш\w*|нача\w*|начн\w*|откр\w*|чита\w*|отредактир\w*|перен[её]\w*|сохран\w*|остав\w*|удал\w*|дополни\w*|замен\w*|нужен|про|в|на|этот|каждый|под|за|перед) (?:ещё один )?новый абзац(?=[.!?,]|$| (?:перед|после|в|на|со?|над|под|об?|для|про|из|где|который|чтобы|между|без|длиной)\b)',raw,re.I):
        return prose(raw)
    parts=re.split(r'(?<=[.!?]) +[Нн]овый абзац[.!,]? +',raw)
    if len(parts)>1 and all(not re.match(
            r'^(?:в |о |на |про |из |со? |под |для |у |не |там |его |который |нуж|содерж|долж|нач[иа]|был|будет|помо|ид[её]т|занима|получи|оста|появ|здесь|объясн[яе]|опис|называ)',p) for p in parts[1:]):
        return '\n\n'.join(sentences(cap(p)) for p in parts)
    if len(BREAK.findall(raw))==1 and re.search(
            r'\b(?:появился|оста[лт]\w*|встав\w*|добав\w*|напиш\w*|писа\w*|пропал|есть|нужен|нача\w*|про|этот|под|на|в|откро\w*|поменя\w*|каждый|перен\w*|удал\w*|выдел\w*|постав\w*|чита\w*|сдела\w*) новый абзац[.!?]',raw,re.I):
        return raw
    if re.match(r'^Новый абзац (?:в |на |со? |про |из |для |не |помо|содерж|долж|начина|занима|отдел|появ|получи)',raw) and raw.count('.')<=2:
        return raw


def action_sections(s):
    """Повторяющиеся пары «заголовок, действия» или «заголовок:
    действия». Первый глагол должен находиться после разделителя,
    иначе слово перед запятой может быть частью действия.
    """
    parts=re.split(r'[.;] ',s.rstrip('.'))
    if len(parts)<2: return
    result=[]
    for part in parts:
        header,sep,body=re.split(r'([,:]) ',part,maxsplit=1) if re.search(r'[,:] ',part) else ('','','')
        if not re.fullmatch(r'[\w-]+(?: [\w-]+){0,2}',header) or not re.match(r'(?:не )?'+VERB+r' ',body,re.I): return
        if re.match(r'^(?:первое|второе|вопрос|ответ|затем|далее|если|когда|список|чек-лист|чтобы|пока|'+VERB+r')\b|\d',header,re.I): return
        if re.search(r'\b(?:попросил\w*|сказал\w*|предложил\w*|советует|решил\w*)\b',header,re.I): return
        result.append('• '+header)
        for action in re.split(r'(?:, | и )(?=(?:не )?'+VERB+r' )',body,flags=re.I):
            result.append('  ◦ '+cap(action))
    return '\n'.join(result)


def alternating_sections(s):
    """Параллельные заголовки и действия. В явных парах «Тема.
    Сделать X. Тема. Сделать Y.» действие не переходит к соседнему
    заголовку. Условие и альтернатива остаются единым подпунктом.
    """
    chunks=re.split(r'[.;] +',s.rstrip('.'))
    if len(chunks)<4 or len(chunks)%2: return
    out=[]
    for title,body in zip(chunks[::2],chunks[1::2]):
        if not re.fullmatch(r'[\w-]+(?: [\w-]+)?',title) or re.match(r'(?:'+VERB+r'|[Нн]е|Первое|Второе|Третье|Чек-лист|Список)\b',title,re.I): return
        if not re.match(r'(?:не )?'+VERB+r' ',body,re.I): return
        out.append('• '+cap(title))
        out.extend('  ◦ '+cap(p) for p in re.split(r', (?=(?:не )?'+VERB+r' )',body,flags=re.I))
    return '\n'.join(out)


def grouped_actions(s):
    # Распознаватель поставил точку после заголовка из предлога
    # с существительным. Одинаковая структура двух или трёх частей
    # позволяет извлечь группы, не меняя состав действий и порядок.
    if re.search(r'\b(?:если|пока|иначе|затем|чтобы|а потом)\b',s,re.I): return
    heads=list(re.finditer(r'(?:^|[.;] )((?:В|На|К|Под|С|За|Перед|У|До|После|Для) [\w-]+)[.,:]? (?=(?:не )?'+VERB+r' )',s,re.I))
    if len(heads)<2 or heads[0].start()!=0: return
    lines=[]
    for i,m in enumerate(heads):
        lines.append('• '+cap(m[1]))
        body=s[m.end():heads[i+1].start() if i+1<len(heads) else None].rstrip('.,;')
        actions=re.split(r'(?:[,.] | и )(?=(?:не )?'+VERB+r' )',body,flags=re.I)
        if any(re.search(r'\. [А-ЯЁ]',v) for v in actions): return
        lines.extend('  ◦ '+cap(act) for act in actions)
    return '\n'.join(lines)


def grammatical_marks(s):
    """Уточняем только границы, подтверждаемые формой соседних
    слов. У «пока не знаю» без главного предложения запятая лишняя.
    «Не начинайте ... пока не придёт ...» содержит два сказуемых.
    """
    s=re.sub(r'\b(спросил[аи]?|уточнил[аи]?|интересовал(?:ся|ась|ись)) (\w+) ли ',r'\1, \2 ли ',s)
    s=re.sub(r'(?m)^((?:Теперь (?:про|о|об) \w+)) новый абзац ',r'\1. Новый абзац ',s)
    s=re.sub(r'(?i)(\w+(?:ай|йте|те|й|ите|ть|ти|шь|ждём|ём|ем|им)) пока не (?=\w+(?:шь|ете|ите|ется|ут|ит|ет|ёт)\b)',r'\1, пока не ',s)
    s=re.sub(r'(?i)(\b(?:не|пока) \w+(?:й|йте|ть|ти|ай|ешь|ем|им)), (у \w+ нет|они не|он не|она не|это не) ',r'\1: \2 ',s)
    s=re.sub(r'(?im)^(Ответ: (?:Да|Нет)) (?=(?:но |[а-яё-]+ (?:открыт|закрыт|свобод|готов|нач|есть|буд|уже |можно |там |не |на |в |только )))',r'\1, ',s)
    s=re.sub(r'(?i)\b(проверяем|проверить|проверь|уточним|узнаем|посмотри) (не \w+ ли )',r'\1, \2',s)
    s=re.sub(r'\b([аАиИ]), пока ',r'\1 пока ',s)
    s=re.sub(r'(?i)(\bне \w+(?:й|йте|и|те|ть|шь|йте)(?: \w+){0,3}) пока (?=(?:мы|он|она|они|его|вы|я|всё|ты|здесь|там|это)\b)',r'\1, пока ',s)
    # Запятая и вопросительный знак перед ремаркой не меняют
    # регистр глагола автора. Имя автора пишется с прописной.
    s=re.sub(r'(»[,?!]? — )([А-ЯЁ])([а-яё]+) (?=[А-ЯЁ])',lambda m:m[1]+m[2].lower()+m[3]+' ' if re.fullmatch(SAID+'|сообщил[аи]?',m[2].lower()+m[3]) else m[0],s)
    s=re.sub(r'\b(Если \w+ (?:закрыт[аоы]?|открыт[аоы]?|готов[аоы]?|занят[аоы]?|свобод[еаын]+|отменён|\w+(?:ит|ет|ёт|ут|ют|тся))) (?=(?:не |мы |я |\w+(?:ём|ем|им|йте|ите|ай|ой)\b))',r'\1, ',s)
    s=re.sub(r'(?<=\w)(?<!\bне)(?<!\bто)(?<!\bдля того) чтобы ', ', чтобы ',s)
    s=re.sub(r'(?i)\b(не \w+(?:йте|ите|ать|ай|ь) [\w-]+) пока (?=\w+(?:ет|ит|тся|ют|ят|ут) [\w-]+)',r'\1, пока ',s)
    s=re.sub(r'(?i)(\bесли [\w-]+ \w+(?:ют|ут|ят|ат|ит|ет|ёт|ется|ётся|тся)) (мы|я|он[аи]?|вы|ты|нам|они|тогда) ',r'\1, \2 ',s)
    s=re.sub(r'(?i)(\bне \w+(?:йте|ай|ть|ём|ем|им|и|й)(?: [\w-]+){0,2}) (он[аи]?|это) (?=(?:не |уже |слишком |быстро )?[\w-]+(?:ет|ется|ят|ют|утся|ятся|ит)\b)',r'\1: \2 ',s)
    s=re.sub(r'(?i)(\bчто [^.!?,\n]+) и ((?:сказал|добавил|попросил|уточнил|продолжил)[аи]?: «)',r'\1, и \2',s)
    s=re.sub(r'(?i)(\b(?:начинается|заканчивается|начнётся) со слова) ([\w-]+)(?=[.!?,])',r'\1 «\2»',s)
    s=re.sub(r'(?m)^С уважением,? ((?:ваш[аи]?|тво[йяи]) [^\n,!?]+?)\.?$',r'С уважением,\n\1',s)
    s=re.sub(r'(?m)^(Теперь (?:о|об|про) [\w-]+ [\w-]+), (?=(?:мы|он[аи]?|его|её|я|уже|их|нам) )',r'\1: ',s)
    # Явное состояние после временного союза позволяет отделить
    # придаточную часть от отрицательного повеления или обещания.
    s=re.sub(r'(?i)(\bне \w+(?:й|йте|ите|ёт|ет|ут|ят|ют|тся)(?: [\w-]+){1,3}) пока (?=(?:в |на |у )?\w+ (?:открыт|закрыт|темно|светло|шумно|тихо|сыро|мокро|слышно|занят|свобод|горяч|холодно))',r'\1, пока ',s)
    s=re.sub(r'(?i)(\b\w+(?:ли|ла|л) [а-яё-]+) (он[аи]? пока не )',r'\1, \2',s)
    s=re.sub(r'(?i)\b(Тот|Те|Та|То) что (?=у |в |на |слева|справа)',r'\1, что ',s)
    s=re.sub(r'(?m)(Если [\w-]+ \w+(?:ют|ут|ят|ат|ит|ет|ёт))\. ([А-ЯЁ][а-яё-]+) (?=\w+(?:им|ем|ют|ут|ят|ат|ит|ет|ёт)\b)',
             lambda m:m[1]+', '+m[2].lower()+' ' if m[2].endswith(('ку','ки','цы','ты','му','ну','гу','ды','бу')) else m[0],s)
    s=re.sub(r'(?m)^(Что до [\w-]+) (?=\w+(?:ём|ем|им|йте|ется)\b)',r'\1, ',s)
    s=re.sub(r'(?m)^(Кстати, (?:про|о|об) [\w-]+) (?=\w+ )',r'\1: ',s)
    s=re.sub(r'(?i)(\bесли [\w-]+ \w+(?:ют|ут|ят|ат|ит|ет|ёт)) (?=\w+ (?:придётся|потребуется|надо|нужно|можно)\b)',r'\1, ',s)
    s=re.sub(r'(?m)^(Что до [\w-]+)\. (Её|Его|Их|Она|Он|Они|Мы|Я) ',lambda m:m[1]+': '+m[2].lower()+' ',s)
    s=re.sub(r'(?i)(\b(?:пока )?не \w+(?:ем|им|ём)) (?=(?:ждём|ждем|ожидаем|сначала|проверяем) )',r'\1, ',s)
    s=re.sub(r'(?i)\b(\w+(?:ем|им|ём|ут|ют|ят|ется|ится|й|йте|ите) [\w-]+) если (?=\w+ не \w+)',r'\1, если ',s)
    # Косвенный вопрос и граница условия перед местоимением.
    s=re.sub(r'(?i)\b(уточнил[аи]?|пояснил[аи]?|объяснил[аи]?|покаж(?:и|ешь|ите|ет)|расскаж(?:и|ешь|ите|ет))( (?:мне|нам|ему|ей|им))? (когда|где|зачем|куда|как|откуда|почему) (?!(?:будто|раз|только)\b)',r'\1\2, \3 ',s)
    s=re.sub(r'\b(Если [\w-]+(?:ет|ёт|ит|ут|ют|ат|ят|тся) [\w-]+) (он[аои]?|их|ему|её|его|я|мы|вы|ты|мне|нас|вам) ',r'\1, \2 ',s)
    s=re.sub(r'(?m)^Кстати (?=\w)','Кстати, ',s)
    s=re.sub(r'(?i)(\bне \w+(?:йте|айте|ите|ай|й|ть) [\w-]+) пока (?=\w+ (?:открыт|закрыт|занят|горяч|мокр|сыр|готов))',r'\1, пока ',s)
    # У частиц и цельных союзов нет внутренней запятой.
    s=re.sub(r'(?<=\w), хотя бы ', ' хотя бы ',s)
    s=re.sub(r'\b([Сс]мотря), (что|когда|как|како\w*|где|куда)\b',r'\1 \2',s)
    s=re.sub(r'(?m)^(Ответ: (?:Да|Нет)) (?=через |по |под |к |только |когда |потому )',r'\1, ',s)
    s=re.sub(r'(?m)^(Что до (?:[а-яё-]+ ){0,2}[а-яё-]+) (?=(?:он|она|они|оно|мы|я|её|его|их|нас|ему|нам) )',r'\1, ',s)
    s=re.sub(r'(?m)^((?:Теперь (?:про|о|об)|По) [а-яё-]+), (?=[а-яё-]+ )',r'\1: ',s)
    s=re.sub(r'(?<!\bне)(?<=\w) потому что ', ', потому что ',s)
    s=re.sub(r'(\w+ть) пока (?=\w+ \w+(?:ая|ое|ые|ый|ит|ет|ёт|ут|ют)\b)',r'\1, пока ',s)
    # Продолжение предложения после вставки авторской ремарки.
    s=re.sub(r'(, — [^«»\n,.!?]+, — )(Я|Её|Его|Им|Они|Мы|Вы|Он|Она|Оно|Это|То|Тогда|Потом|Нам|Их|Ты|Ему|Вам|Мне)\b',
             lambda m:m[1]+m[2].lower(),s)
    if re.search(r'(?m)^\d+\. ',s):
        s=re.sub(r'(?m)^(\d+\. [^.?!\n]+) (это (?:пригодится|важно|поможет|нужно будет|займёт))\b',r'\1 — \2',s)
        s=re.sub(r'(?im)\b(проверить|узнать|уточнить|посмотреть) (есть|будет|нужно|можно|остались) ли ',r'\1, \2 ли ',s)
        s=re.sub(r'(?m)\bли ([^,\n.]+), (рядом|поблизости|внутри|снаружи)\.',r'ли \1 \2.',s)
    s=re.sub(r'\b(решил[аи]?|обещал[аи]?|предупредил[аи]?|договорились|объяснил[аи]?|сказал[аи]?) что ',r'\1, что ',s,flags=re.I)
    s=re.sub(r'(?im)^([^\n.?!,]*\b(?:не )?\w+(?:йте|ите|ай|й|ть|ется|ётся|ются|им|ем|ём|ать|аться|нём|ёт|ут|ет|ит)\b[^.?!,\n]*) пока не (?=\w+(?:т|ся|м)\b)',r'\1, пока не ',s)
    s=re.sub(r'(?i)(\bне \w+(?:т|м|йте|ите|й|ся)(?: \w+){0,5}) пока не (?=\w+(?:т|м|ся)\b)',r'\1, пока не ',s)
    s=re.sub(r'(?<=\w) пока не (?=\w+(?:утся|ется|ётся|нут|дёт|дет|едут|дут|тся)\b)',', пока не ',s)
    s=re.sub(r'\b(объясняет|объясняется|объясняют|подскажет|объясню|объясним|расскажем|понятно|расскажет|покажу|подскажи|поясни) (как|где|что|кто|какие|почему|зачем|когда)\b',r'\1, \2',s,flags=re.I)
    s=re.sub(r'\b(Если (?:\w+ ){0,3}\w+(?:ет|ёт|ут|ит|ат|ят|ется|ится|утся)) (?=(?:мы |я |\w+(?:ем|ём|им|йте|ите)\b))',r'\1, ',s)
    s=re.sub(r'\b(Если \w+(?:ёт|ет|ит) \w+) (?=\w+(?:имся|емся|ёмся|ем|ём|им)\b)',r'\1, ',s)
    if '  ◦ ' in s:
        # Применяется и к веткам с явно продиктованными заголовками,
        # где форматирование идёт без нейронной разметки.
        s=re.sub(r'(?im)^(  ◦ (?:не )?'+VERB+r' [^,\n]+?) и ((?:не )?'+VERB+r' [^,\n]+)$',
                 lambda m:m[0] if re.search(r'\b(?:если|или|чтобы|пока|либо|вместе|затем)\b',m[0]) else m[1]+'\n  ◦ '+cap(m[2]),s)
    s=re.sub(r'(?<=\w) кстати (?=\w)',', кстати, ',s)
    s=re.sub(r'(?m)^((?:С уважением|С благодарностью|С наилучшими пожеланиями|Всего доброго),)[ \n]+((?:[Оо]тдел|[Кк]оманда|[Кк]оллектив|[Оо]ргкомитет|[Рр]едакция|[Аа]дминистрация|[Сс]лужба)\b[^\n]*)$',lambda m:m[1]+'\n'+m[2][0].lower()+m[2][1:].rstrip('.'),s)
    s=re.sub(r'(?m)^((?:Добрый день|Доброе утро|Добрый вечер|Здравствуйте))[.!]\n\n((?:Дорог|Мил|Уважаем)\w* [^.!?\n]+)[.!] ',lambda m:m[1]+', '+m[2][0].lower()+m[2][1:]+'!\n\n',s)
    s=re.sub(r'(?m)(^|«|: )А, если ',r'\1А если ',s)
    s=re.sub(r'\b((?:сказал|предупредил|ответил|объяснил|написал|сообщил)[аи]?, что [^.!?,\n]+?) и ((?:попросил|добавил|напомнил|уточнил)[аи]?) ',r'\1, и \2 ',s)
    s=re.sub(r'(?m)^(Ответ: (?:Нет|Да)) (?=(?:\w+(?:ем|ём|им|йте|ите|ет|ёт|ут|ют|ается)|если|тогда|сегодня|завтра|ещё|пока)\b)',r'\1, ',s)
    s=re.sub(r'(?<=[\w]) а (?=(?:ширина|высота|длина|он|она|они|мы|вы|я|ты|там|потом|сейчас|теперь|здесь|не)\b)',', а ',s)
    s=re.sub(r'\b(Если \w+ (?:закрыт[аоы]?|открыт[аоы]?|готов[аоы]?|занят[аоы]?|свобод[еаын]+|отменён|будет)) (?=(?:мы |едем |идём |выезжаем |берём |начинаем |ждём ))',r'\1, ',s)
    s=re.sub(r'(?m)^(Дорогие|Уважаемые|Милые) ([А-ЯЁ])([а-яё]+[ыия])(?=[,!])',lambda m:m[1]+' '+m[2].lower()+m[3],s)
    s=re.sub(r'(?m)^((?:Добрый день|Добрый вечер|Доброе утро|Привет|Здравствуйте), )(Тренер|Доктор|Мама|Папа|Друзья|Ребята|Коллеги)(?=[.!])',lambda m:m[1]+m[2].lower(),s)
    s=re.sub(r'(?m)(?:^|(?<=[.!?] ))([А-ЯЁ][а-яё-]+), пока не (\w+(?:им|ем|ём|ите|йте))([.!])',r'\1 пока не \2\3',s)
    s=re.sub(r'\b([Тт]олько|[Дд]аже), если ',r'\1 если ',s)
    s=re.sub(r'(?m)(\b(?:закрыли|открыли|оставили|убрали|дует|поместится|встанет|заедает|положили|сняли|сложи|убери|положи|выключи|забери|не влезет|не помещается) (?:[\w-]+ ){0,2}[\w-]+) (он|она|оно|они|её|его|их) (?=(?:уже |ещё |слишком |просто |неустойчи|перекосил|потемнел|нужен |не чита|занимает ))',r'\1: \2 ',s)
    # Двоеточие перед пояснением требует законченной первой
    # части. В «К вечеру там прохладнее» слева только обстоятельство.
    s=re.sub(r'(?i)(\b\w+(?:ёт|ет|ит|ют|ут|ется|ётся|лась|лся|ли|ём|ем|им)(?: [\w-]+){0,4}) (там|туда) (?=(?:меньше |больше |тише\b|суше\b|проще\b|теплее\b|прохладнее\b|\w+(?:им|ем|ём|ел|ала|тся)\b))',r'\1: \2 ',s)
    # Подпись после самостоятельной заключительной формулы.
    s=re.sub(r'(?m)^((?:Крепко |Нежно |Искренне |Всех )?(?:[Оо]бнимаю|[Цц]елую|[Бб]лагодарю)), ([А-ЯЁ][а-яё-]+)\.?\Z',r'\1,\n\2',s)
    s=re.sub(r'(?i)\b(решим|решили|обсудим|обсудили|определим|уточним|подумай|выберем) (что|куда|где|как|когда|зачем|кому) (?=(?:не )?\w+(?:ть|ться|ти|чь)\b)',r'\1, \2 ',s)
    # Условия в начале предложения со второй частью «сначала...»
    # и краткие ответы, где «пока» – наречие времени.
    s=re.sub(r'\b(Если \w+(?:ется|ётся|ет|ёт|ит|ут|ют|тся) [^,.\n!?]+?) (сначала|тогда|обязательно) ',r'\1, \2 ',s)
    s=re.sub(r'(?m)^(Ответ: )?(Их|Его|Её|Это|Нас|Вас|Меня|Тебя|Мы|Я|Они), пока не ',r'\1\2 пока не ',s)
    return re.sub(r'(?<=\w) смотря (?=что |как |где |когда |кто |какой |чем )',', смотря ',s)


def two_questions(s):
    # Когда один вопросительный знак пропущен, отделяем первую
    # реплику только с явным ответом или маркером второго вопроса.
    if s.count('?')!=1 or not s.endswith(('.','!')) or re.search(r'\b'+SAID+r'\b',s,re.I): return
    m=re.fullmatch(r'(?:Вопрос )?([^.?]+)\. (?:Вопрос )?([^?.]+\?) (?:Ответ )?(.+)',s)
    if not m: return
    first,nextq,answer=m.groups()
    if not re.match(r'(?:Где|Что|Кто|Куда|Как|Когда|Сколько|Почему|Зачем|Буде\w+|Можно|Нуж\w+|Есть|Вы|Мы|Ты|Успеем|Подойдёт|Разрешено|Осталось)\b',first,re.I): return
    pair=re.fullmatch(r'(.+?)[, ]+((?:да|нет|конечно|ответ)\b.+|(?:да|нет))',first,re.I)
    if not pair and '. Вопрос ' in s: pair=re.fullmatch(r'([^,]+), (.+)',first)
    if not pair: return
    q,a=pair.groups()
    a=re.sub(r'^ответ[:,]? ','',a,flags=re.I)
    if len(q.split())<2 or not a: return
    return dialog(cap(q)+'? '+sentence(a)+' '+cap(nextq)+' '+sentence(answer))


def explicit_actions(s):
    # Явные заголовки чек-листа дают более сильный сигнал, чем
    # общая вероятность списка. Не отделяем объект через союз «и».
    m=re.fullmatch(r'(?:Чек[- ]лист|Список дел)[:. ]+(.+)',s,re.I)
    if not m: return
    parts=re.split(r'(?:, | и |\. )(?=(?:не )?'+VERB+r' )',m[1].rstrip('.'),flags=re.I)
    if len(parts)<2 or any(not re.match(r'(?:не )?'+VERB+r' ',p,re.I) or '. ' in p for p in parts): return
    if any(re.search(r'\b(?:если|когда|пока|либо|или|вместе|чтобы)\b',p,re.I) for p in parts[:-1]): return
    return '\n'.join('☐ '+cap(p) for p in parts)


def coherent_structure(raw,result):
    """Контракт разметки после всех веток, включая быстрые правила.
    Сопоставляем структуру с диктовкой, не пытаясь дописать
    отсутствующее содержание пункта или ответа.
    """
    if result==raw: return result
    if re.search(r'(?m)^\d+\. *$|^☐ *$|^[•◦] *$',result): return raw
    # Союз нельзя отрывать от условия выбором границы. Если
    # пункт включает явное «только если», восстанавливаем целиком
    # произнесённую связь и сохраняем отрицание.
    if re.search(r'\b(?:только|даже) если ',raw,re.I):
        result=re.sub(r'\b(но|и|а), (только|даже) если ',r'\1 \2 если ',result)
        result=re.sub(r'\b(но|и|а),? (только|даже) если[.?!]\s+([А-ЯЁ][а-яё-]*)',
                      lambda m:m[1]+' '+m[2]+' если '+(m[3].lower() if m[3].lower() in
                      ('он','она','они','мы','я','оно','это','там','тут','не','в','на','вы','ты') else m[3]),result)
    # Двойные имена или названия в подписи не разбиваются
    # на формулу прощания и ещё одну подпись.
    last=re.search(r'\bС уважением,? ([А-ЯЁ][а-яё-]+ [А-ЯЁ][а-яё-]+)\.?$',raw)
    if last and 'С уважением,' in result:
        result=re.sub(r'С уважением,\s+[А-ЯЁ][а-яё-]+,?\s+[А-ЯЁ][а-яё-]+\.?$',lambda m:'С уважением,\n'+last[1],result)
    # Разметка не должна создавать заглавную букву у местоимения
    # или переносить запятую внутрь союза «потому что».
    if 'если ' in raw:
        result=re.sub(r'\bесли (Его|Её|Их|У|Мы|Вы|Он|Она|Они|Там|Нам|Ей|Ему|Этот)\b',
                      lambda m:m[0].lower() if m[0].lower() in raw else m[0],result)
    if ' потому что ' in raw and 'потому, что' in result:
        result=re.sub(r'(?<=\w) потому, что ', ', потому что ',result)
        result=re.sub(r'(потому что \w+): (\w+)',lambda m:m[1]+' '+m[2] if m[1]+' '+m[2] in raw else m[0],result)
    # Условие начинается с «если». Сеть иногда принимает
    # предикативное наречие после места за географическое имя.
    # Рассматриваем погодные условия лишь там, где заглавной
    # буквы не было в надиктованном тексте.
    result=re.sub(r'\b(?:Ветрено|Тепло|Сыро|Душно|Жарко|Тихо|Холодно|Светло|Облачно|Солнечно|Сухо|Темно|Скользко|Пасмурно|Мокро)(?=,)',
                  lambda m:m[0].lower() if ' '+m[0].lower()+',' in raw and ' '+m[0]+',' not in raw else m[0],result)
    if '☐ ' in result:
        if raw.startswith('Список дел') and result.startswith('☐ '):
            result='Список дел:\n'+result
        result=re.sub(r'^(Дела [^:.\n]+)\n☐ ',r'\1:\n☐ ',result)
        # В «нож и вилку положи на стол» объект стоит перед
        # единственным действием, перечисления поручений нет.
        if (re.fullmatch(r'[^.,:!?\n]+\.',raw) and len(re.findall(r'\b'+VERB+r'\b',raw,re.I))==1
                and ' и ' in raw and not re.search(r'список|чек-лист|дела',raw,re.I)
                and not re.match(r'(?i)^(?:не )?'+VERB+r'\b',raw)):
            return raw
        # Два действия с общим зависимым словом – один пункт.
        result=re.sub(r'(?im)^(☐ '+VERB+r')\n☐ ('+VERB+r') ',
                      lambda m:m[1]+' и '+m[2].lower()+' ' if m[1][2:].lower()+' и '+m[2].lower()+' ' in raw.lower() else m[0],result)
        # Предложная группа без действия должна остаться с объектом
        # («сложить отвёртки и винты в коробку»).
        result=re.sub(r'\n☐ ((?:В|На|За|Из|Для|У|Под|К|По|До|От|Без|С|Через) [^\n]+)',
                      lambda m:m[0] if re.search(r'\b'+VERB+r'\b',m[1],re.I)
                      else ' '+m[1][0].lower()+m[1][1:],result)
        result=re.sub(r'\. И ((?:не )?'+VERB+r' )',lambda m:'\n☐ '+cap(m[1]),result)
    if '  ◦ ' in result:
        # В пределах одной именной группы разделяем два
        # самостоятельных предмета. Сочетания «взять мяч и сетку»,
        # отрицания, выбор или условие относятся к одному пункту.
        def items(m):
            left,right=m.groups()
            if re.search(r'\b(?:или|либо|когда|если|не|вместе|без учёта)\b',m[0],re.I): return m[0]
            if re.match(VERB+r'\b',left,re.I) and not re.match(VERB+r'\b',right,re.I): return m[0]
            if re.search(r'\b(?:для|с|по|на|в|из|без) \w+$',left,re.I) and len(right.split())==1: return m[0]
            if re.search(r'\b\w+(?:ая|ое|ые|ую|ый|ий|ая|ей|ой|ом|ые|ых)$',left,re.I) and ' ' not in left: return m[0]
            return left+'\n  ◦ '+cap(right)
        result=re.sub(r'(?m)(?<=  ◦ )([^,\n]+?) и ([^,\n]+)$',items,result)
        # Инфинитив, зависимый от просьбы или намерения, сам
        # по себе не начинает новое дело. В исходной диктовке
        # между ними нет союза или знака перечисления.
        result=re.sub(r'(?im)\b(попроси(?:ть|те)?|постарайся|предложи(?:ть|те)?|попробуй(?:те)?|обещай|нужно|можно|успеть)\n  ◦ (\w+ть(?:ся)?)\b',
                      lambda m:m[1]+' '+m[2].lower() if m[1].lower()+' '+m[2].lower() in raw.lower() else m[0],result)
        # Сохраняем явное двоеточие после предложной группы. Для
        # однословных заголовков принят формат без знака. Иногда
        # промежуточная разметка уже отделила группу переносом.
        result=re.sub(r'(?m)^• ([^:\n]+)$',lambda m:m[0]+':' if m[1]+': ' in raw and re.match(r'(В|На|До|После|К|Для|Перед|Из|С|Со|По|Под|У) ',m[1]) else m[0],result)
        # При параллельных заголовках с одним предлогом отдельное
        # предложение внутри последней группы, не имеющее такого
        # предлога и двоеточия, может быть продолжением перечня.
        groups=result.split('\n• ')
        if len(groups)>2 and re.match(r'^• (?:Для|На|В|К|Под|После|У) ',groups[0]):
            prep=groups[0].split()[1]
            last=groups[-1].split('\n')[0]
            if (all(g.removeprefix('• ').startswith(prep+' ') for g in groups[:-1])
                    and last+', ' in raw and re.fullmatch(r'[А-ЯЁ][а-яё-]+ (?:для|с|без|из|под|на) [\w-]+',last)):
                result='\n• '.join(groups[:-1])+'\n  ◦ '+groups[-1]
        # При нескольких действиях в одной группе разрываем только
        # между глаголами, не перед объектами и обстоятельствами.
        result=re.sub(r'(?im)^(  ◦ (?:не )?'+VERB+r' [^\n,]+), (?=(?:не )?'+VERB+r' )([а-яё])',
                      lambda m:m[1]+'\n  ◦ '+m[2].upper(),result)
    if re.search(r'(?m)^\d+\. ',result):
        # У заключительного пояснения могла сдвинуться граница
        # предложения. Восстанавливаем исходную запятую при совпадении
        # слов до неё и до явного подлежащего в следующей части.
        # Иначе меняется предмет поручения: «у старой модели …»
        # ошибочно становится характеристикой проверяемой вещи.
        for m in re.finditer(r'(\w+), ((?:у|на|в|для|под|из|около|после|до|при|без) (?:[\w-]+ ){1,3})(он|она|они|мы|ты|я|его|её|их|это) ',raw):
            shifted=m[1]+' '+m[2].rstrip()+'. '+cap(m[3])+' '
            result=result.replace(shifted,m[0])
            for gap in ('.\n\n','. '):
                result=result.replace(m[1]+gap+cap(m[2])+m[3]+' ',m[0])
        result=re.sub(r'(?m)^(\d+\. [^\n]+)\n\n(Это зависит от |Это касается только |Это нужно для )',r'\1 \2',result)
        result=re.sub(r'(\w+)\.\n\n([А-ЯЁ][а-яё-]+ не \w+ть[.!])\Z',
                      lambda m:m[1]+', '+m[2].lower() if raw.endswith(m[1]+', '+m[2].lower()) else m[0],result)
        # Сохранить уточнение места или причины, отделённое запятой
        # от объекта в исходной записи. Не восстанавливать знаки
        # между пунктами или в изменённых числах.
        for part in re.finditer(r'(\w+), ((?:на|в|под|за|у) \w+ \w+)(?=[.!?])',raw):
            result=result.replace(part[1]+' '+part[2],part[0])
    if ', пока ничего ' in result and ' пока ничего ' in raw:
        result=result.replace(', пока ничего ', ' пока ничего ')
    # Предложное уточнение условий в пункте иногда ошибочно
    # превращается в самостоятельный абзац. Не склеиваем реальный
    # переход, если диктующий завершил предыдущее предложение.
    if re.search(r'(?m)^\d+\. ',result):
        result=re.sub(r'(\w+)\.\n\n(При|Под|Без|Для|Перед|Во время|Вместе с) ([^\n.]+)',
                      lambda m:m[1]+' '+m[2].lower()+' '+m[3] if m[1]+' '+m[2].lower()+' '+m[3] in raw else m[0],result)
    if '☐ ' in result:
        result=re.sub(r'(?m)^(☐ [^,\n]+?)(?<! только)(?<! даже) если ',r'\1, если ',result)
    if re.search(r'(?m)^\d+\. ',result):
        # Общий итог после перечня относится ко всему списку.
        result=re.sub(r'\. (Общий итог|Общий вывод|Итог|Вывод)\.\s+([А-ЯЁ][а-яё-]+)',
                      lambda m:'.\n\n'+m[1]+': '+(m[2].lower() if m[2] in ('Нужно','План','Мы','Все','Всё','Это','Теперь','Я','Осталось','Ничего') else m[2]),result)
        # «Оба» и «обе» ссылаются на предыдущий выбор,
        # продиктованный внутри последнего пункта.
        result=re.sub(r'(?m)^(\d+\. [^\n]+ или [^\n]+)\.\n\n(Оба|Обе) (не [^\n]+)$',
                      lambda m:m[1]+', '+m[2].lower()+' '+m[3] if ', '+m[2].lower()+' '+m[3] in raw else m[0],result)
        # Обобщающая фраза о завершении работ относится ко всему
        # перечню, даже без слова «итог». Второе предложение о том,
        # как выполнить последнюю задачу, при этом остаётся в пункте.
        result=re.sub(r'(?m)^(\d+\. [^\n]+?[.!?]) (Больше (?:пока )?ничего |[А-ЯЁ][а-яё-]+ готов[аоы]? к )(?=[^\n]*\Z)',r'\1\n\n\2',result)
        # Маркеры списка заменяют разделители между пунктами.
        # Сохраняем запятую внутри пункта перед пояснением.
        for part in re.finditer(r'(\w+), ((?:на|от|под|за|для|в|с) (?:н[её]м|ней|них|него|них|неё|ими) (?:мы|я|вы|он|она|они|ты) )',raw):
            result=result.replace(part[1]+' '+part[2],part[0])
    if '☐ ' in result and ', только ' not in raw:
        result=re.sub(r'(?m)^(☐ [^\n]+), только (?=(?:на|в|с|под|для|до|после|перед) )',r'\1 только ',result)
    # Позиция местоимения задаётся конструкцией «есть ли она…».
    # На границе настоящего предложения точку не убираем.
    result=re.sub(r'\bли\. (Она|Он|Они|Мы|Я|Вы|Ты|Оно)\b',
                  lambda m:'ли '+m[1].lower() if 'ли '+m[1].lower() in raw else m[0],result)
    result=re.sub(r'(?m)^(И ещё (?:про|о|об) [^.!?\n]+\.)\n\n',r'\1 ',result)
    # Новая запятая перед «пока» возможна при двух предикатах.
    # В «его пока не забираем» слово означает «пока что».
    if ', пока не ' in result and ', пока не ' not in raw:
        result=re.sub(r'(?m)(^|[.!?,] )([^.,!?\n]+), пока не (\w+(?:ют|ят|ит|им|ем|ём|ут|й|те))\b',
                      lambda m:m[0] if re.search(r'\b(?:не|нельзя|нужно|можно|стоит|[\w-]+(?:ём|ем|йте|ите|ть|ться|ется|ётся|юсь|ай|имся|ат|ут|ят|ют|ит|ет))\b',m[2],re.I) else m[1]+m[2]+' пока не '+m[3],result)
    if '\n\n' in result and not re.search(r'(?m)^(?:Вопрос:|Ответ:|☐|◦|•|\d+\.)|[«»:]',result) and not BREAK.search(raw):
        # Когда из четырёх предложений получились три абзаца,
        # связка второй темы чаще всего обрывается после первой фразы.
        parts=result.split('\n\n')
        if len(parts)==4 and all(re.fullmatch(r'[^.!?]+\.',x) for x in parts) and not re.search(r'(?m)^(?:Кстати|Теперь|Отдельно|Далее|А теперь|Что до|Наконец|Затем)\b',result):
            result=parts[0]+' '+parts[1]+'\n\n'+parts[2]+' '+parts[3]
        if len(parts)==3 and len(re.findall(r'[.!?]',parts[0]))==2 and all(part.count('.')==1 for part in parts[1:]) and not re.match(r'Теперь|Кстати|Отдельно|И ещё|Что до|Наконец|Затем',parts[-1]):
            result=parts[0]+'\n\n'+parts[1]+' '+parts[2]
    if result.startswith('Вопрос: '):
        # В просьбе заимствовать вещь повествователь может дать
        # пояснение от первого лица. Не создаём второго собеседника.
        if re.fullmatch(r'(?:Можно|Дашь|Дадите|Одолжишь|Не мог(?:ли|ла)? бы|У тебя|Нет ли|Не найдётся) [^?!.\n]+\? (?:Я|Мы|У меня|У нас|Мне|Нам|Мой|Моя|Мои) [^?!.\n]+[.!]',raw) and not re.search(r'\b(?:да|нет|дам|дадим|разрешаю|позволяю|согласен|против|могу дать)\b',raw.split('?')[1],re.I):
            return raw
        # Разметка пар не может начинать рассказ без вопросов
        # или ответов, сохраняя прочие абзацы.
        if '?' not in result and 'Ответ: ' not in result and not re.match('Вопрос',raw,re.I):
            result=result.removeprefix('Вопрос: ')
        if re.search(r'(?m)^Вопрос: .*\. (?:Вопрос|Ответ|Да|Нет)\b',result):
            return raw  # Не включаем в вопрос вторую реплику.
        result=result.replace(',?', '?')
    if ': ' in result and '\n' in result and not re.search(r'(?m)^(?:Вопрос|Ответ): ',result):
        # Имя и название – содержимое целого поля. Не меняем регистр
        # слов внутри него и не берём номер группы в кавычки.
        # Имя объекта после назначения не является продолжением
        # названия поля. И наоборот, явная пауза после «Материал
        # детали» относится к целому заголовку.
        result=re.sub(r'(?m)^Место (урочище|деревня|село|посёлок|город|станция|парк|улица|площадь|переулок|озеро|река): (?=[А-ЯЁ])',r'Место: \1 ',result)
        result=re.sub(r'(?m)^(Материал|Цвет|Размер|Диаметр|Дата|Номер): (\w+) ([А-ЯЁ]\w+)$',
                      lambda m:m[1]+' '+m[2]+': '+m[3].lower() if m[1]+' '+m[2]+'. '+m[3] in raw and m[1] in ('Материал','Цвет') else m[0],result)
        # Образовательные названия обычно начинаются со слов
        # «основы», «практика», «введение», которые не входят
        # в наименование поля «Курс».
        result=re.sub(r'(?m)^(Курс|Тема|Дисциплина|Предмет|Занятие) (основы|введение|практика|теория|история|азы|секреты|искусство|освоение): ',r'\1: \2 ',result)
        result=re.sub(r'(?m)^((?:Староста(?: группы| класса)?|Конечная остановка|Остановка|Наставник): )([а-яё])',
                      lambda m:m[1]+m[2].upper() if not re.match(r'(?:не |нет|неизвест|под |у |возле |около )',result[m.start(2):]) else m[0],result)
        # Отличаем дополнение имени поля от содержимого.
        # «Тема письма» – устойчивая подпись. За самостоятельной
        # «Темой» географическое название или определение должно
        # целиком остаться в значении. Явное двоеточие диктовки
        # важнее догадки, основанной на форме первого слова.
        def short_field(m):
            label,noun,value=m.groups()
            if label+' '+noun+':' in raw: return m[0]
            if label=='Тема':
                if re.fullmatch(r'(?:выступления|встречи|сообщения|обсуждения|исследования|урока|статьи|беседы|проекта|письма|записи|собрания|номера|доклада|выпуска|разговора|разбора|занятия|курса|вечера|лекции|семинара|показа|выставки|работы|конференции|презентации|экскурсии|конкурса|сочинения|праздника|дня|книги|переговоров|недели|сезона|дискуссии|документа)',noun): return m[0]
                if not re.match(r'[А-ЯЁ]|(?:у|в|на|из|без|для|с|о|или|и) ',value) and not re.search(r'(?:ые|ий|ая|ое|ый|ие)$',noun): return m[0]
            elif not re.match(r'(?:с|со|из|без|в|для|на|и|или) ',value): return m[0]
            return label+': '+noun+' '+value
        result=re.sub(r'(?m)^(Тема|Содержимое|Материалы|Багаж|Груз|Изделие|Товар|Предмет|Инструмент) ([а-яё-]+): (.+)$',short_field,result)
        # Утверждение об отсутствии должно остаться целым.
        # Иначе «мест нет» начнёт отрицать сам статус или наличие поля.
        result=re.sub(r'(?m)^(.+) (мест|билетов|ключей|свободных мест|вакансий|ограничений|заявок|ответов): нет$',r'\1: \2 нет',result)
        result=re.sub(r'(?m)^Маршрут: (до|к|от) ([а-яё-]+), ([А-ЯЁа-яё][а-яё-]+)$',
                      lambda m: 'Маршрут '+m[1]+' '+m[2]+': '+m[3].lower() if m[2]+', '+m[3].lower() in raw else m[0], result)
        result=re.sub(r'(?m)^Маршрут (к|до|в|на|из) (\w+): ',lambda m:m[0] if m[2]+', ' in raw else 'Маршрут: '+m[1]+' '+m[2]+' ',result)
        result=re.sub(r'(?m)^(Место|Время|Цвет|Стоимость|Дата|Код|Номер|Сумма): ((?:на|в|для|у|по|за) [\w-]+), ',r'\1 \2: ',result)
        result=re.sub(r'(?m)^((?:Пункт (?:назначения|отправления|выезда|прибытия)|Река|Город|Озеро): )([а-яё][а-яё-]+)$',
                      lambda m:m[1]+cap(m[2]) if m[2] not in ('неизвестен','неизвестно','неизвестна','нет','уточняется','прежний','прежняя','тот','там','здесь') else m[0],result)
        result=re.sub(r'(?m)^((?:Кличка|Псевдоним|Фамилия|Имя)(?: [а-яё-]+)?: )([а-яё])',
                      lambda m:m[1]+m[2].upper(),result)
        result=re.sub(r'(?m)^((?:Название (?:работы|кружка|студии|лодки|фильма|номера|картины|команды|спектакля|книги|корабля|проекта|выставки)|Серия (?:книги|книг|фильмов)): )([А-ЯЁа-яё][^«»:\n]*)$',
                      lambda m:m[1]+'«'+cap(m[2])+'»',result)
        result=re.sub(r'(?m)^((?:Команда|Группа): )([А-ЯЁ][а-яё]+ [а-яё-]+)$',
                      lambda m:m[1]+'«'+m[2]+'»',result)
        # В поле со схемой буква обозначает форму. В адресе
        # название населённого пункта следует за словом «деревня».
        result=re.sub(r'(?i)\bбуквой ([а-яё])(?=\s|$)',lambda m:m[0][:-1]+m[1].upper(),result)
        result=re.sub(r'(?m)^(.+?: (?:деревня|село|посёлок|город|станция) )([а-яё][а-яё-]+)$',
                      lambda m:m[1]+cap(m[2]) if m[2] not in ('рядом','закрыта','открыта','уточняется','неизвестна') else m[0],result)
        result=re.sub(r'(?m)^Состояние ([а-яё-]+): (\w+(?:ел|ла|ло|ли|ется|лось|лись|ался|лась))$',
                      r'Состояние: \1 \2',result)
    return result


class Editor:
    def __init__(self,directory=HERE/'encoder'):
        self.net,self.tags=restore(directory)
        self.simple=Formatter()

    def __call__(self,text):
        """Цифровые отметки времени и коды с ведущими нулями
        не могут распадаться на части между заголовком и пунктами.
        Если разметка потеряла значение, оставляем исходный текст.
        Сравниваем по порядку, учитывая повторяющиеся значения.
        """
        result=coherent_structure(text,self._edit(text))
        if result!=text or re.fullmatch(r'[^@«»\n]+[.?!]',text) and '://' not in text:
            result=grammatical_marks(result)
        protected=re.compile(r'(?<!\w)([01]?\d|2[0-3]):([0-5]\d)\b|(?<![\w.:])0\d{2,}(?![\w.:])')
        def tokens(s):
            for m in protected.finditer(s):
                yield (int(m[1]),m[2]) if m[1] else m[0]
        available=iter(tokens(result))
        # Явная поправка времени «в 10:00, нет, в 11:00» оставляет
        # только исправленное время. Применяем существующий разбор
        # самопоправок и здесь, иначе защита вернёт отменённое время.
        if not all(t in available for t in tokens(repair(text))): return text
        return result

    def _edit(self,text):
        if not text.strip() or re.search(r'://|@|[\n☐•◦]',text): return text
        raw=values(text.strip())
        # Присутствие вопросительного слова само по себе не
        # устанавливает границу между вопросом и ответом. У
        # безличного сказуемого придаточное служит подлежащим.
        if re.fullmatch(r'(?:Кто|Что|Где|Кому|Когда|Куда|Сколько|Почему|Зачем|Как|Чем|Какие|Какой) [^.!?]+, (?:всё ещё |пока |ещё |никому |мне |нам |так и )?(?:неясно|непонятно|неизвестно|не известно|не решено|не решили|не определено|не знаю|не знаем|неважно|не важно|не помню)\b[^.!?]*\.',raw):
            return raw
        # Глагол речи с прямым дополнением и без собственной
        # реплики, например «узнал время выезда и уточнил адрес».
        if re.fullmatch(r'[^.?!«»:]+ (?:и |а |затем |потом )?(?:уточнил[аи]?|назвал[аи]?|подтвердил[аи]?|сообщил[аи]?|проверил[аи]?) (?:место|время|дату|адрес|условия|расписание|стоимость|код|номер|сроки?|точку|название|список|имя|причину|порядок|высоту|цену|путь|маршрут)(?: [\w-]+){0,3}\.',raw):
            return sentences(raw)
        front=REMARK.fullmatch(raw)
        if front and len(front['speech'].split())==1:
            direct=attribution(raw)
            if direct: return direct
        question=re.fullmatch(r'Вопрос[.,:] ([^?.!]+)[.?!] ([А-ЯЁ][^?.!]+ или [^.!?]+)[.?!] Ответ[.,:] ([^.!?]+)[.!]',raw)
        if question: return 'Вопрос: '+cap(question[1])+', '+question[2][0].lower()+question[2][1:]+'?\nОтвет: '+cap(question[3])+'.'
        query=re.fullmatch(r'(.+), вот вопрос[.?!] Ответ[,:.] (.+)',raw)
        if query: return 'Вопрос: '+query[1]+'?\nОтвет: '+cap(query[2])
        # Два предложения с отметками времени в начале образуют
        # расписание, даже если в тексте назван порядковый номер.
        if len(re.findall(r'(?:^|(?<=\. ))(?:В )?\d\d?:\d\d ',raw))>=2 and re.search(r'\bпервое\b',raw,re.I):
            planned=schedule(raw)
            if planned: return planned
        # Заголовки двух групп могут отличаться по пунктуации.
        # Явное двоеточие только у первой группы и начало действия
        # во второй позволяют отделить название от первого глагола.
        pairs=raw.rstrip('.').split('. ')
        if len(pairs)==2 and ': ' in pairs[0] and ':' not in pairs[1]:
            acts=[re.fullmatch(r'([А-ЯЁ][а-яё-]+(?: [а-яё-]+){0,2}?):? ((?:не )?'+VERB+r' .+)',item) for item in pairs]
            if all(acts) and not re.search(r'\b(?:если|когда|чтобы|пока|потому|так как|сказал[аи]?|попросил[аи]?)\b',raw,re.I):
                lines=[]
                for item in acts:
                    lines.append('• '+item[1])
                    lines.extend('  ◦ '+cap(x) for x in re.split(r', (?=(?:не )?'+VERB+r'\b)',item[2]))
                return '\n'.join(lines)
        # Вопрос со словами автора отделён точкой от пересказа
        # ответа. Прямая речь заканчивается до имени спрашивающего.
        call=re.fullmatch(r'([^!?.«»]+\?) (Окликнул[аи]?|Крикнул[аи]?|Спросил[аи]?|Переспросил[аи]?) ([А-ЯЁ][а-яё-]+)\. ([А-ЯЁ][а-яё-]+ (?:ответил[аи]?|сказал[аи]?|пояснил[аи]?) .+)',raw)
        if call: return '«'+call[1]+'» — '+call[2].lower()+' '+call[3]+'. '+sentences(call[4])
        # «Восемь ноль пять» – полная отметка. Проверяем остальные
        # события прежде, чем принять фразы после запятых за задачи.
        if re.match(r'^\w+ ноль \w+ ',raw) and raw.split()[0].lower() in HOURS:
            planned=schedule(raw)
            if planned: return planned
        # Пара условий образует две независимые группы. Точка
        # после первого условия и запятая после второго имеют
        # одну роль. Место и способ действия входят в условие.
        if raw.startswith('Если ') and '. Если ' in raw:
            pair=[re.fullmatch(r'([^,.:;!?]+)[.,:] ([^.:;!?]+)',u) for u in raw.rstrip('.').split('. Если ')]
            if all(pair):
                lines=[]
                for i,m in enumerate(pair):
                    lines.append('• '+('Если ' if i else '')+m[1])
                    for action in re.split(r', (?!пока |когда |чтобы |но |если |иначе |котор|либо |или )',m[2]):
                        lines.append('  ◦ '+cap(action))
                return '\n'.join(lines)
        # Между поручением и самостоятельным пояснением могут
        # остаться только слова автора с именем. Само имя
        # нельзя превращать в обращение внутри второй реплики.
        quoted=re.fullmatch(r'([^.!?«»,:]+?)[, ]+('+SAID+r' [А-ЯЁ][а-яё-]+)[,. ]+((?:тут|здесь|там|иначе|сегодня|завтра|потом|теперь|у нас|у меня|мне|уже|сейчас|ведь|так|поэтому) [^.!?«»]+)\.',raw)
        # «Уже открывая...» относится к действию автора. Разбираем
        # его до второй самостоятельной реплики, в частности после
        # вопроса с существительным на «-сти» (его можно спутать
        # с инфинитивом). Проверка формы оборота есть в attribution.
        if quoted and re.match(ASK,quoted[2]):
            attributed=attribution(raw)
            if attributed and '» — ' in attributed: return attributed
        if quoted and re.search(r'\b(?:'+VERB+r'|\w+(?:йте|ите|ай|уй|ь))\b',quoted[1],re.I):
            return '«'+quoted[1]+', — '+quoted[2]+'. — '+cap(quoted[3])+'».'
        # Внешний вопрос сохраняет свой знак даже при косвенной
        # речи в придаточном. Преобразование «… ли» в пересказ
        # применимо лишь тогда, когда сама фраза повествовательна.
        if re.fullmatch(r'(?:Кто|Когда|Где|Зачем|Почему|Как|Кому|Ты|Вы) [^?.!]+, [^?.!]+\?',raw) and re.search(r'\b(?:спросил[аи]?|уточнил[аи]?|узнал[аи]?|знаете|помните|хотите)\b',raw):
            return raw
        # «Вы придёте. Придём, если…» – ответ с повтором основы
        # глагола. Без буквального повтора оборот неоднозначен.
        echo=re.fullmatch(r'(Вы ([а-яё-]{3,}?)(?:ете|ёте|ите)(?:сь)? [^.,?!]+)\. ([А-ЯЁ][а-яё-]+(?:,? [^.!?]+)?\.)',raw)
        if echo and re.match(re.escape(echo[2])+r'(?:ем|ём|им|у|ю)(?:ся|сь)?\b',echo[3],re.I):
            return 'Вопрос: '+echo[1]+'?\nОтвет: '+echo[3]
        # Два самостоятельных оборота в предложении, соединённых
        # «а», уже разделены авторской пунктуацией.
        if re.fullmatch(r'[^.?!]+ — [^.!?]+, а [^.!?]+ — [^.!?]+\.',raw): return raw
        if re.match(r'(?i)^на первое\b.+\b(?:а|и|или) (?:на )?второе\b',raw): return raw
        # Предлог с порядковым словом указывает на обычную
        # именную группу, как в «на первое» или «во второе».
        if re.search(r'\b(на|за|под|во?|про) первое\b.+\b(?:\1|во?) второе\b',raw,re.I):
            return raw
        # В паре с «Нет, ...» после неявного вопроса нужна
        # законченная новая фраза, иначе это может быть поправка.
        question=re.fullmatch(r'([А-ЯЁ][а-яё-]* \w+(?:ют|ут|ят|ет|ёт|ит|тся) (?:раньше|позже|вовремя|сегодня|завтра|утром|вечером))\. ((?:Да|Нет), \w+ \w+(?:ет|ёт|ут|ют|ат|ят|ит|тся) [^.!?]+\.)',raw)
        if question: return 'Вопрос: '+question[1]+'?\nОтвет: '+question[2]
        # Составная дата и время относятся к одному событию.
        # Не превращаем предлог в самостоятельное поле «В:».
        if re.fullmatch(r'[^.?!,:\n]+ \d\d? (?:января|февраля|марта|апреля|мая|июня|июля|августа|сентября|октября|ноября|декабря) в \d\d?:[0-5]\d(?:, (?:код|номер)[^.!?\n]+)?\.',raw):
            return raw
        if re.fullmatch(r'(Нужно|Надо) [^.!?,]+ и \w+ть, (?:где|как|когда|почему|зачем|что|куда|сколько|кто) [^.!?]+\.',raw):
            return raw
        # У явной пары «Для ...: ...» двоеточия и предлоги
        # определяют границы до разбора порядковых слов в пунктах.
        if raw.count(': ')>=2 and re.match(r'^(?:Для|На|К|В|До|После|Перед|Из) ',raw):
            explicit=spoken_headers(raw.replace(': ', ' двоеточие '))
            if explicit: return explicit
        if re.match(r'^[^.:\n]+ от \d{2}\.\d{2}\.\d{4}(?:, |\.|$)',raw):
            return raw
        # Дата документа в середине фразы не служит
        # самостоятельной парой «поле — значение».
        if re.search(r'\bдатирован[аоы]? \d{2}\.\d{2}\.\d{4}\b',raw): return raw
        if re.fullmatch(r'(?:Первое|Первые) [^.!?]+ (?:за |на |для |во |про |вообще |и |а |ко |к )?(?:второе|вторые|третье)\.',raw): return raw
        # Параллельные распоряжения с явным обращением и местом.
        # Именные фразы в прозе и условные обороты сюда не входят.
        if re.match('^(В|На|К|Для) ',raw) and raw.count(', ')>=2:
            tasks=[re.fullmatch(r'((?:В|На|К|Для) [\w-]+(?: [\w-]+){0,2}), ((?:не )?\w+(?:йте|ите|ьте) .+)',s) for s in raw.rstrip('.').split('. ')]
            if len(tasks)>=2 and all(tasks):
                return '\n'.join('• '+m[1]+'\n  ◦ '+'\n  ◦ '.join(cap(t) for t in re.split(r'(?: и |, )(?=(?:не )?\w+(?:йте|ите|ьте) )',m[2])) for m in tasks)
        # «Первое, что…» вводит придаточное. Следующее «второе»
        # может обозначать ещё не состоявшийся выбор.
        if re.match(r'(?i)^первое, что ',raw): return raw
        # Внутри каждой группы тот же предлог отмечает назначение.
        # Важнее параллельность фраз, чем длина названия каждой.
        goals=[re.fullmatch(r'((?:Из|С|От|В|Для) [\w-]+(?: [\w-]+){0,2}?) (на .+)',piece)
               for piece in re.split(r'[.;] ',raw.rstrip('.'))]
        if (len(goals)>1 and all(goals) and ', на ' in raw
                and len({m[1].split()[0] for m in goals})==1 and not re.search(r'\b(?:если|когда|пока)\b',raw)):
            lines=[]
            for slot in goals:
                lines.append('• '+slot[1])
                lines.extend('  ◦ '+cap(item) for item in re.split(r', (?=на )',slot[2]))
            return '\n'.join(lines)
        if re.match(r'^[А-ЯЁ][^.?!]+(?:уточнил|ответил|объяснил|сообщил|сказал|напомнил|добавил|заметил)[аи]?,? что ',raw):
            continued=re.fullmatch(r'([^.?!]+(?:и |а )добавил[аи]?)\. ([А-ЯЁ][^«»?.!]+)\.',raw)
            if continued: return sentences(continued[1])+': «'+continued[2]+'».'
        # «В магазин. Взять ... . Домой. Отнести ...» – параллельные
        # группы с отдельными заголовками. Пункты внутри зависят от
        # глаголов, иначе условие оторвётся от действия.
        units=raw.rstrip('.').split('. ')
        # Категории с названным получателем или источником имеют
        # и именное наполнение («Из дома. Утюг и чайник»). Отделяем
        # такой список от рассказа по парным заголовкам и союзу.
        if (len(units)>=4 and len(units)%2==0
                and all(re.fullmatch(r'(?:Для|Со?|Из|От|На|В|К) [\w-]+(?: [\w-]+)?',u) for u in units[::2])
                and any(re.search(r' и |, | или ',u) for u in units[1::2])
                and all(not re.search(r'\b(?:он|мы|она|если|пока|чтобы|они|а|но|я|да|нет|уже|всё)\b',u,re.I) for u in units[1::2])):
            return '\n'.join('• '+t+'\n  ◦ '+'\n  ◦ '.join(cap(v) for v in u.split(', '))
                             for t,u in zip(units[::2],units[1::2]))
        if len(units)>=4 and len(units)%2==0 and all(
                re.fullmatch(r'(?:Домой|Дома|На улице|В офисе|(?:На|В|К|За|Перед|После|Для|Под|До|У) \w+(?: \w+)?)',u)
                for u in units[::2]) and all(re.match(r'^(?:не )?'+VERB+r'\b',u,re.I) for u in units[1::2]):
            lines=[]
            for title,body in zip(units[::2],units[1::2]):
                lines.append('• '+title)
                for item in re.split(r', (?=(?:не )?'+VERB+r' )',body,flags=re.I):
                    lines.append('  ◦ '+cap(re.sub(r'(?<!только)(?<!даже)(?<=\w) если ', ', если ',item)))
            return '\n'.join(lines)
        # От второй явной метки отступаем к ближайшим двум
        # предложениям. Утверждение с «Нет» перед ней может содержать
        # пропущенный знак вопроса, но не должно попасть во второй вопрос.
        sequence=re.fullmatch(r'([^?!.,]+)[.?] ((?:Да|Нет|Только|Конечно|Ответ)\b[^?.!]*[.!]) Вопрос[,:]? +([^?]+\?) (?:Ответ[,:]? +)?(.+)',raw)
        if sequence:
            return dialog(sequence[1]+'? '+sequence[2]+' '+cap(sequence[3])+' '+cap(sequence[4])) or raw
        if re.fullmatch(r'Не забудь(?:те)? [^.!?]+\.',raw) and not re.search(r'[,;] (?!\w+ ли\b)|: ',raw):
            return raw
        # Служебное слово «что» после слов автора вводит
        # косвенную речь даже при ложной границе предложения.
        indirect=re.fullmatch(r'([^.!?]+ '+SAID+r')\. Что ([^?]+)\.',raw)
        if indirect: return indirect[1]+', что '+indirect[2]+'.'
        # Прямая речь соседствует с пересказом. Выделяем первую
        # из законченных фраз независимо от второй.
        mixed=re.fullmatch(r'([^.!?«»]+)\. ([А-ЯЁ][а-яё-]+ '+SAID+r',? что .+)',raw)
        if mixed:
            intro=re.fullmatch(r'([А-ЯЁ][а-яё-]+ '+SAID+r') ([а-яё-]+ .+)',mixed[1])
            if intro and not re.match(r'(?:как|чтобы|что|про|об?|когда|зачем|где|на|в|мне|ему|нам|им|от|по|не|со?) ',intro[2]) and not re.search(r'\bли\b',intro[2]):
                return intro[1]+': «'+cap(intro[2])+'». '+sentences(mixed[2])
            aside=re.fullmatch(r'((?:С|На|В|После|За|Под|У) [а-яё-]+) ('+SAID+r' [А-ЯЁ][а-яё-]+) (\w+(?:им|ем|ём|ёмся|имся|ется|ут|ют) .+)',mixed[1])
            if aside: return '«'+aside[1]+', — '+aside[2]+', — '+aside[3]+'». '+sentences(mixed[2])
        # При наличии обеих пар знаки после «Ответ» и «Вопрос»
        # принадлежат метке. Не принимаем саму метку за реплику.
        if len(re.findall(r'\bвопрос\b',raw,re.I))==len(re.findall(r'\bответ\b',raw,re.I))==2:
            pairs=re.fullmatch(r'Вопрос[.,: ]+([^.!?]+)[.?!] Ответ[.,: ]+(.+?[.!]) Вопрос[.,: ]+([^.!?]+)[.?!] Ответ[.,: ]+(.+[.!])',raw,re.I)
            if pairs: return dialog(cap(pairs[1])+'? '+cap(pairs[2])+' '+cap(pairs[3])+'? '+cap(pairs[4])) or raw
        # Последовательность коротких поручений, в которой каждое
        # начинается с действия. Общие условия разделять нельзя.
        if raw.endswith('.') and not re.search(r'\b(?:если|пока|либо|вместе|нужно|надо|первое|чтобы|когда|или|затем|сразу|сначала|котор\w*)\b',raw,re.I):
            parts=re.split(r'(?:, | и )(?=(?:не )?'+VERB+r' )',raw[:-1],flags=re.I)
            if len(parts)>=3 and all(re.fullmatch(r'(?:не )?'+VERB+r' [^.?!,:]+',part,re.I) for part in parts):
                return '\n'.join('☐ '+cap(part) for part in parts)
        # Если произнесены обе метки «ответ», расположение двух
        # вопросов не выводим из случайных запятых распознавателя.
        labeled=re.fullmatch(r'([^?!.]+)[.?] Ответ[,:]? ([^.?!]+)\. ([^?.!]+)[.?] Ответ[,:]? (.+)',raw)
        if labeled:
            return dialog(labeled[1]+'? '+cap(labeled[2])+'. '+labeled[3]+'? '+cap(labeled[4])) or raw
        yesno=re.fullmatch(r'((?:Не )?'+VERB+r' [^.!?]+)[.?] (Да|Нет)[,]? ((?:только|но|если|сначала|пока|даже|сразу|ни|не) .+)',raw,re.I)
        if yesno: return dialog(yesno[1]+'? '+cap(yesno[2])+', '+yesno[3]) or raw
        # Отдельное вопросительное предложение без ответа нельзя
        # разбивать на реплики по одному предлогу или условию.
        if (re.fullmatch(r'[^.!?]+\?',raw) and not re.search(r'\b(?:ответ|вопрос|'+SAID+r'|окликнул[аи]?|произн[её]с\w*)\b',raw,re.I)
                and not re.search(r'\b(?:список|первое|второе|новый абзац)\b',raw,re.I)):
            return sentences(raw)
        # Явное «ли» в придаточном после запятой сопровождает
        # косвенный вопрос. Кавычки приписали бы автору точную цитату.
        indirect=re.fullmatch(r'([^.?!:«»]+ (?:спросил[аи]?|уточнил[аи]?|поинтересовал(?:ся|ась|ись)), \w+ ли [^.!?«»]+)[.?]',raw)
        if indirect: return indirect[1]+'.'
        # Одна явная граница между вопросом и ответом. Часть после
        # неё может начинаться с условия, а не с «да» или «нет».
        single=re.fullmatch(r'([^.!?]+), [Оо]твет[, :] +([^.!?]+)[.!]',raw)
        if single:
            return dialog(re.sub(r'^Вопрос[,:]? +','',single[1])+'? '+cap(single[2])+'.') or raw
        first=re.fullmatch(r'(?:Вопрос[, :] *|(?=(?:Кто|Кого|Куда|Как|Что|Где|Зачем|Сколько|Какие|Когда|Во сколько)\b))([^?.]+)\. ([^.?!]+)\. (.+?\?) (.+)',raw)
        if first and '?' not in first[4]:
            return dialog(cap(first[1])+'? '+first[2]+'. '+first[3]+' '+first[4]) or raw
        # У обращения и подписи есть видимые границы. Гарантируем,
        # что их не перекроет эвристика вложенных списков.
        opening=re.fullmatch(r'((?:(?:Дорогой|Дорогая|Уважаемый|Уважаемая|Милый|Милая) )?[А-ЯЁ][а-яё-]+),? (доброго (?:утра|вечера|дня|времени суток)|доброй ночи|добрый вечер|доброе утро|добрый день|привет|здравствуйте)([.!]) (.+[.!?]) ((?:До (?:скорой |новой )?встречи|До связи|Обнимаю|До завтра|С уважением|Всего доброго|С благодарностью|С наилучшими пожеланиями|С самыми [а-яё-]+ пожеланиями)(?: [а-яё-]+)*),? ([А-ЯЁ][а-яё-]+)\.?',raw)
        if opening:
            body=sentences(opening[4])
            body=re.sub(r'(?<!только)(?<!даже)(?<=\w) если ', ', если ', body)
            return opening[1]+', '+opening[2]+opening[3]+'\n\n'+body+'\n\n'+opening[5]+',\n'+opening[6]
        # «В новом абзаце ...» содержит обычный предложный падеж.
        if re.fullmatch(r'В новом абзаце [^.?!]+\.[^?.!]+\.',raw) and not re.search(r'\. (Теперь|Что до|Кстати)',raw):
            return sentences(raw)
        # Оклик с продолжением в виде обращения.
        call=re.fullmatch(r'([А-ЯЁ][а-яё-]+ (?:окликнул[аи]?|крикнул[аи]?|позвал[аи]?) [^,?!:.]+), ((?:а |ну )?(?:вы|ты|мы|ребята|кто|когда) .+\?)',raw)
        if call: return call[1]+': «'+cap(call[2])+'»'
        # У равноправных групп получателей заголовок совпадает
        # с дательным падежом или определением после «для».
        recipients=[re.fullmatch(r'(Для [а-яё-]+(?:щих|ых|их)|Детям|Взрослым|Гостям|Родителям|Участникам|Учителям|Ребятам|Тренерам|Новичкам|Школьникам|Студентам)[:,]? (.+)',part)
                    for part in re.split(r'[.;] ',raw.rstrip('.'))]
        if (len(recipients)>=2 and all(recipients) and ', ' in raw
                and not re.search(r'\b(?:когда|если|пока|чтобы|котор\w*|где|мы|они|перв\w*|втор\w*|а|но)\b',raw,re.I)):
            lines=[]
            for m in recipients:
                lines.append('• '+m[1])
                for w in re.split(r', (?!либо |или )',m[2]):
                    if not re.match(VERB+r'\b',w,re.I) and not re.search(r'\b(?:без|с|от|по) \w+ и \w+$',w):
                        w=re.sub(r' и (?=\w+ (?:к|для|от|с) )','\n  ◦ ',w)
                    lines.extend('  ◦ '+cap(piece) for piece in w.split('\n  ◦ '))
            return '\n'.join(lines)
        if re.fullmatch(r'Роль [^.]+\. Название [а-яё-]+ «[^»]+»\. Дата [а-яё-]+ .+',raw):
            from spoken_values import DAY, MONTHNO
            fields=raw.rstrip('.').split('. ')
            day=fields[2].split(' ',2)[2].rsplit(' ',1)
            if len(day)==2 and day[0] in DAY and day[1] in MONTHNO:
                return fields[0].replace(' ',': ',1)+'\n'+fields[1].replace(' «',': «')+'\n'+fields[2].split(' ',2)[0]+' '+fields[2].split(' ',2)[1]+': '+str(DAY[day[0]])+' '+day[1]
        play=re.fullmatch(r'(Пьеса|Фильм|Спектакль|Постановка) («[^»]+»)[.,] [Рр]оль ([^.]+)\. Место действия (.+?)\.?',raw)
        if play: return play[1]+': '+play[2]+'\nРоль: '+play[3]+'\nМесто действия: '+play[4]
        # Короткая карточка с явными названиями полей. У всех строк
        # должна быть известна левая часть, включая составные подписи.
        if raw.count('. ')>=2:
            fields=[re.fullmatch(r'(Материал (?:верха|корпуса|отделки|обивки)|Код(?: [а-яё-]+)?|Курс|Учебная площадка|Номер группы|Статус набора|Пункт (?:отправления|назначения)|Транспорт|Пересадки|Номер маршрута|Номер заказа|Заказ|Вид ремонта|Раздел|Название (?:работы|картины|группы|проекта)|Повод|Имя на [а-яё-]+|Крем|Начинка|Цвет|Размер|Вес|Цена|Тираж|Автор|Зал|Сумма|Дата|Количество)[:,]? (.+)',v)
                    for v in raw.rstrip('.').split('. ')]
            if all(fields) and any(m[1].startswith(('Код','Номер','Заказ')) for m in fields):
                return '\n'.join(m[1]+': '+m[2] for m in fields)
        # В заполненном предложении уже названо содержимое поля.
        # Двоеточие и кавычки для прямой речи исказят такую запись.
        if re.match(r'^(?:В (?:графе|строке|поле|анкете|бланке)|Вместо )',raw) and raw.count('«')>=2 and raw.endswith('.'): return raw
        if re.search(r'\d\d?:\d\d, (?:код|номер)\b[^.]* [—–-] [\w-]+\.$',raw,re.I): return raw
        if re.fullmatch(r'(?:В|О|Об|Для|После|Перед) [\w-]+ \w+ .+[\.\?!]',raw) and not re.search(r'[.:?!] |новый абзац|[,;]|[«»]',raw) and re.search(r'\b(?:я|мы|она|он|они|ты|вы)\b',raw):
            return sentences(raw)
        # Сначала разбираем каждую пару отдельно, если распознавание
        # потеряло знак перед явной второй меткой «Вопрос».
        boundary=re.fullmatch(r'([^?]+\? [^?.]+[.]) (Вопрос [^?]+\.[ ]Ответ .+)',raw)
        if boundary:
            first,second=dialog(boundary[1]),punctuated_dialog(boundary[2])
            if first and second: return first+'\n\n'+second
        if re.match(r'^(?:В|Для|Из|На) (?:этой |этого )?\w+ (?:я|мы|вы|он|она|они) ',raw) and re.fullmatch(r'[^.!?:]+[.!?]',raw) and not BREAK.search(raw): return raw
        if re.fullmatch(r'[^?.!]+ ответ [^?.!]+\. Вопрос [^?.!]+ ответ [^?.!]+[.!]',raw,re.I):
            first,second=re.split(r'\. вопрос ',raw,flags=re.I)
            q1,a1=re.split(' ответ ',first,flags=re.I)
            q2,a2=re.split(' ответ ',second,flags=re.I)
            return dialog(q1+'? '+sentence(a1)+' '+cap(q2)+'? '+sentence(a2)) or raw
        parsed=two_questions(raw) or explicit_actions(raw)
        if parsed: return parsed
        # Модальный глагол с повторяющимся «и» связывает
        # дополнения. Само действие в таком предложении одно.
        if re.match(r'^'+VERB+r' (?:нужно|надо|можно|нельзя|важно|придётся)\b',raw,re.I) and raw.count('.')==1:
            return raw
        # Параллельные «в ящик для ...» и «на полку для ...».
        # Цель относится к названию места, а не к первому предмету.
        sections=[re.fullmatch(r'((?:В|К|На|Под|За|У|Из) [\w-]+ для (?:[\w-]+(?:ого|их|ых|ой|ей) )?[\w-]+)[:,]? (.+)',part)
                  for part in re.split(r'[.;] ',raw.rstrip('.'))]
        if len(sections)>=2 and all(sections) and ', ' in raw and not re.search(r'\b(?:когда|пока|котор\w*|чтобы|если|но)\b',raw):
            rows=[]
            for m in sections:
                rows.append('• '+m[1])
                rows.extend('  ◦ '+cap(w) for w in re.split(r', (?!либо |или )',m[2]))
            return '\n'.join(rows)
        # В личном письме достаточно обращения и подписи, даже
        # когда приветствие не содержит слово «здравствуйте».
        note=re.fullmatch(r'((?:Дорог(?:ая|ой)|Мил(?:ая|ый)|Уважаем(?:ая|ый)) [А-ЯЁ][а-яё-]+)[.!] (.+[.!?]) (Обнимаю|До встречи|С уважением|Целую|С теплом|Всего доброго),? ([А-ЯЁ][а-яё-]+)\.?',raw)
        if note: return note[1]+'!\n\n'+note[2]+'\n\n'+note[3]+',\n'+note[4]
        # В одном законченном предложении однородные сказуемые
        # связаны общим модальным словом или сроком. Деление этого
        # предложения на чек-лист оставит условие лишь в одном пункте.
        if re.fullmatch(r'[^.?!]+\.',raw) and not re.search(r'перво[еый]|второе|чек[- ]лист|список|новый абзац|:',raw,re.I):
            # «Сверить акт и смету надо утром» – у двух объектов
            # один предикат. Перенос второго в новый пункт исказит срок.
            if re.match(r'^(?:Не |не )?'+VERB+r' .+\b(?:и|либо|или) [^,]+ (?:нужно|надо|можно|нельзя|важно|стоит|необходимо|придётся|лучше|следует|должны)\b',raw,re.I):
                return sentences(raw)
            if re.search(r'\bи (?:не )?'+VERB+r' .+\b(?:нужно|надо|можно|нельзя|важно|стоит|необходимо|придётся|лучше|успеем|разрешается|нужн[ыо]|следует|должны)\b',raw,re.I): return raw
            if re.search(r'\b(?:вопрос\w*|ответ\w*)\b',raw,re.I) and not re.match(r'^(?:[Вв]опрос|[Оо]твет|Кто|Как|Почему|Сколько|Что|Куда|Где|Когда|Зачем|Можно|Нужн\w*)\b',raw) and re.search(r'\b(?:если|когда|про|по|на|о|об|возник\w*|поступ\w*|жд[её]м|зна\w*|получи\w*)\b',raw,re.I):
                return raw
        # Защищаем слово «вопрос» как существительное. Реплика после
        # вопроса может быть догадкой или просьбой, а не ответом.
        if re.match(r'^(?:Вопрос (?:о |об |по |на |от |про |был |пока |ещё |не |из |остал|осталс|открыт|закрыт)|Ответ (?:на |пока |мы |был |уже |переда))',raw) and '?' not in raw and not re.search(r'\. Ответ[:., ]',raw):
            return raw
        if re.search(r'\? (?:Надеюсь|Интересно|Скорее бы|Жаль|Странно|Хорошо бы|Только не|Хочется|Осталось|Главное|Впрочем|Хотелось|Не забудь|Пожалуйста|Кстати)\b',raw) and 'Ответ' not in raw:
            return raw
        # После законченной пары вопроса и ответа распознаватель
        # мог поставить у второго вопроса точку. Восстанавливаем
        # знак при вопросительном начале и явном ответе да или нет.
        implicit=re.fullmatch(r'([^.!?]+\? [^.!?]+[.!] )((?:Нуж(?:ен|но|на|ны)|Можно|Надо|Будет|Есть|Должны|Успеем|Берём|Стоит|Нельзя|Можно ли) [^.!?]+)\. ((?:Да|Нет)\b.+)',raw)
        if implicit:
            parsed=dialog(implicit[1]+implicit[2]+'? '+implicit[3])
            if parsed: return parsed
        # Если ответ на следующий вопрос проговорён раньше, сохранить
        # адресата можно лишь при явном номере и ровно двух вопросах.
        reversed_pair=re.fullmatch(r'([^?]+\?) ([^?.!]+[.!]) Ответ на второй вопрос[,:— -]+([^?.!]+)[.!] ([^?.!]+\?)',raw)
        if reversed_pair:
            q1,a1,a2,q2=reversed_pair.groups()
            return dialog(q1+' '+a1+' '+q2+' '+sentence(a2))
        if len(re.findall(r'\bдвоеточие\b',raw,re.I))>=2:
            groups=spoken_headers(raw)
            if groups: return groups
        # Уже набранная обычная фраза не превращается в список по
        # названиям мест или занятий. Переданный привет – не цитата.
        if not REMARK.fullmatch(raw) and re.search(r'\b(?:попросил[аи]?|предложил[аи]?|поручил[аи]?|решил[аи]?|посоветовал[аи]?) (?:не )?\w+ть(?:ся)?\b',raw,re.I) and raw.endswith('.'):
            return raw
        if re.search(r'\bтам же\b',raw,re.I) and re.search(r'абзаце|в том же',raw,re.I): return raw
        if re.search(r'^На вопрос о\b',raw) and raw.endswith('.'): return raw
        # Однородные подлежащие с порядковыми определениями
        # относятся к общему сказуемому. Нумерация порвёт эту связь.
        if re.search(r'\bпервое ([а-яё-]+) (?:и|или|либо) второе \1\b',raw,re.I): return raw
        # Точный маркер второй темы внутри второй фразы.
        if re.fullmatch(r'[^.]+\.[^.]* тем временем [^.]+\. [^.]+\.',raw):
            return raw.replace('. ','.\n\n',1)
        if re.fullmatch(r'[^.]+\. Теперь [^.]+\. [^.]+\. (?:Их|Они|Его|Её|Эти|Он|Она|Там) [^.]+\.',raw):
            return re.sub(r'^([^.]+\. Теперь [^.]+\.) ',r'\1\n\n',raw)
        # Параллельные темы с порядковыми определениями отличаем
        # от «первого места» и подобных сочетаний без перечисления.
        blocks=re.split(r'[.;] +',raw.rstrip('.'))
        if len(blocks)>=4 and len(blocks)%2==0 and all(
                re.fullmatch(r'(?:На|Для|К|В) (?:перв|втор|трет|четв[её]рт|пят)\w+ [\w-]+',h) for h in blocks[::2]):
            out=[]
            for title,item in zip(blocks[::2],blocks[1::2]):
                out.append('• '+title)
                if not re.search(r'\b(?:либо|или|если|когда|не|чтобы|без|вместе|для)\b',item,re.I) and not re.match(VERB+r'\b',item,re.I):
                    item=re.sub(r' и (?=\w+ (?:из|для|от|в|на|с) )',', ',item)
                out.extend('  ◦ '+cap(w) for w in re.split(r', (?!но |если |когда |а |пока |так как |котор|чтобы |потому )',item))
            return '\n'.join(out)
        if re.search(r'\bпервое (?:занятие|место|блюдо|слово|впечатление|время|из|и|или)\b',raw,re.I) or re.search(r'\b(?:переда\w+|перекин\w+) (?:\w+ )?привет\b',raw,re.I):
            return sentence(raw)
        if re.search(r'^\S.+\?\s*[-—–]\s*(?:\w+ ){0,2}(?:спросил[оаи]?|уточнил[оаи]?|поинтересовал\w+)\b',raw,re.I):
            q,a=re.split(r'\?\s*[-—–]\s*',raw,maxsplit=1)
            return '«'+cap(q.strip('«»'))+'?» — '+a.rstrip('.')+'.'
        indirect=re.fullmatch(r'([^.!?«»]+(?:где|зачем|когда|почему|куда|откуда|как|кто|сколько)), ((?:уточнил[аи]?|спросил[аи]?|поинтересовал(?:ся|ась)) .+)',raw,re.I)
        if indirect: return '«'+cap(indirect[1])+'?» — '+indirect[2]
        if re.search(r'\d{2}\.\d{2}\.\d{4}',raw) and re.search(r'\b\d+[.]\d+ \w+',raw):
            raw=re.sub(r'(?<![\w.])(\d+)\.(\d+)(?= (?:килограмм|метр|сантиметр|литр|процент|грамм))',r'\1,\2',raw)
        if re.search(r'\b\d+\.\d+\.\d{4}',raw) and (';' in raw or re.search(r'\bв \d\d?:\d\d',raw,re.I)):
            return sentence(canonical(raw))
        # «Вопросительный знак» между вопросом и его ответом –
        # явная команда. В рассказе о знаке ничего не удаляем.
        if re.fullmatch(r'(?:когда|зачем|почему|где|кто|куда|сколько|сегодня|завтра|можно|нужно|будет|есть|вы|ты|мы) [^?!]+ вопросительный знак (?:да|нет|будет|можно|нужно|не|конечно|в|на|пока)\b.+',raw,flags=re.I):
            qa=dialog(re.sub(' вопросительный знак ','? ',raw.rstrip('.')+'.',flags=re.I))
            if qa: return refine(raw,qa)
        if re.search(r'»[, ]+[-—–]? ?'+TALK+r' [^«]+[, ]+[-—–]? ?«',raw,re.I):
            return re.sub(r'»,\s*(?:— )?('+TALK+r' [^«]+?),\s*(?:— )?«',r', — \1, — ',raw,flags=re.I)
        # Законченная цитата и следующий за ней косвенный ответ
        # составляют одну сцену. Не дробим цитату на новые реплики.
        if re.match(r'^«[^»]+»[,]? — [^.]+\. (?:Я|Мы|Она|Он|Они) [а-яё]+, (?:что|чтобы)\b',raw):
            return raw
        clean=paragraphs(raw)
        if clean:
            if re.search(r'\bновый абзац начинается со слова \w+\.',clean,re.I):
                clean=re.sub(r'(начинается со слова) (\w+)\. (?=Сейчас |Завтра |Теперь )',r'\1 «\2».\n\n',clean)
            clean=refine(raw,clean) if clean!=raw else clean
            clean=topics(clean)
            clean=re.sub(r'\b(\w+(?:ай|айте|и|ите|й|йся|ть|ться|ьте|ь)) пока не (?=\w+(?:им|ем|ём|ут|ат|ят|ит|ет|ёт|ется|утся|ится)\b)',r'\1, пока не ',clean)
            return re.sub(r'(?m)^(Если [^.\n,]+)\. (Не |То |Пожалуйста, )',lambda m:m[1]+', '+m[2].lower(),clean)
        # «В пятнадцать» не является заголовком списка.
        # Числительные 5–20 тоже заканчиваются на -ть, так что
        # разбор расписания при явном часе должен идти первым.
        first=raw.casefold().split()
        clock_head=len(first)>1 and (first[0] in ('в','к') and first[1] in HOURS or first[0] in HOURS and first[1]=='ноль')
        groups=None if clock_head else action_sections(raw) or alternating_sections(raw) or grouped_actions(raw)
        if groups: return groups
        chain=quote_chain(raw)
        if chain: return refine(raw,chain)
        if re.match(r'^вопрос[. :,—-]+',raw,re.I) and not re.match(r'^вопрос (?:о |об |про |по |на |в |от |был |пока |ещё |который |не )',raw,re.I) or raw.count('?')>=2:
            multi=punctuated_dialog(raw)
            if multi: return re.sub(r'\bА, если\b','А если',polish(raw,refine(raw,multi)))
        if re.search(r'\bответ\b',raw,re.I) and not re.search(r'[«»]',raw):
            answer=punctuated_dialog(raw) or marked_dialog(raw)
            if answer and (re.search(r'^[Вв]опрос\b|\? |^(?:[Кк]огда|[Мм]ожно|[Гг]де|[Кк]то|[Зз]ачем|[Чч]то|[Сс]колько|[Бб]удет|[Кк]ак|[Кк]уда)\b',raw) or answer.count('Ответ: ')>1):
                return polish(raw,refine(raw,answer))
        groups=None if clock_head else action_groups(raw)
        if groups: return groups
        # «Решим, выезжать в ... или ...» задаёт выбор. Он не
        # обещает, что второе событие действительно состоится.
        if re.search(r'\b\d\d?:\d\d\b.*\b(?:реш\w+|уточн\w+|узна\w+|выбира\w+|провер\w+|скаж\w+|обсуд\w+)\b.*\d\d?:\d\d (?:или|либо|если|ли)\b',raw,re.I):
            return raw
        # Чётко отделённые короткие заголовки помещений и предметы
        # внутри. Наличие выбора или союза помогает отличить от
        # чередования двух коротких фраз обычного рассказа.
        if (len(units)>=4 and len(units)%2==0
                and all(re.fullmatch(r'[А-ЯЁ][а-яё-]+',u) and u not in ('Вопрос','Ответ','Первое','Второе','Третье','Затем','Спасибо','Здравствуйте','Привет') for u in units[::2])
                and all(re.search(r' (?:и|или) |, ',u) and not re.search(r'\b(?:я|ты|он|она|они|мы|вы|но|здесь|там|что|ещё|если|когда|как|почему|это|уже|сегодня|да|нет|будет|есть|нет)\b',u,re.I) for u in units[1::2])):
            return '\n'.join('• '+t+'\n  ◦ '+'\n  ◦ '.join(cap(v) for v in u.split(', ')) for t,u in zip(units[::2],units[1::2]))
        # Общий день расписания сохраняем в заголовке. Вторая
        # дата потребовала бы нового заголовка, а одиночную встречу
        # обычный планировщик сам оставляет в строке.
        day=r'(?:[Вв]о? (?:понедельник|вторник|среду|четверг|пятницу|субботу|воскресенье)|[Сс]егодня|[Зз]автра|[Пп]ослезавтра)'
        head=re.fullmatch('('+day+r')[:,]? (.+)',raw)
        if head and not re.search(r'\b'+day+r'\b',head[2]):
            body=schedule(head[2])
            if body: return head[1]+':\n'+body
        timed=schedule(raw)
        if timed:
            return re.sub(r'(?<=\w) (не \w+(?:ая|ив|нув|вшись|аясь|ясь))\b',r', \1',timed)
        old=self.simple(raw)
        if re.match(r'^Первое \w+ ',raw) and re.search(r', а второе |^Первое дело ',raw) and not re.search(r'\bтретье\b',raw,re.I):
            return raw
        if BREAK.search(raw) and '\n\n' in old:
            if re.search(r'[.!?] ',raw):
                # Не навязываем новую пунктуацию соседним уже
                # оформленным предложениям из-за одной команды.
                if '\n\n' in old and re.search(r'(?i)[.!?] +новый абзац[.!,]? +',raw):
                    clean=re.split(r'(?i)(?<=[.!?]) +новый абзац[.!,]? +(?=[А-ЯЁA-Z])',raw)
                    if len(clean)==len(old.split('\n\n')): return sentences('\n\n'.join(map(cap,clean)))
            return boundaries(raw,polish(raw,sentences(explicit_paragraphs(raw,old,self.net,self.tags))))
        if BREAK.search(raw) and raw.islower() and not re.search(r'[.,:!?«»]',raw):
            # Нераспознанная команда между двумя развёрнутыми мыслями.
            # Прямые ссылки на сам «абзац» здесь не исполняем.
            chunks=BREAK.split(raw)
            if len(chunks)==2 and min(len(p.split()) for p in chunks)>=4 and not re.search(
                    r'\b(?:в|на|под|из|за|до|про|о|для|под|через|от|по|как|этот|над|перед)\s*$',chunks[0]) and not re.search(
                    r'\b(?:команд\w*|абзац (?:про|для|должен|начинается|содержит|поможет|о|можно|идёт|в|на|с|который)|фраз\w*|слов[ао]|добав\w*|встав\w*|замен\w*|нужен|текст\w*|напис\w*|нач\w*|отдельн\w*)\b',raw):
                split_text='\n\n'.join(sentence(part.strip()) for part in chunks)
                return boundaries(raw,explicit_paragraphs(raw,split_text,self.net,self.tags))
        x=canonical(raw)
        # Сеть читает фразу целиком. При превышении окна не теряем
        # хвост, возвращаем результат редактора без контекстной сети.
        if len(encode(x)[0])>self.net.encoder.config.max_position_embeddings: return old
        p=next(predictions(self.net,self.tags,[x],constrained=True))
        k=p['kind']
        if k==7:
            if len(re.findall(r'[.?!] ',raw)) and '?' not in raw and not re.search(r'\b(?:ответ|вопрос)\b',raw,re.I) and not re.match(r'(?:Можно|Кто|Чем|Где|Почему|Зачем|Куда|Как|Когда|Кому|Сколько|Како\w+|Что|Будет ли|Есть ли)\b',raw):
                return topics(sentences(raw))
            a=punctuated_dialog(raw) or marked_dialog(raw)
            if a: return polish(raw,refine(raw,a))
        if k==8 or re.search(r'[,?!] (?:— )?'+SAID+r' ',raw):
            citation=attribution(raw)
            if citation: return citation
            if '. ' in raw:
                lead,_,last=raw.rpartition('. ')
                citation=attribution(last)
                if citation: return sentences(lead)+'. '+citation
        proposal=choose(raw,x,old,p)
        if re.search(r'\b\d\d\.\d\d\.\d{4} в \d\d:\d\d\b',x):
            return sentence(x)
        if k==8 and '«' not in x and p['text'].count(': ')>=3 and not re.search(r'\b'+SAID+r'\b',x,re.I):
            # Некоторые метки совместимы с несколькими типами текста.
            # Сама структура из трёх пар «ключ: значение» однозначнее
            # класса, когда внутри значений есть собственные названия.
            candidate=label_fields(x,re.sub('[«»]','',p['text']))
            if candidate: proposal=candidate
        if k==6 and not re.search(r'\bдом \w+$',x,re.I) and p['confidence']>.65 and '«' not in x and ': ' not in x:
            fields=label_fields(x,p['text'])
            if fields: proposal=fields
        if '\n' in proposal and '«' in proposal and '«' not in x and proposal.count(': ')>=3:
            # Чужое поле в незакрытой цитате меняет область действия
            # текста. Если разделители однозначны, дадим сети ту же
            # анкету с иным разделителем. Слова и цифры те же.
            if any(row.count('«')!=row.count('»') for row in proposal.splitlines()):
                plain=re.sub(r'[.;] ', ', ',x).rstrip('.')
                alt=next(predictions(self.net,self.tags,[plain],constrained=True))
                proposal=label_fields(x,alt['text']) or sentence(x)
        if k==6:
            proposal=re.sub(r'(?m)^(Вид): (из [\w-]+) (на .+)$',r'\1 \2: \3',proposal)
            # После названия произведения с предлогом границу
            # ошибочно предсказывают перед «под/в/на». Внутри формы
            # сохраняем произнесённое название целиком.
            def title(m):
                field,extra,tail=m.groups()
                if extra and not re.match(r'^(?:в|из|на|у|за|по|над|под|со?|для|и|к|без|о|об) ',tail): return m[0]
                text=(extra or '').strip()+' '+tail
                text=text.strip()
                if re.match(r'^(?:про|об?|для|по|без|на|из|с|у|в|к) ',text,re.I) or '«' in text: return m[0]
                return field+': «'+cap(text)+'»'
            proposal=re.sub(r'(?m)^(Фильм|Песня|Экспозиция|Выставка|Спектакль|Роман|Пьеса|Книга|Картина|Постановка|Название (?:спектакля|программы|песни|фильма|группы|выставки|выпуска|передачи|произведения|вечера))( [а-яё-]+)?: ([^:\n]+)$',title,proposal)
            proposal=re.sub(r'(?m)^(Имя|Название|Текст|Надпись): (на [а-яё-]+) ([А-ЯЁ].+)$',r'\1 \2: \3',proposal)
            # В распознанном «Тема письма, отмена концерта» запятая
            # задаёт границу после зависимого существительного.
            proposal=re.sub(r'(?m)^((?:Тема|Место|Город|Пункт|Тип|Вид|Код|Номер|Адрес|Дата|Название|Время|Цвет|Срок|Имя|Способ|Количество)): ([а-яё-]+), (?![0-9])',r'\1 \2: ',proposal)
            proposal=re.sub(r'(?m)^((?:Школа|Отряд|Команда|Клуб|Группа|Организация|Студия|Фирма|Персонаж): )([а-яё])',lambda m:m[1]+cap(m[2]),proposal)
            proposal=re.sub(r'(?m)^(\w+) (село|деревня|овраг|гора|посёлок|парк|станция|город|площадь|платформа|улица): ([А-ЯЁ])',r'\1: \2 \3',proposal)
        if k==6:
            proposal=re.sub(r'(?m)^(Группа|Команда): (Старшая|Младшая|Средняя|Подготовительная|Вторая|Первая|Третья|Основная|Запасная)$',lambda m:m[1]+': '+m[2].lower(),proposal)
        if k==6 and '\n' in proposal and 'Название' in proposal:
            # Перед двумя прописными словами может стоять тип
            # объекта в родительном падеже. Разделитель не должен
            # сдвигать эту часть подписи в само имя.
            if re.match(r'Название [а-яё-]+ [А-ЯЁ][а-яё-]+ [А-ЯЁ]',raw):
                proposal=re.sub(r'^Название: (\w+) (?=[А-ЯЁ])',lambda m:'Название '+m[1].lower()+': ',proposal)
            proposal=re.sub(r'(?m)^(Название(?: [а-яё-]+)?: )([а-яё])',lambda m:m[1]+cap(m[2]),proposal)
        if k==6:
            proposal=re.sub(r'(?m)^((?:Ответственн(?:ый|ая)|Автор|Исполнитель|Контактное лицо|Куратор|Участник|Водитель|Курьер|Ведущ(?:ий|ая)|Руководитель): )([а-яё][а-яё-]+)$',lambda m:m[1]+cap(m[2]) if m[2] not in ('я','все','он','она','нет','мы','неизвестен','неизвестна') else m[0],proposal)
        # Если модель увидела вложенный список и предлог повторён
        # перед каждым заголовком, сохраняем общую часть альтернативы.
        if k==5 and ': ' not in raw and '• ' not in proposal and raw.startswith('Для ') and re.search(r'[.;] Для ',raw):
            pairs=[re.fullmatch(r'Для ([\w-]+) (.+)',part) for part in re.split(r'[.;] ',raw.rstrip('.'))]
            if all(pairs) and ', ' in raw:
                lines=[]
                for pair in pairs:
                    lines.append('• Для '+pair[1])
                    lines.extend('  ◦ '+cap(piece) for piece in re.split(
                        r', (?!если |котор|или |либо |но |чтобы |пока |когда |а |затем |без )',pair[2],flags=re.I))
                proposal='\n'.join(lines)
        if k==5 and '• ' not in proposal and intact(x,p['text']) and p['text'].count('• ')>=2 and re.search(r'\. (?:На|За|К|Для|В|Перед|Под|У|С|После) \w+ ',x) and not re.search(r', (?:а|но|и) ',x):
            proposal=p['text']
        if k==5 and '• ' in proposal:
            # Параллельные заголовки с явно произнесённой паузой.
            # Границы признаём только при совпадении предлогов и формата
            # обеих групп. Сохраняем многословные названия и дополнения.
            # В «На столе книга. Под столом пакет» обе группы могут
            # обозначать разные места. До первой запятой в каждом
            # фрагменте есть и заголовок, и первая позиция.
            places=[re.fullmatch(r'((?:В|На|Под|За|Перед|Для|У|К|После|До) [а-яё-]+) (.+)',part)
                    for part in re.split(r'[.;] ',raw.rstrip('.'))]
            if (all(places) and len(places)>=2 and all(', ' in m[2] for m in places)
                    and all(not re.search(r'(?:ого|ему|ых|ом|ую|ий|ая|ые|ой|ей|ым|им)$',m[1].split()[1])
                            or re.match('(?:Под|Перед) ',m[1]) for m in places)
                    and not re.search(r'\b(?:если|когда|пока|чтобы|но|а|котор\w*|уже|мы|перв\w*|втор\w*|трет\w*)\b',raw,re.I)
                    and all(1<len(m[2].split(',')[0].split()) or not re.match(r'(?:письму|уроку|проекту|секции|кабинету|сбору|плану) ',m[1].split()[1]+' ') for m in places)):
                lines=[]
                for m in places:
                    lines.append('• '+m[1])
                    lines.extend('  ◦ '+cap(w) for w in re.split(r', (?!или |либо )',m[2]))
                return '\n'.join(lines)
            headers=[re.fullmatch(r'((В|На|К|Для|За|У|Перед|После) [\w-]+(?: [\w-]+){0,2}), (.+)',part)
                     for part in re.split(r'[.;] ',raw.rstrip('.'))]
            if (len(headers)>=2 and all(headers) and len({m[2] for m in headers})==1
                    and not re.search(r'\b(?:если|когда|пока|поскольку|котор\w*|чтобы|поэтому)\b',raw,re.I)):
                lines=[]
                for m in headers:
                    lines.append('• '+m[1])
                    lines.extend('  ◦ '+cap(w) for w in re.split(r', (?!но |а |или |либо )',m[3]))
                return '\n'.join(lines)
            # Заголовки с одинаковым предлогом и первый предмет
            # не должны склеиваться. Нужны явные границы хотя бы
            # у второй группы и короткие однотипные заголовки.
            if ': ' not in raw and not re.search(r'\b(?:если|когда|пока|чтобы|но|а потом)\b',raw,re.I):
                segments=list(re.finditer(r'(?:^|[.;] )((?:В|На|Для|У|К) [а-яё-]+)[.:,]? ',raw))
                if len(segments)>=2 and segments[0].start()==0 and len({m[1].split()[0] for m in segments})==1 and not re.search(r'\b(?:перв\w*|втор\w*|трет\w*|кажд\w*|наш\w*|ваш\w*|весь|начал\w*|обеденн\w*|друг\w*|внутренн\w*|нов\w*)\b',raw,re.I):
                    lines=[]
                    for ix,seg in enumerate(segments):
                        body=raw[seg.end():segments[ix+1].start() if ix+1<len(segments) else None].strip('. ')
                        if not body or '. ' in body or re.search(r'(?:ого|ую|ыми|ым|ой|ей|ая|ий|ые|ых|ом|ую|ую|их)$',seg[1]):
                            lines=[]
                            break
                        lines.append('• '+seg[1])
                        lines.extend('  ◦ '+cap(w) for w in re.split(r', (?!если |котор|чтобы |но |когда |а |или |либо )',body,flags=re.I))
                    if lines: proposal='\n'.join(lines)
        if proposal.count(': ')>=3 and '\n' in proposal and '«' not in proposal:
            proposal=proposal.rstrip('.')
        # Без завершения, команды и переключения темы нет опоры
        # для разрыва внутри единственного предложения с пунктуацией.
        if re.fullmatch(r'[А-ЯЁ][^.!?]+[.?!]',raw) and '\n\n' in proposal and '\n\n' not in raw and not re.search(r'\b(?:теперь|кстати|абзац|с уважением|привет|здравствуй\w*|добро[ей]|обнимаю|спасибо|до встречи|до завтра|первое|вопрос|ответ)\b',raw,re.I) and not re.search(r'(?m)^([•☐]|[0-9]+\. )|,\n',proposal):
            return sentences(raw)
        if k==2 and 'Ответ: ' in proposal and 'ответ' not in raw.lower() and '?' not in raw:
            proposal=sentence(x)
        if k==1 or ',\n' in proposal:
            proposal=re.sub(r'(?m)^(Тво[яй]|Ваш[а]?),\n(?=[А-ЯЁ])',r'\1 ',letter(proposal))
            proposal=re.sub(r'^(.*?, )(Коллеги|Волонтёры|Друзья|Участники|Соседи|Родители|Партнёры|Ребята)(?=[.!])',lambda m:m[1]+m[2].lower(),proposal)
            proposal=re.sub(r'(?m)^((?:С пожелани(?:ем|ями)|С самыми|С наилучшими) [а-яё -]+) ([А-ЯЁ][а-яё-]+)\.?$',r'\1,\n\2',proposal)
            if ',\n' in proposal and proposal[-1:]=='.' and raw!=old and ', ' not in raw.rsplit('. ',1)[-1]:
                proposal=proposal.rstrip('.')
        if k in (0,1,2,7,8): proposal=sentences(proposal)
        if re.search(r'\d,\d+ ',proposal):
            proposal=re.sub(r'(\d,\d+) (?:грамм(?:а|ов)?)\b',r'\1 г',proposal)
        result=boundaries(raw,polish(raw,refine(raw,proposal)))
        if result.startswith('«') and ', — ' in result and result.count(' — ')==1:
            result=re.sub(r'(, — '+SAID+r' [А-ЯЁ]\w+,) (если|хотя|пока|когда|потому что|но) ',r'\1 — \2 ',result)
        result=re.sub(r'\b([Аа]|И|и), если\b',r'\1 если',result)
        if '  ◦ ' in result:
            result=re.sub(r'(?<=\w) (Над|Под|Перед|Без|За|Для|После|Из|У) (?=[а-яё])',lambda m:m[0].lower(),result)
        if k in (0,2) or result==raw and re.search(r'\. Теперь (?:о |об |про )',raw):
            result=topics(result)
            result=re.sub(r'(?m)(?:^|(?<=[.!?] ))Похоже (?=(?:дело |мы |они |нам |она |он |завтра |сегодня ))','Похоже, ',result)
            result=re.sub(r'(?m)^(Что до [а-яё-]+) (?=[а-яё-]+ (?:уже |пока |ещё |будут |нужно ))',r'\1, ',result)
            if k==2: result=prose(result)
            # Вводная тема с продолжением не должна отделяться от
            # него, даже если перед первой фразой нет глагола.
            result=re.sub(r'(?m)^(Теперь (?:о |об |про )[^.\n]+\.)\n\n',r'\1 ',result)
        return result
