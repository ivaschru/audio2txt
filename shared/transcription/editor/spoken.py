"""Локальные решения при неоднозначных голосовых командах и числах.

Эта часть работает поверх той же разметки CRF. Новых сырых текстов из
приложений здесь нет. Предложение пользователя не должно исчезнуть, когда
в нём обсуждают абзац или перечисляют варианты выбора.
"""
import re
from intent import PATTERN as BREAK, is_command
from numbers_ru import DIGITS, HOURS, choices
from structure import (cap, sentence, quantities, ACTION, SUM, repair,
                       answer_pairs, groups, events, TIME_PAIR, SPOKEN_MINUTES, task_list)

# Чтобы отличить «нужен новый абзац о ходе работ» от команды между фразами,
# сначала смотрим на слова по обе стороны каждого вхождения по отдельности.
MENTION=re.compile(r'\b(?:нужен|нужны|этот|сам|любой|мой|ваш|про|случае|написать|добавить|добавь|начать|начни|сделать|начинаю|будет|наш|обсудим|вставить|вставил|предложил|предлагаю|предусмотрен)\s+$',re.I)
SUBJECT=re.compile(r'\s+(?:о|об|про|для|идёт|идет|содержит|был|появился|начинается|состоит|называется|означает|должен|пока не нужен|не нужен)\b',re.I)
TOPIC=re.compile(r'(?<=[.!?]) +(?=(?:по поводу|что касается|теперь (?:об?|про)|а теперь (?:об?|про)|отдельно (?:об?|про))\s)',re.I)
DAYS='первого второго третьего четвёртого пятого шестого седьмого восьмого девятого десятого одиннадцатого двенадцатого'.split()
HALF={s:(i or 12) for i,s in enumerate(DAYS)}
GEN='нуля одного двух трёх четырёх пяти шести семи восьми девяти десяти одиннадцати двенадцати тринадцати четырнадцати пятнадцати шестнадцати семнадцати восемнадцати девятнадцати двадцати'.split()
GEN_NUM={s:i for i,s in enumerate(GEN)}
GEN_NUM.update({'двадцати пяти':25,'тридцати':30,'сорока':40,'пятидесяти':50,'ста':100,'двухсот':200,'трёхсот':300,
                'четырёхсот':400,'пятисот':500,'полутора':'1,5','двух с половиной':'2,5','трёх с половиной':'3,5'})
UNITS={'килограммов':'кг','килограмма':'кг','метров':'м','метра':'м','литра':'л','литров':'л',
       'километров':'км','километра':'км','сантиметров':'см','миллиметров':'мм','граммов':'г','процентов':'%'}
AMOUNT=re.compile(r'\b('+choices(GEN_NUM)+r') ('+choices(UNITS)+r')\b',re.I)
CODE=re.compile(r'\b(кодом|кода|коду|код|индексом|номером|номер (?:группы|билета|партии|заявки)|партия) ('+choices(DIGITS)+r'(?: '+choices(DIGITS)+r')+)\b',re.I)
CLOCK=re.compile(r'\b(в|к|до|после) ('+choices(HOURS)+r') ноль ('+choices(DIGITS)+r')\b',re.I)
# В «до семнадцати тридцати» второе число обозначает минуты. Сочетание
# с единицей измерения или более длинным числом оставляем как есть.
TILL=re.compile(r'\b(до|после|к) ('+choices(GEN[1:20])+r') (десяти|пятнадцати|двадцати|тридцати|сорока|пятидесяти)\b(?! (?:'+choices(GEN_NUM)+r'|'+choices(UNITS)+r'|минут)\b)',re.I)
BALANCE=re.compile(r'(?:\b(?:сто|двести|триста|тысяч[и]?|тысячи|ста|миллиона|тридцати|сорока|двадцати)|\d)\s+$',re.I)


