"""Границы, для которых одного пословного решения недостаточно.

Работаем только с текстом. Разбор явных команд и хорошо различимых
конструкций не требует наличия GigaAM, нейросервера или доступа к файлам.
"""
import re
from numbers_ru import NUM, HOURS, MINUTES, DIGITS, MONTHS, DAYNUM, choices, normalize

FLAGS=re.I|re.S
LEAD=r'(?:привет|здравствуй(?:те)?|добрый (?:день|вечер)|доброе утро)'
FAREWELL=(r'(?:с уважением|с благодарностью|заранее спасибо|спасибо(?: за \w+)?|'
          r'всего доброго|с наилучшими пожеланиями|до встречи|до скорого|до вечера|до понедельника|до связи|целую|хорошего дня|с приветом|до свидания|до завтра|обнимаю|с теплом|с любовью|твоя? \w+|твоя \w+|пока)')
ACTION=r'(?:[а-яё-]{2,}(?:ть(?:ся)?|сти|зти|чь)|(?:на|при|пере|вы|за|у|до|про|подо|ото)йти)'
SUM=(r'(?:это всё|всё это|оба |обе |на этом |все (?:эти|дела|вещи|покупки|задачи)|тогда |'
     r'и то и другое|в общем|в итоге|в целом|итого|не забыть всё|а теперь|после этого|больше ничего не (?:надо|нужно|требуется)|пока этого достаточно)')
TALK=r'(?:сказал[аи]?|произн[её]с(?:ла)?|сообщил[аи]?|отметил[аи]?|добавил[аи]?|объявил[аи]?|ответил[аи]?|попросил[аи]?|написал[аи]?|предупредил[аи]?|уточнил[аи]?|прошептал[аи]?|спросил[аи]?|пояснил[аи]?|напомнил[аи]?|напечатал[аи]?|пояснил[аи]?|передал[аи]?|добавил[аи]?|написали|передали|указал[аи]?|было|гласит|написано|сказано|подчеркнул[аи]?)'
PEOPLE=r'(?:автор|хранител(?:ь|ьница)|ведущ(?:ий|ая)|координатор|проводник|контактное лицо|получатель|имя|фамилия|отчество|ответственн(?:ый|ая)|редактор|преподаватель|руководитель|куратор|докладчик|менеджер)'
FIELD=(r'(?:'+PEOPLE+r'|тип покрытия|место сбора|сырьё|партия|остаток|экспонат|занятие|мастерская|маршрут|кабинет|доступ|поле|заказчик|исполнитель|содержимое|датчик|крышка|объект|номер [а-яё-]+(?= (?:\d|один|два|три|четыре|пять|шесть|семь|восемь|девять|двадцать|тридцать|сорок|пятьдесят|шестьдесят|семьдесят|восемьдесят|девяносто)\b)|материал|длина|глубина|диаметр|ширина|толщина|номер партии|номер заказа|дата выдачи|фирма|получатель|наименование|товар|состав|поставщик|страна|место проведения|количество мест|контактное лицо|производитель|тип|артикул|ткань|начало|окончание|издание|оттенок|название проекта|автор|номер телефона|имя|фамилия|отчество|город|улица|дом|квартира|офис|этаж|подъезд|адрес|почта|'
       r'телефон|контакт|дата|срок|место|размер|цвет|высота|вес|объём|количество|номер|'
       r'время|тираж|формат|стоимость|материал|цена|статус|доставка|заказ|оплата|меню|'
       r'бумага|материалы|столик|крепёж|покрытие|название|организация|должность|категория|отдел|тема|отделка)')
CORRECTION=re.compile(r'\b(?:нет|точнее|вернее|ой)\b',re.I)


def cap(x):
    return x[:1].upper()+x[1:]


def sentence(x,mark='.'):
    x=x.strip(' \n,;')
    return cap(x)+('' if not x or x.endswith(('.','!','?','…')) else mark)


def repair(text):
    """При самопоправке с «нет» требуется сопоставимая пара значений.
    Повтор предлога сам по себе ничего не отменяет («в кассе нет в наличии»).
    Слова в цитате не являются командами форматирования.
    """
    if not CORRECTION.search(text) or re.search('[«»"]',text):
        return text
    text=re.sub(r'\b(?:в\s+)?\d{1,2}:\d\d[ ,]+нет[ ,]+((?:в\s+)?\d{1,2}:\d\d)\b',r'\1',text,flags=re.I)
    # Дни недели в винительном и родительном падежах с тем же предлогом.
    day=r'(?:понедельник[а]?|вторник[а]?|сред[уы]|четверг[а]?|пятниц[уы]|суббот[уы]|воскресень[ея])'
    text=re.sub(r'\b(в|во|на|до|после|с) '+day+r'[ ,]+нет[ ,]+(\1 '+day+r')\b',r'\2',text,flags=re.I)
    text=re.sub(r'\b(в|на|под|из|до|от|у|за|для|после) [а-яё-]+[ ,]+(?:точнее|вернее)[ ,]+(\1 [а-яё-]+)\b',r'\2',text,flags=re.I)
    # Не удаляем первое из двух произвольных слов по «нет» или «ой».
    # Для «точнее» и «вернее» исключаем вводные с отдельной репликой.
    def replacement(m):
        a,b=m[1],m[2]
        if a.lower() in ('нет','нельзя','никогда','ни','никто','ничего','кроме','нужен','можно','стоит','буду','могу','без','не','уже','или','и','да','его','она','он','это','я','мы','мне','тебе','конечно') or b.lower() in ('не','нет','я','ты','вы','он','она','они','мы','но','и','а','это','у','к','в','на','мне','ничего'):
            return m[0]
        if a[0].isupper() and b[0].isupper(): return m[0]
        if b.lower().endswith(('ть','ться','йте','ет','ют')): return m[0]
        return cap(b) if m.start()==0 and a[0].isupper() else b
    return re.sub(r'\b(\w+),\s*(?:точнее|вернее),\s*(\w+)\b',replacement,text,flags=re.I)