def measures(t):
    # Не разбираем цитаты и идентификаторы как числа. Записи ведущих
    # нулей приводятся к цифрам, без преобразования всего кода в int.
    if any(x in t for x in ('«','»','"')): return t
    t=CODE.sub(lambda m:m[1]+' '+''.join(DIGITS[w] for w in m[2].lower().split()),t)
    t=CLOCK.sub(lambda m:f'{m[1]} {HOURS[m[2].lower()]:02}:0'+DIGITS[m[3].lower()],t)
    t=TILL.sub(lambda m:f'{m[1]} {GEN_NUM[m[2].lower()]:02}:{GEN_NUM[m[3].lower()]:02}',t)
    def count(m):
        before=m.string[:m.start()]
        if BALANCE.search(before) or re.search(r'\bоколо (?:\w+, точнее, )?$',before,re.I): return m[0]
        return str(GEN_NUM[m[1].lower()])+' '+UNITS[m[2].lower()]
    t=AMOUNT.sub(count,t)
    t=re.sub(r'\b(в|к|до|после) (\d):([0-5]\d)\b',r'\1 0\2:\3',t,flags=re.I)
    return t


def punctuation(s):
    # Маркеры придаточного и короткие ответы. Не ставим запятую после
    # отрицания в «нет сахара» и в конструкциях «да и», «да нет».
    s=re.sub(r'(?<=\w) (?=если (?:не |все |она |он |будет |будут |мы |они |вы |ты |я ))',', ',s)
    s=re.sub(r'(?<=\w) (?=пока не (?:\w+ут|\w+ют|\w+ат|\w+ят|\w+ешь|\w+ишь)\b)',', ',s)
    s=re.sub(r'^(Ответ: (?:Да|Нет)) (?=если\b|только\b|но\b|сначала\b|когда\b|уже\b|нужно\b|можно\b|обойд[её]мся\b)',r'\1, ',s,flags=re.M)
    # Начальное условие без знаков. Вторая часть начинается с явного
    # глагола. В прочих случаях границы остаются на усмотрение модели.
    s=re.sub(r'(?m)^(Если [^,.;!?\n]{2,62}?) (?=(?:\w+йте|\w+ём|\w+им|оставь|подложи|возьми|принеси|напиши|звони|позвони|скажи|проверь|сделай|открой|закрой|пришли|перенеси)\b)',r'\1, ',s)
    # «Тот, кто…» и «те, кто…» часто встречаются в кратком ответе.
    s=re.sub(r'\b(тот|те|тем|тех|того|тому) кто\b',r'\1, кто',s,flags=re.I)
    return s


def paragraphs(t):
    spans=[]
    for m in BREAK.finditer(t):
        left=t[:m.start()]
        right=t[m.end():]
        if MENTION.search(left) or left.endswith(('«','"')): continue
        if re.search(r'\b(?:команда|слова|фраза|значит|означает)\s+$',left,re.I): continue
        # «Для…» может начинать самостоятельную фразу. После явной точки
        # и при заглавной букве это надёжнее, чем список предлогов.
        if SUBJECT.match(right) and not (left.rstrip().endswith(('.','!','?')) and right.lstrip()[:1].isupper()): continue
        if is_command(t,m): spans.append(m.span())
    if not spans:
        if BREAK.search(t) and not re.search(r'\b(?:команда|слова|фраза|значит|означает)\s+новый абзац\b',t,re.I):
            return TOPIC.sub('\n\n',t)
        if TOPIC.search(t) and '«' not in t:
            return TOPIC.sub('\n\n',t)
        return None
    if re.match('заголовок ',t,re.I) or any(v in t for v in ('«','»','"')): return None
    parts=[]
    start=0
    for a,b in spans+[(len(t),len(t))]:
        part=t[start:a].strip(' ,')
        if start: part=part.lstrip('.: ')
        if part: parts.append(punctuation(sentence(part)))
        start=b
    return '\n\n'.join(parts) if parts else t