def answer_pairs(t):
    # Явные метки определяют границы даже в сплошной строке. Слово
    # «вопрос» без ответа, как в «вопрос остаётся открытым», не команда.
    if re.match(r'(?:когда|зачем|где|кто|куда|сколько|почему|как|какой|чем)\b',t,re.I):
        m=re.fullmatch(r'(.+?)[ ,?]+ответ[: ]+(.+)',t,FLAGS)
        if m: return 'Вопрос: '+sentence(m[1],'?')+'\nОтвет: '+sentence(m[2])
    bits=re.split(r'\b(вопрос|ответ)\b[ :—,-]*',t,flags=re.I)
    if not bits[0] and len(bits)>4 and len(bits)%4==1 and all(
            b.lower()==('вопрос' if i%2==0 else 'ответ') for i,b in enumerate(bits[1::2])):
        values=bits[2::2]
        if all(x.strip(' .?,!') for x in values):
            return '\n\n'.join('Вопрос: '+sentence(q.strip(' .,?'),'?' )+'\nОтвет: '+sentence(a)
                                for q,a in zip(values[::2],values[1::2]))
    # Одиночный вопрос с продолжением часто бывает риторическим.
    if t.count('?')==1 and re.search(r'\?\s*—\s*',t):
        q,a=re.split(r'\?\s*—\s*',t)
        if a.strip(): return 'Вопрос: '+sentence(q,'?')+'\nОтвет: '+sentence(a)
    if t.count('?')>=2:
        pairs=re.findall(r'([^?!.\n]+)\?\s*(?:[—–-]\s*)?([^?!.\n]+)[.!]?(?:\s+|$)',t)
        # Проверяем полноту разбора, чтобы не потерять вступление/заключение.
        if len(pairs)>1 and re.findall(r'\w+',t)==re.findall(r'\w+',' '.join(q+' '+a for q,a in pairs)):
            return '\n\n'.join('Вопрос: '+sentence(q.strip(),'?')+'\nОтвет: '+sentence(a) for q,a in pairs)


def fields(t):
    if re.search(r'[?!]|\b(?:это|этот|этой|который|где|мне|нам|нужен|нужна|измени[лт]|уже|если|через)\b',t,re.I):
        return
    # Два явно названных ключа. У первой пары нет права поглотить
    # предшествующую фразу, если это часть предложения.
    # Непомеченные короткие характеристики разделяем только когда
    # все части похожи на поля и содержат признак/значение.
    pieces=re.split(r'[.,;]\s+',t.rstrip('.'))
    if len(pieces)>=3 and all(re.fullmatch(r'[\w-]+ (?:[\w-]+(?:ый|ий|ой|ая|ое|ые|на|ен|ён|ты|то)|«[^»]+»|(?:из|с|на|без|по|для|через|под) \w+)',p,re.I) for p in pieces):
        return '\n'.join(cap(p.replace(' ',': ',1)) for p in pieces)
    spans=list(re.finditer(r'\b'+FIELD+r'\b[ :—-]+',t,re.I))
    spans=[m for m in spans if not (m[0].strip(' :,—').lower()=='номер' and re.search(r'\b(?:школа|лицей|завод|цех|участок|гимназия|училище|колледж|отделение) +$',t[:m.start()],re.I))]
    if len(spans)<2: return
    headline=t[:spans[0].start()].strip(' .,:')
    if headline and not re.fullmatch(r'(?:для|карточка|данные|параметры|анкета|характеристики|заказ)\s+\w+(?:\s+\w+)?',headline,re.I): return
    if len(spans)<3 and not re.search('[:,—;]',t):
        # Для двух полей без разделителя нужна дополнительная подсказка:
        # числовое значение, признак «без/из» или граница предложения.
        if not re.search(r'\. |(?:^| )\d| (?:без|из) ',t): return
    rows=[cap(headline)] if headline else []
    for i,span in enumerate(spans):
        key=span[0].strip(' :—-')
        value=t[span.end():spans[i+1].start() if i+1<len(spans) else len(t)].strip(' ,;.\n')
        if not value or len(value.split())>6 or re.search(r'\b(?:был[аи]?|будет|если|вот|или|уже|мы|они|я|ты)\b',value,re.I): return
        if key.lower() in ('дом','подъезд','квартира','этаж','офис','номер','тираж','количество'):
            value=str(NUM.get(value.lower(),value))
            if key.lower() in ('тираж','количество'):
                value=re.sub(r'^('+choices(NUM)+r') (?=штук|экземпляров)',lambda m:str(NUM[m[1].lower()])+' ',value,flags=re.I)
        if re.fullmatch(PEOPLE,key,re.I) and re.fullmatch('[а-яё-]+',value) and value.lower() not in ('неизвестен','неизвестна','отсутствует','нет','скрыто','уточняется'):
            value=cap(value)
        rows.append(cap(key)+': '+value)
    return '\n'.join(rows)


def groups(t):
    # Двоеточие/тире перед перечнем. Хотя бы в одной группе
    # должно быть несколько элементов. В адресах «город: ... улица: ...» таких элементов нет.
    m=re.fullmatch(r'(для \w+) (?:собери|возьми|подготовь) (.+?); (для \w+) [—:-] (.+?)[.]?',t,re.I)
    if m and ',' in m[2] and ',' in m[4]:
        label=t[:m.start(2)].strip()
        t=label+': '+m[2]+'. '+m[3]+': '+m[4]
    chunks=re.split(r'[.;]\s+(?=[^.;]+?[:—])',t.rstrip('.'))
    if len(chunks)<2: return
    has_enumeration=False
    rows=[]
    for chunk in chunks:
        pair=re.fullmatch(r'([^:—.]+?)\s*[:—]\s*(.+)',chunk)
        if not pair: return
        values=re.split(r',\s+|\s+и\s+',pair[2])
        if any(not v.strip() for v in values): return
        has_enumeration |= len(values)>1
        rows.append('• '+cap(pair[1]))
        rows.extend('  ◦ '+cap(v.strip()) for v in values)
    if has_enumeration: return '\n'.join(rows)


# Без слова «в» пара числительных надёжна только в расписании.
# Требуем две полные временные метки с действиями, в том числе «ноль пять».
SPOKEN_MINUTES={**MINUTES,**{'ноль '+w:int(d) for w,d in DIGITS.items()}}
TIME_PAIR=re.compile(r'\b('+choices(HOURS)+r') ('+choices(SPOKEN_MINUTES)+
                     r')(?=[, —-]+(?:не )?'+ACTION+r'\b)',re.I)


def events(t):
    spoken=list(TIME_PAIR.finditer(t))
    if len(spoken)>=2 and spoken[0].start()==0:
        t=TIME_PAIR.sub(lambda m:f'{HOURS[m[1].lower()]:02}:{SPOKEN_MINUTES[m[2].lower()]:02}',t)
    matches=list(re.finditer(r'(?<!\w)(?:(?:в|к)\s+)?([01]?\d|2[0-3]):([0-5]\d)\b\s*[-–—]?\s*',t,re.I))
    if len(matches)<2 or matches[0].start()!=0 or re.search(r'\b(?:или|либо|до|между)\s+(?:в )?\d{1,2}:',t,re.I):
        return
    if len(matches)==2 and t[:1].isupper() and t.endswith('.') and ',' in t:
        # Два сказуемых в личной форме описывают связное предложение,
        # а не обязательно два независимых пункта плана.
        if all(re.search(r'\b\w+(?:ается|яется|ются|ает|яет|ит|ут|ют)\b',t[m.end():matches[i+1].start() if i==0 else len(t)],re.I)
               for i,m in enumerate(matches)): return t
    out=[]
    for i,m in enumerate(matches):
        end=matches[i+1].start() if i+1<len(matches) else len(t)
        value=t[m.end():end].strip(' ,;.')
        if not value or value.lower().endswith((' и',' или',' в',' до',' либо',' с')): return
        # «К» означает крайний срок. Превращать его в точное время нельзя.
        prefix='К ' if m[0].lower().startswith('к') else ''
        out.append(prefix+f'{int(m[1]):02d}:{m[2]} — '+value)
    return '\n'.join(out)


def letter(t):
    m=re.fullmatch(r'('+LEAD+r'), +([А-ЯЁ][а-яё-]+), +(.+[.!?]) +('+FAREWELL+r'),? +([\w-]+\.?)',t,FLAGS)
    if m and m[2][:1].isupper():
        return cap(m[1])+', '+m[2]+'!\n\n'+cap(m[3])+'\n\n'+cap(m[4])+',\n'+cap(m[5])
    # Обращение между приветствием и телом письма. Без запятой
    # используем заглавную букву или короткое имя перед просьбой.
    plain=re.fullmatch(r'('+LEAD+r')[, ]+([\w-]+)[!, .]+(.+?)\s+('+FAREWELL+r')[, ]+([\w-]+\.?)',t,FLAGS)
    if plain and not re.search('[.!?]',t[:plain.start(3)]) and not re.search(r'[.!?]',plain[3]):
        to=plain[2]
        collective=to.lower() in ('команда','коллеги','ребята','друзья','всем','родители')
        if to.lower() not in ('я','мы','ты','вы','он','она','это','что','в','на','с','у','не','по','уже','тут','там','как','когда','если','а','прошу','жду','завтра','сегодня','вчера','пожалуйста') and not to.lower().endswith(('йте','юсь','аем','ите','ешь','ишь','лась','лся','ьте','ьте')):
            name=to.lower() if collective else cap(to)
            body=re.sub(r'(?<=\w) пожалуйста (?=\w)',', пожалуйста, ',plain[3],flags=re.I)
            return cap(plain[1])+', '+name+'!\n\n'+sentence(body)+'\n\n'+cap(plain[4])+',\n'+cap(plain[5])
    # Используем поставленные распознавателем знаки и регистр имён.
    # Без признака подписи короткое приветствие остаётся в одной строке.
    m=re.fullmatch(r'(.{0,25}?\b'+LEAD+r'\b[^.!?]{0,24}[.!?])\s+(.+[.!?])\s+('+FAREWELL+r'),? +([\w-]+\.?)',t,FLAGS)
    if m: return cap(m[1])+'\n\n'+cap(m[2])+'\n\n'+cap(m[3])+',\n'+cap(m[4])
    m=re.fullmatch(r'(.{0,25}?\b(?i:'+LEAD+r')\b[^.!?]{0,24}[.!?])\s+(.+[.!?])\s+((?:Твой|Твоя|Ваш|Ваша) +[А-ЯЁ][а-яё-]+\.?|[А-ЯЁ][а-яё-]+)',t)
    if m: return cap(m[1])+'\n\n'+cap(m[2])+'\n\n'+m[3]