def timetable(t):
    # Допускаем «ровно» без часов и минут только в ряду событий.
    # Сохраняем крайний срок с предлогом «к» и не делим время выбора.
    if not re.match(r'(?:(?:в|к) )?(?:\d\d?:\d\d|'+choices(HOURS)+r'\b|полдень\b)',t,re.I):
        return
    # В одном расписании время бывает и словами, и цифрами. В одиночном
    # «восемь пятнадцать» недостаточно контекста для такой замены.
    if TIME_PAIR.match(t) and re.search(r'\b\d\d?:\d\d\b',t):
        t=TIME_PAIR.sub(lambda m:f'{HOURS[m[1].lower()]:02}:{SPOKEN_MINUTES[m[2].lower()]:02}',t)
    candidate=quantities(repair(t))
    if re.search(r'\b(?:нет|точнее|вернее)\b',candidate,re.I): return
    candidate=re.sub(r'\b('+choices(HOURS)+r') ровно\b',lambda m:f'{HOURS[m[1].lower()]:02}:00',candidate,flags=re.I)
    candidate=re.sub(r'\bв полдень\b','в 12:00',candidate,flags=re.I)
    candidate=re.sub(r'\bв половине ('+choices(HALF)+r')\b',lambda m:f'в {HALF[m[1].lower()]:02}:30',candidate,flags=re.I)
    if re.search(r'\b(?:между|до|или|либо)\s+(?:в )?\d{1,2}:',candidate,re.I): return
    if len(re.findall(r'\d\d?:\d\d',candidate))<2: return
    candidate=re.sub(r' и (?=в \d{1,2}:\d\d\b)',', ',candidate)
    result=events(candidate)
    if result and ' — ' in result and '\n' in result: return punctuation(result)


def explicit(t):
    # При описании ранга или двух вариантов слова «первое» и «второе»
    # не номера пунктов. Это решение должно предшествовать prepare().
    if re.search(r'\bпервое (?:из|место|блюдо|впечатление|число|слово|правило|время)\b',t,re.I):
        return sentence(t)
    # Явный заголовок с двоеточием задаёт область списка. Вложенные
    # группы и форму «метка: значение» отдаём их собственным разборам.
    head=re.fullmatch(r'([^:;.!?\n]{1,48}): ([^:\n]+)',t)
    if head and not re.match(r'вопрос|ответ|цитата|пример',head[1],re.I):
        items=task_list(head[2])
        if items and items.startswith('☐ ') and items.count('☐ ')>=2:
            return cap(head[1])+':\n'+items
    if BREAK.search(t) or TOPIC.search(t):
        p=paragraphs(t)
        if p: return p
    # Маркеры пунктов разбираем до групп с тире. Иначе условие после
    # запятой («не наносить, если ...») превращается в новый подпункт.
    # Пояснение внутри последнего пункта оставляем на месте. Отделяем
    # только явный итог после границы предложения.
    if re.match(r'первое\s*[:—–-]',t,re.I) and re.search(r'\bвторое\s*[:—–-]',t,re.I):
        parts=re.split(r'(?:^|[.;,] +)(первое|второе|третье|четв[её]ртое|пятое)\s*[:—–-]\s*',t,flags=re.I)
        order=['первое','второе','третье','четвёртое','пятое']
        if len(parts)>=5 and [w.lower().replace('четвертое','четвёртое') for w in parts[1::2]]==order[:len(parts)//2]:
            out='\n'.join(str(i)+'. '+sentence(p) for i,p in enumerate(parts[2::2],1))
            last=out.split('\n')
            last[-1]=re.sub(r'(?<=[.!?]) +(?='+SUM+r')','\n\n',last[-1],count=1,flags=re.I)
            return '\n'.join(last)
    if re.match(r'вопрос\b',t,re.I):
        # «Вопрос, когда начинаем? Завтра» уже имеет явный разделитель.
        # Произносить слово «ответ» перед каждым ответом необязательно.
        if t.count('?')==1 and not re.search(r'\bответ\b',t,re.I):
            question=re.fullmatch(r'вопрос[,:— ]+([^.!?]+)\? +([^?!]+)',t,re.I)
            if question and not re.search(r'\b(?:сказал|спросил|уточнил)[аи]?\b',question[2],re.I):
                return 'Вопрос: '+sentence(question[1],'?')+'\nОтвет: '+sentence(question[2].lstrip('—–- '))
        qa=answer_pairs(t)
        if qa: return punctuation(qa)
    # Перечень с альтернативой «чай или кофе» сохраняется как один пункт.
    if re.search(r' (?:или|либо) ',t,re.I):
        action=r'(?:'+ACTION+r'|найти|прийти|уйти|выйти|пройти|зайти|перейти)'
        if t.count(': ')>=2:
            group=groups(t)
            if group: return group
        items=re.split(r', +| +и +',t.rstrip('.'))
        if len(items)>=3 and all(re.match(r'(?:не )?'+action+r'\b',x,re.I) for x in items) and not re.search(
                r' (?:или|либо) (?:не )?'+action+r'\b',t,re.I):
            return '\n'.join('☐ '+cap(s) for s in items)
    # Явная вопросительная интонация плюс слова автора важнее
    # общего разбиения «вопрос — ответ» в нижнем слое редактора.
    reported=re.fullmatch(r'([^«»?!]+)\?\s*[—–-]\s*((?:поинтересовал(?:ся|ась|ись)|переспросил[аи]?|спросил[аи]?|уточнил[аи]?) .+)',t,re.I)
    if reported: return '«'+cap(reported[1])+'?» — '+reported[2].rstrip('.')+'.'
    # «Пётр спросил, когда ...» – косвенная речь. При прямом обращении
    # восстановим вопросительный знак без замены глагола или выбора.
    m=re.fullmatch(r'([а-яё-]+ спросил[аи]?)[,: ]+((?:ты|вы|мы|можно|поедем|идём|будем|пойдём|успеем|нужен|нужно) .+?)[?.]?',t,re.I)
    if m and not re.search(r'\bли\b|[«»"]',m[2],re.I):
        return cap(m[1])+': «'+cap(m[2])+'?»'
    # Явно произнесённые поля регулируют регистр названий и фамилий.
    # Для неизвестных полей с длинной подписью не придумываем ключ.
    if re.match(r'(?:город|пункт выдачи|труппа|группа|организация|адрес|место сбора|получатель|отель|маршрут|имя|фамилия)\b',t,re.I):
        keys=r'(?:город(?: гастролей)?|пункт выдачи|группа|команда|организация|имя|фамилия|труппа|код(?: [а-яё-]+(?= \d))?|сцена|сбор|место сбора|адрес|отель|получатель|отправитель|запасной выход|вход для \w+|вид \w+|название|маршрут|телефон|время сбора)'
        fields=list(re.finditer(r'\b'+keys+r'\b[ :—]+',t,re.I))
        if len(fields)>=3 and not fields[0].start():
            output=[]
            for i,m in enumerate(fields):
                value=t[m.end():fields[i+1].start() if i+1<len(fields) else len(t)].strip(' ;,.')
                key=m[0].strip(' :—')
                if not value or re.search(r'[!?]|\b(?:не|или|вы|ты|мы|уже|меня|если)\b',value,re.I):
                    break
                if re.fullmatch(r'город(?: гастролей)?|имя|фамилия|получатель|отправитель',key,re.I) and re.fullmatch('[а-яё-]+(?: [а-яё-]+)?',value):
                    value=' '.join(map(cap,value.split()))
                output.append(cap(key)+': '+value)
            if len(output)==len(fields): return '\n'.join(output)
    if t.count(' — ')>=2 and not re.search(r'\b\d+:\d+|[«»?!]|\bпервое\b',t):
        rows=re.split(r'[,;] +(?=[\w-]+(?: [\w-]+){0,2} — )',t.rstrip('.'))
        if len(rows)>=3 and all(re.fullmatch(r'[\w-]+(?: [\w-]+){0,2} — [^.!?—]+',x) for x in rows):
            return '\n'.join(cap(x.replace(' — ',': ')) for x in rows)
    return timetable(t)


def finish(t,result):
    if result==t or '«' in result: return result
    if '\n' in result:
        result=punctuation(result)
    if re.search(r'(?m)^\d+\. ',result):
        start=result.rfind('\n')
        tail=result[start+1:]
        if re.match(r'\d+\. ',tail):
            tail=re.sub(r'(?<=[а-яё]) +(?=(?:после этого|в итоге|на этом|теперь всё|всё это|и то и другое) )',
                        lambda m:'.\n\n',tail,flags=re.I)
            tail=re.sub(r'(?<=\n\n)([а-яё])',lambda m:m[1].upper(),tail)
            result=result[:start+1]+tail
    return result