def quoted(t):
    question=re.fullmatch(r'([\w-]+ '+TALK+r')[,: ]+((?:слышишь|видишь|знаешь|помнишь)) (как|где|когда|что) (.+?)[?.]?',t,re.I)
    if question:
        return cap(question[1])+': «'+cap(question[2])+', '+question[3]+' '+question[4]+'?»'
    # Распознанные кавычки и слова автора не теряем при восстановлении
    # границы. Несколько цитат не объединяем в одну.
    m=re.fullmatch(r'(.+?\b(?:'+TALK+r'|появил[ао]сь|высветил[ао]сь))\s+«([^«»]+)»\.?',t,FLAGS)
    if m:
        content=re.sub(r'^(Осторожно|Внимание) +',r'\1, ',m[2])
        return cap(m[1])+': «'+content+'»'+('' if content.endswith(('!','?','…')) else '.')
    m=re.fullmatch(r'«([^«»]+)»\s+('+TALK+r'\b.+)',t,FLAGS)
    if m:
        return '«'+m[1]+'»'+('' if m[1].endswith(('!','?','…')) else ',')+' — '+m[2].rstrip('.')+'.'
    if '«' in t or '»' in t:
        return re.sub(r'(»[.!?]|»,\s*—\s*[^.!?]+[.!?]) +(?=[А-ЯЁ])',r'\1\n\n',t)
    m=re.fullmatch(r'(.+?\b'+TALK+r'(?: дословно)?)[:, ]+цитирую[,: ]+(.+?)[., ]+конец цитаты[., ]*(.*)',t,FLAGS)
    if m:
        return cap(m[1])+': «'+cap(m[2])+'».'+('\n\n'+sentence(m[3]) if m[3] else '')
    m=re.fullmatch(r'([^.!?]*?\b'+TALK+r'(?: дословно)?)[:, ]+((?:что|чтобы|как|где|когда|зачем)\b.+)',t,FLAGS)
    if m: return sentence(m[1]+', '+m[2])


def task_list(t):
    # Явные команды дают надёжную границу даже если объяснение состоит
    # из нескольких предложений. «Если успеешь, купить...» не заголовок.
    if re.match(r'1 +'+ACTION+r'\b',t,re.I) and re.search(r'\s2 +'+ACTION+r'\b',t,re.I):
        indices=re.split(r'(?:^|\s)(\d+) +(?='+ACTION+r'\b)',t,flags=re.I)
        if [int(x) for x in indices[1::2]]==list(range(1,len(indices)//2+1)):
            return '\n'.join(n+'. '+cap(v) for n,v in zip(indices[1::2],indices[2::2]))
    if re.match(r'1\. +\D',t):
        numbered=re.split(r'(?:^|\s)([1-9]\d*)\. +',t)
        if len(numbered)>=5 and [int(x) for x in numbered[1::2]]==list(range(1,len(numbered)//2+1)):
            return '\n'.join(n+'. '+(sentence(v) if ',' in v else cap(v)) for n,v in zip(numbered[1::2],numbered[2::2]))
    if re.match('начни чек-лист',t,re.I) and re.search(r'\bпервый пункт\b',t,re.I):
        body,*tail=re.split(r'\bконец списка\b[., ]*',t,maxsplit=1,flags=re.I)
        values=re.split(r'\b(?:первый|второй|третий|четвёртый|четвертый|пятый|следующий) пункт\b[., ]*',body,flags=re.I)
        if len(values)>2 and re.fullmatch(r'начни чек-лист[.:, ]*',values[0],re.I):
            return '\n'.join('☐ '+cap(s.strip(' ,.')) for s in values[1:])+('\n\n'+sentence(tail[0]) if tail and tail[0] else '')
    h=re.match(r'(?:(не забудь(?:те)?|нужно|важно|до \w+|дела на \w+|план на \w+|список дел|надо успеть|на сегодня|на завтра|задачи на \w+)[:, ]+)?(?:начни чек-лист[. :,]+)?',t,re.I)
    initial=t[h.end():].strip()
    if not re.match(ACTION+r'\b',initial,re.I) or re.search(r'\b(?:или|чтобы|либо)\b',initial,re.I): return
    # Вставка последнего предложения зависит от его отношения ко всем
    # пунктам, не от самой точки. Другие случаи оставляем модели.
    initial=re.sub(r', +(?='+SUM+r')','. ',initial,flags=re.I)
    core,*suffix=re.split(r'[.!?] +(?!(?:'+ACTION+r')\b)',initial,maxsplit=1,flags=re.I)
    parts=re.split(r'(?:[,.;]\s*|\s+и\s+)(?=(?:(?:затем|потом|не) )?'+ACTION+r'\b)',core.strip(' .'),flags=re.I)
    if len(parts)==1 and (h[0] or re.match(ACTION+r'\b',initial,re.I)):
        # В телеграфном перечне у двух независимых действий есть
        # собственные дополнения. Не разрываем «решить поехать» и
        # цели с «для», «чтобы», «или», «надо» и «хочу».
        raw=re.split(r'\s+(?=(?:не )?'+ACTION+r'\b)',core.strip(' .'),flags=re.I)
        if len(raw)>=2 and all(2<=len(x.split())<=6 for x in raw) and not re.search(
                r'[,;]|\b(?:надо|нужно|для|потом|затем|или|можно|пока|чтобы|не|как|если|всё|ли|а|и)\b',core,re.I):
            parts=raw
    if len(parts)<2 or not all(re.match(r'(?:(?:затем|потом|не) )?'+ACTION+r'\b',p,re.I) for p in parts): return
    out=(cap(h[1])+':\n' if h[1] else '')+'\n'.join('☐ '+cap(p.strip(' .')) for p in parts)
    if not suffix: return out
    if re.match(SUM,suffix[0],re.I): return out+'\n\n'+sentence(suffix[0])
    if re.match(r'(?i)(?:его|её|ему|он|она|оно|их|им|это|сразу|особенно)\b',suffix[0]): return out+'. '+sentence(suffix[0])


def explicit(t):
    """Сохраняем дословное употребление команд, в частности в вопросах."""
    if re.search(r'\b(?:команд\w*|означает|значит|слов[ао]?)\s+(?:новый абзац|конец списка)\b',t,re.I):
        result=re.sub(r'\b(новый абзац|конец списка)\b',r'«\1»',t,flags=re.I)
        return sentence(result,'?' if re.match(r'(?:что|как|зачем)\b',t,re.I) else '.')
    # В диалоге двоеточия после «Вопрос» и «Ответ» обозначают реплики,
    # а не имена колонок. Слова автора после тире также не ответ.
    if '×' in t and not re.search(r'\b(?:вопрос|цитирую|первое|новый абзац)\b',t,re.I):
        return sentence(t)
    if re.match(r'вопрос\b',t,re.I):
        dialogue=answer_pairs(t)
        if dialogue: return dialogue
    if re.match(r'новый абзац (?:начинается|начинался|был|появился|отделён|нужен|содержит|здесь|идёт)\b',t,re.I):
        return sentence(t)
    if re.search(r'\bдобавил[аи]? \d+(?:,\d+)? (?:г|л|кг|м|см|мм|мл)\b',t,re.I):
        return sentence(t)
    if re.match(r'на вопрос\b',t,re.I) and t.endswith('.') and '«' not in t:
        return t
    author=re.fullmatch(r'(.+?[!?…])\s*[—–-]\s*('+TALK+r' .+)',t,re.I)
    if author and '«' not in t:
        return '«'+cap(author[1])+'» — '+author[2].rstrip('.')+'.'
    delimited=re.split(r'(?:;|\.|,)\s+(?=[\w-]+(?:\s+[\w-]+){0,3}: )',t.rstrip('.'))
    if len(delimited)>=2 and all(re.match(r'^[\w-]+(?:\s+[\w-]+){0,3}: .+',s) for s in delimited):
        if not any(re.search(r'[,]\s|\sи\s',part.split(': ',1)[1]) for part in delimited):
            return '\n'.join(cap(s) for s in delimited)
    if re.match(r'код(?: [а-яё-]+)? \d+\b',t,re.I) and not any(c in t for c in '?!'):
        return sentence(re.sub(r'(\d+) +(?=оставить|сохранить|не терять|не убирать|не удалять|проверить)',r'\1, ',t,flags=re.I))
    if re.search(r'\bцитирую\b.+\bконец цитаты\b',t,re.I):
        direct=quoted(t)
        if direct: return direct
    m=re.fullmatch(r'((?:на|в) [\w-]+ (?:было )?(?:написано|указано|сказано))[ :]+([^«».!?]+)[.]?',t,re.I)
    if m and not re.search(r'\d',m[2]): return cap(m[1])+': «'+cap(m[2])+'».'
    if re.fullmatch(r'(?:по|для|на) [\w-]+ и (?:по|для|на) .+',t,re.I):
        return sentence(t)
    schedule=events(t)
    if schedule: return schedule
    if re.search(r'\b(?:или|либо)\b',t,re.I) and not re.search(r'\b(?:первое|новый абзац|вопрос)\b',t,re.I):
        return sentence(t,'?' if re.match(r'^(?:как|почему|можно|ты (?:знаешь|узнал|помнишь))\b',t,re.I) else '.')
    if re.search(r'[.!?] +(?:На соседн|За окном|По другому |В другом |На другом )',t) and '«' not in t:
        return re.sub(r'(?<=[.!?]) +(?=(?:На соседн|За окном|По другому |В другом |На другом ))','\n\n',t)
    # Переход с законченной реплики на новую тему. Знак сохраняется.
    if re.search(r'[.!?]\s+(?:кстати,|а теперь|теперь (?:про|о|об) |тем временем|ещё одна новость)',t,re.I):
        return re.sub(r'(?<=[.!?])\s+(?=(?:кстати,|а теперь|теперь (?:про|о|об) |тем временем|ещё одна новость))','\n\n',t,flags=re.I)
    if re.search(r'\bдословно\b',t,re.I) and not re.search(r'[«»"]',t):
        m=re.fullmatch(r'(.+?дословно)[, :]+(.+)',t,re.I)
        if m: return cap(m[1])+': «'+cap(m[2].rstrip('.'))+'».'
    for parser in (letter,answer_pairs,task_list,groups,join_groups,fields,quoted):
        result=parser(t)
        if result: return result
    if re.match(r'^(?:[А-ЯЁа-яё-]+ ){1,2}'+LEAD+r' ',t,re.I):
        m=re.fullmatch(r'(.+?) ('+LEAD+r') (.+?) ('+FAREWELL+r') ([А-ЯЁа-яё-]+)\.?',t,re.I)
        if m and not re.search('[.!?]',m[1]):
            body=re.sub(r'(?<=\w) пожалуйста (?=\w)',', пожалуйста, ',m[3],flags=re.I)
            return cap(m[1])+', '+m[2].lower()+'!\n\n'+sentence(body)+'\n\n'+cap(m[4])+',\n'+cap(m[5])
    if re.search(r'\bновый абзац\b',t,re.I):
        bits=re.split(r'\s*\bновый абзац\b[., ]*',t,flags=re.I)
        result=[]
        for item in bits:
            if not item: continue
            if re.match(r'заголовок\b',item,re.I):
                result.append(cap(item.split(' ',1)[-1].strip(' .,')))
            else: result.append(sentence(item))
        return '\n\n'.join(result)


def preserve(t):
    """Пунктуация на входе – полезный сигнал. Полную фразу пропускаем,
    если ни один из признаков не указывает на смену структуры."""
    if not (t[:1].isupper() or t[:1].isdigit()) or not t.endswith(('.','?','!','…')): return False
    markers=(r'\b(?:первое\b.+?\bвторое|цитирую|новый абзац|начни чек-лист|конец списка|'
             r'вопрос\b.+?\bответ|а теперь|кстати|ещё одна новость|тем временем)\b')
    if len(re.findall(r'[.?!] +',t))>=2 and re.search(r'[.?!] +(?:у |по |на |рядом |вдоль |в |во |за )',t,re.I):
        return False
    if re.search(r'[.!?] +(?:внизу |на соседн|в другом |за окном |вверху |на другом |по другому )',t,re.I): return False
    if re.search(markers,t,FLAGS) or len(re.findall(r'\d{1,2}:\d\d',t))>1: return False
    if len(re.findall(r'[:—]',t))>=2 or re.match(r'(?:для|на|к|в) \w+ [^.!?]*, [^.!?]+\. (?:для|на|к|в) \w+ [^.!?]*,',t,re.I): return False
    if re.match(r'[^.!?]*?\b'+TALK+r'\b[: ]+',t,re.I) and 'что' not in t.lower().split(): return False
    if re.match(r'[^.!?]*?\b'+LEAD+r'\b',t,re.I) and re.search(FAREWELL,t,re.I): return False
    if re.match(r'(?:до \w+|дела на \w+|список дел|план на \w+|'+ACTION+r')\b',t,re.I) and len(re.findall(r'\b'+ACTION+r'\b',t,re.I))>=2: return False
    return True


DECIMALS={**DIGITS,'одна':'1','две':'2','нуля':'0','одной':'1','двух':'2',
          'трёх':'3','трех':'3','четырёх':'4','пяти':'5','шести':'6',
          'семи':'7','восьми':'8','девяти':'9'}
FRACTION=re.compile(r'\b('+choices(DECIMALS)+r') цел(?:ых|ая|ой) ('+choices(DECIMALS)+r') десят(?:ых|ая|ой)\b',re.I)
DATIVE_DAYS={s[:-3]+('ему' if s.endswith('его') else 'ому'):i for s,i in DAYNUM.items()}
DATIVE_DATE=re.compile(r'\b(к) ('+choices(DATIVE_DAYS)+r') ('+choices(MONTHS)+r')\b',re.I)
LENGTHS={'миллиметр':'мм','сантиметр':'см','метр':'м','километр':'км'}
LENGTH_WORDS={key+end:abbr for key,abbr in LENGTHS.items() for end in ('','а','ов')}
SIDE=choices(NUM)+r'|\d+(?:[.,]\d+)?'
SIZE=re.compile(r'\b(размером|размер|габариты|формат|рамк[ауи]|коробк[ауи]|лист|плакат|холст|экран|доска|доску|листок) ('+SIDE+r') на ('+SIDE+r') ('+choices(LENGTH_WORDS)+r')\b',re.I)


def precise_measures(t):
    def length(m):
        def side(s):
            return str(NUM.get(s.lower(),s)).replace('.',',')
        return f'{m[1]} {side(m[2])} × {side(m[3])} {LENGTH_WORDS[m[4].lower()]}'
    t=SIZE.sub(length,t)
    t=DATIVE_DATE.sub(lambda m:f'{m[1]} {DATIVE_DAYS[m[2].lower()]} {m[3]}',t)
    t=FRACTION.sub(lambda m:DECIMALS[m[1].lower()]+','+DECIMALS[m[2].lower()],t)
    t=re.sub(r'(?<![\d.])(\d+)\.(\d+)(?=\s+(?:миллиметр|сантиметр|метр|килограмм|грамм|литр|процент|километр))',
             r'\1,\2',t,flags=re.I)
    def date(m):
        import datetime
        try: d=datetime.date(int(m[3]),int(m[2]),int(m[1]))
        except ValueError: return m[0]
        return d.strftime('%d.%m.%Y')
    return re.sub(r'(?<![\d.])(\d{1,2})\.(\d{1,2})\.(\d{4})(?!\.\d|\d)',date,t)


def quantities(t):
    if re.search(r'[«»"]',t): return t
    # Десятые обрабатываем целиком, иначе единица измерения
    # присоединится только к последней цифре. У кода точки не меняем.
    t=precise_measures(t)
    # Формы после «около», «больше» и «меньше» отличны от именительного.
    cases={'пяти':5,'шести':6,'семи':7,'восьми':8,'девяти':9,'десяти':10,
           'одиннадцати':11,'двенадцати':12,'пятнадцати':15,'двадцати':20,
           'тридцати':30,'сорока':40,'пятидесяти':50,'ста':100}
    units={'сантиметров':'см','миллиметров':'мм','миллиметра':'мм','метров':'м','километров':'км','рублей':'рублей',
           'минут':'минут','процентов':'%','килограммов':'кг','литров':'л','граммов':'г','грамма':'г'}
    t=re.sub(r'\b(больше|меньше|около|порядка|от|до) ('+choices(cases)+r') ('+choices(units)+r')\b',
             lambda m:f'{m[1]} {cases[m[2].lower()]} {units[m[3].lower()]}',t,flags=re.I)
    measures={w:n for w,n in NUM.items() if isinstance(n,int)}
    t=re.sub(r'\b('+choices(measures)+r') (миллиметров|миллиметра|грамма|граммов)\b',
             lambda m:f'{measures[m[1].lower()]} {units[m[2].lower()]}' if not re.search(r'\b(?:сто|двести|триста|тысяча) +$',m.string[:m.start()],re.I) else m[0],t,flags=re.I)
    # Произносимое после слова «код» определение отделяем от цифр.
    # ноль два пять». Не превращать первую цифру в целое число.
    named=r'\b(код (?!'+choices(NUM)+r'\b)[а-яё-]+|номер (?:замка|ячейки|заказа|талона|пропуска))\s+'
    ds=choices(DIGITS)
    t=re.sub(named+'('+ds+r'(?:\s+'+ds+r'){1,})\b',
             lambda m:m[1]+' '+''.join(DIGITS[w] for w in m[2].lower().split()),t,flags=re.I)
    t=re.sub(r'(\d) миллиметр(?:ов|а)?\b',r'\1 мм',t,flags=re.I)
    s=normalize(t)
    # После «код ноль» может идти двузначное число, произнесённое слитно.
    tens=[word for word,n in NUM.items() if isinstance(n,int) and 10<=n<=99]
    s=re.sub(r'\b(код) ноль ('+choices(tens)+r')\b(?!\s+(?:'+choices(NUM)+r')\b)',
             lambda m:m[1]+' 0'+str(NUM[m[2].lower()]),s,flags=re.I)
    s=re.sub(r'\bполметра\b','0,5 м',s,flags=re.I)
    # Не дописываем часы там, где их нет. Целый утренний или вечерний
    # час имеет однозначную интерпретацию в 24-часовом формате.
    def daytime(m):
        n=HOURS[m[1].lower()]
        period=m[2].lower()
        if not 1<=n<=12 or (period in ('утра','вечера') and n==12): return m[0]
        if period in ('дня','вечера') and n<12: n+=12
        return 'в '+f'{n:02d}:00'
    s=re.sub(r'\bв ('+choices(HOURS)+r') (утра|дня|вечера)\b',daytime,s,flags=re.I)
    s=re.sub(r'\b(0\d:\d\d|1[01]:\d\d) утра\b',r'\1',s,flags=re.I)
    if len(re.findall(r'\d{1,2}:\d\d',s))>=1 and re.match(r'(?:в )?\d{1,2}:\d\d',s,re.I):
        options=[word for word,n in HOURS.items() if n>=13]
        s=re.sub(r'\bв ('+choices(options)+r') (?=[а-яё])',lambda m:'в '+str(HOURS[m[1].lower()])+':00 ',s,flags=re.I)
    # Сохраняем две меры раздельно. «2 м 10 см» не теряет указанные
    # сантиметры и не превращается в число с иной точностью.
    hundreds='сто двести триста четыреста пятьсот шестьсот семьсот восемьсот девятьсот'.split()
    costs={w:(i+1)*100 for i,w in enumerate(hundreds)}
    small=[word for word,n in NUM.items() if isinstance(n,int) and n>0]
    s=re.sub(r'\b('+choices(costs)+r')(?: ('+choices(small)+r'))? (рублей|процентов|метров|штук)\b',
             lambda m:str(costs[m[1].lower()]+(NUM[m[2].lower()] if m[2] else 0))+' '+m[3],s,flags=re.I)
    return s


def check_proposal(source,proposed):
    """Внутренние символы пунктов не должны остаться без группы.
    В противном случае возвращаем сохранённую реплику. Исходные числа
    проверяются до и после рендера отдельно от предположений об их смысле."""
    if not re.search(r'☐|◦|•|«|»|Вопрос:|Ответ:|^\d+\. ',proposed) and not re.search(r'\b(?:первое|новый абзац)\b',source,re.I):
        if source.endswith(('.','!','?')) and not proposed.endswith(('.','!','?')) and ': ' not in proposed:
            proposed+=source[-1]
        # «Теперь он…» и «Теперь она…» продолжат предыдущую тему.
        proposed=re.sub(r'\n\n(?=Теперь (?:он|она|они|оно|его|её|их)\b)',' ',proposed)
    if re.search(r',\s*(?:пока|если|чтобы|когда|хотя|потому что)\b',source,re.I) or (
            ', ' in source and '\n\n' in proposed and not re.search(r'[•◦☐«]|Вопрос:|Ответ:',proposed)):
        # В готовом сложном предложении изменяем только разрыв между
        # предложениями. Перенос внутри условия способен обратить смысл.
        sentences=re.split(r'(?<=[.!?]) +',source)
        if all(part.endswith(('.','!','?')) for part in sentences) and not re.search(r'\bпервое\b',source,re.I):
            def join(i,part):
                if not i: return part
                start=re.escape(' '.join(part.split()[:2]))
                gap='\n\n' if re.search(r'\n\n'+start,proposed,re.I) else ' '
                return gap+part
            return ''.join(join(i,x) for i,x in enumerate(sentences))
    if re.search(r'\b\w+(?:ал|ила|ала|или|ило|ало|ял|яли|яла) — \d',proposed):
        proposed=re.sub(r'(\w+(?:ал|ила|ала|или|ило|ало|ял|яли|яла)) — (?=\d)',r'\1 ',proposed)
    if re.match(r'^(?:к|в) \d{1,2}:\d\d ',source,re.I) and len(re.findall(r'\d{1,2}:\d\d',source))==1:
        return sentence(source)
    if any(ch in proposed for ch in '◦•'):
        lines=proposed.splitlines()
        groups=[n for n,v in enumerate(lines) if v.startswith('• ')]
        if not groups or any(n+1==len(lines) or not lines[n+1].startswith('  ◦ ') for n in groups):
            return sentence(source)
        if proposed.find('◦')<proposed.find('•'): return sentence(source)
    # Не переносим пунктуацию от соседних структур на дату или запрос.
    if re.match(r'\d{1,2} [а-яё]+ ',source,re.I) and ('\n' in proposed or ' — ' in proposed):
        return sentence(source)
    if re.match(r'^(?:когда|где|кто|как\w*|чем|зачем|сколько|почему|куда)\b',source,re.I) and '?' not in source and not re.search(r'\bпервое\b',source,re.I):
        if '?\n' in proposed and proposed.count('?\n')==1:
            q,a=proposed.split('?\n',1)
            if '\n' not in q and '\n' not in a and len(q.split())>=2:
                return 'Вопрос: '+q+'?\nОтвет: '+sentence(a.rstrip('?'))
        if '\n' not in proposed: return sentence(source,'?')
    parts=proposed.split('\n\n')
    if len(parts)>1 and all(len(p.splitlines())==2 and p.splitlines()[0].endswith('?') for p in parts):
        pairs=[p.splitlines() for p in parts]
        if not any(q.startswith('Вопрос:') for q,_ in pairs):
            return '\n\n'.join('Вопрос: '+q+'\nОтвет: '+sentence(a.rstrip('?')) for q,a in pairs)
    if re.search(r'\d',source) and re.search(r'[:,]\s',source) and not re.search(r'\bпервое\b',source,re.I) and ':' not in proposed.replace(' — ', ''):
        if '\n' not in proposed: return sentence(source)
    if proposed.count('☐')==1 and 'чек-лист' not in source.lower():
        return sentence(source)
    if re.search(r'[а-яё]\.[а-яё]',proposed,re.I): return sentence(source)
    if re.search(r'\b(?:мне|нас|мы|его|они|вам|я|ты|вы)\b',source,re.I) and '•' in proposed and not re.search(r'[:—]',source):
        return sentence(source)
    if proposed.count('\n')==1 and re.search(r'\d{1,2}:\d\d',proposed) and ' или ' in source:
        return sentence(source)
    # В свободном предложении нет заголовка, артикула или краткой
    # подписи. Не пропускаем завершающую точку из-за метки конца списка.
    if '\n' not in proposed and not proposed.endswith(('.','?','!','…','»')) and ': ' not in proposed:
        return sentence(proposed)
    return proposed


def join_groups(t):
    """Два предмета на группу и два наблюдаемых параллельных заголовка.
    Встречаются явные адресаты с предлогами и места хранения. Предлог
    остаётся в заголовке, диктующий может отличать «на» от «для»."""
    if t.lower().count(' и ')!=2: return
    h=r'(?:для (?:\w+(?:ой|ей|ого|ых) )?\w+|на \w+(?: для \w+)?|в \w+ (?:для )?\w+)'
    m=re.fullmatch(r'('+h+r')[:, ]+(.+?) и (.+?)[,; ]+(?:а )?('+h+r')[:, ]+(.+?) и (.+?)[.]?',t,re.I)
    if not m: return
    if m[1].split()[0].lower()!=m[4].split()[0].lower():
        # Во второй группе может опускаться родовое слово «набор».
        if ' для ' not in m[1].lower() or not m[4].lower().startswith('для '): return
    if any(re.search(r'\b(он|она|мы|они|или|его|вчера|сегодня|уже)\b|[.?!]',v,re.I) for v in m.groups()): return
    lines=[]
    for label,x,y in (m.groups()[:3],m.groups()[3:]):
        x=x.lstrip("—–- ")
        # Сохраняем глагол как часть заголовка, чтобы не терять действие.
        split=re.fullmatch(r'((?:нужны|возьми|положи|собери|входят|включить|положить|надо взять|выбрали|понадобятся)) (.+)',x,re.I)
        if split: label+=' '+split[1]; x=split[2]
        lines.extend(['• '+cap(label),'  ◦ '+cap(x),'  ◦ '+cap(y)])
    return '\n'.join(lines)


def faithful(prepared,result):
    """Не позволяем статистической модели терять неразмеченное содержание.
    Служебные «и» или «в» можно убрать только на границе пунктов. Остальные
    токены, в том числе коды, отрицания и имена, идут в исходном порядке.
    Явные команды и подготовка чисел происходят до этой проверки.
    """
    def tokens(t):
        return re.findall(r'\d+:\d+|\d+(?:[.,]\d+)+|[\w]+(?:[-’]\w+)*|[%₽]',t.casefold())
    old=tokens(prepared)
    new=tokens(result)
    if not old: return prepared
    # Метки диалога добавляем только при появлении распознанных границ.
    if result.startswith('Вопрос: ') and 'вопрос' not in old:
        new=tokens(re.sub(r'^(?:Вопрос|Ответ): ','',result,flags=re.M))
    j=0
    for i,w in enumerate(old):
        if j<len(new) and w==new[j]:
            j+=1
        elif w=='и' and ('☐' in result or '◦' in result):
            continue
        elif w=='в' and i+1<len(old) and ':' in old[i+1] and '\n' in result:
            continue
        else:
            return None
    return result if j==len(new) else None
