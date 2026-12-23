"""Контекст свободной диктовки. Числа обрабатываются раньше разметки:
каждая составная величина должна превратиться в одно целое, а не в
несколько цифр, которые сеть сможет разнести по разным предложениям.
"""
import re
from numbers_ru import NUM, HOURS, DIGITS, DAYNUM, MONTHS, choices
from structure import SPOKEN_MINUTES, events, quantities, repair
from spoken import HALF, punctuation, measures, GEN_NUM

# «Два на три» бывает счётом игры. Ищем именно две стороны с общей
# единицей длины. Не заменяем хвост «тысяча сто на ...» числом 100.
NUMERIC={**NUM,'сто':100,'двести':200,'триста':300,'четыреста':400,'пятьсот':500,
         'две':2,'одна':1}
# В размере «сто двадцать на ...» захватываем обе части одной
# величины. Не применяем преобразование до проверки единицы.
HUNDREDS={w:v*100 for v,w in enumerate('сто двести триста четыреста пятьсот шестьсот семьсот восемьсот девятьсот'.split(),1)}
SIDE=choices(HUNDREDS)+r' '+choices(k for k,v in NUMERIC.items() if isinstance(v,int) and 0<v<100)+r'|'+choices(NUMERIC)+r'|\d+(?:[,.]\d+)?'
UNIT={'мм':'миллиметр','см':'сантиметр','м':'метр','км':'километр'}
LENGTH={s+end:k for k,s in UNIT.items() for end in ('','а','ов')}
LENGTH.update({k:k for k in UNIT})
SIZE=re.compile(r'\b('+SIDE+r') (?:на|х|x|×) ('+SIDE+r') ('+choices(LENGTH)+r')\b',re.I)
MORE=re.compile(r'(?:\b(?:сто|двести|триста|четыреста|пятьсот|тысяч[аи]?|две тысячи|сот|цел(?:ых|ая|ую|ой)|с половиной)|\d) $',re.I)
FRACTIONS={**{k+' десятых':'0,'+str(n) for k,n in GEN_NUM.items() if isinstance(n,int) and 1<n<10},
           **{k+' десятых':'0,'+str(n) for k,n in NUMERIC.items() if isinstance(n,int) and 1<n<10},
           'одну десятую':'0,1','одна десятая':'0,1','одной десятой':'0,1',
           'полторы':'1,5','две с половиной':'2,5','три с половиной':'3,5'}
# Падеж после «к полутора» или «трёх с половиной» относится ко
# всей мере. Берём последние слова только вместе с числительным.
FRACTIONS.update({w+' с половиной':str(v)+',5' for w,v in {**NUMERIC,**GEN_NUM}.items()
                  if isinstance(v,int) and 1<=v<=99})
FRACTIONS.update({'полтора':'1,5','полутора':'1,5'})
PARTS={**LENGTH,'граммов':'г','литров':'л','килограммов':'кг','процентов':'%','литрам':'л',
       'метрам':'м','граммам':'г','килограммам':'кг','километрам':'км','миллилитра':'мл','миллилитров':'мл','тонны':'т','тонн':'т','литра':'л','килограмма':'кг','грамма':'г','процента':'%'}
# Для целой и дробной частей нужен общий разбор: при замене
# только хвоста «одна целая две десятых» получится «одна целая 0,2».
WHOLE={k:v for k,v in {**NUMERIC,**GEN_NUM}.items() if isinstance(v,int) and v<100}
TENTHS=choices(k for k,v in WHOLE.items() if 0<v<10)
MIXED=re.compile(r'\b('+choices(WHOLE)+r') цел(?:ая|ых|ую|ой) ('+TENTHS+r') десят(?:ая|ых|ую|ой) ('+choices(PARTS)+r')\b',re.I)
FRAC=re.compile(r'\b('+choices(FRACTIONS)+r') ('+choices(PARTS)+r')\b',re.I)
CODE_PAIR=choices(k for k,v in NUM.items() if isinstance(v,int) and 10<=v<100)
CODES=re.compile(r'\b((?:номер|код|версия)(?: [а-яё-]+)?|заказ[ау]?|билет[ау]?|ячейк[аиуе]|метка|на бирке|биркой|бирка|шкафчик|жетон|пароль|заявк[аи]) (ноль(?: '+choices(DIGITS)+r')+)\b',re.I)
MONTHNO={m:i for i,m in enumerate(MONTHS,1)}
# «первого марта две тысячи ... года». Вне полного календарного
# выражения порядковые числительные сами по себе датой не являются.
YEARS={k:v for k,v in DAYNUM.items()}
for decade,name,ordinal in ((30,'тридцать','тридцатого'),(40,'сорок','сорокового'),(50,'пятьдесят','пятидесятого')):
    YEARS[ordinal]=decade
    YEARS.update({name+' '+k:decade+n for k,n in DAYNUM.items() if n<10})
DAY={**DAYNUM,**{k[:-2]+'е':v for k,v in DAYNUM.items() if k.endswith('ого')}}
DAY['третье']=3
DAY.update({k[:-3]+'ому':v for k,v in DAYNUM.items() if k.endswith('ого')})
DAY['третьему']=3
# Для «документ датирован седьмым июня» нужен творительный.
# Составные дни оканчиваются тем же порядковым числительным.
DAY.update({k[:-3]+'ым':v for k,v in DAYNUM.items() if k.endswith('ого')})
DAY['третьим']=3
DATE=re.compile(r'\b('+choices(DAY)+r'|\d\d?) ('+choices(MONTHNO)+r'|(?:ноль )?'+choices([k for k,v in DAY.items() if v<=12])+
                r') (?:две тысячи ('+choices(YEARS)+r')|(\d{4}))(?: год[ау]?)?\b',re.I)


# Диктовка бывает с пробелом вместо двоеточия. Без другого события
# не трактуем пару цифр как часы: это может быть номер места или код.
BARE=re.compile(r'(?<![\w.:])([01]?\d|2[0-3]) ([0-5]\d)(?![\w.:])')
PARTDAY=re.compile(r'\b('+choices(HOURS)+r')(?: ('+choices(SPOKEN_MINUTES)+r'))?(?: час(?:а|ов)?)? (утра|вечера|дня|ночи)\b',re.I)
GENHOURS={k:v for k,v in GEN_NUM.items() if isinstance(v,int) and v<24}
GENMIN={k:v for k,v in {**GEN_NUM,**NUMERIC}.items() if isinstance(v,int) and 0<v<10}
CLOCK_HOURS={**GENHOURS,**HOURS}
CLOCKZERO=re.compile(r'\b(время|к|до|после|в) ('+choices(CLOCK_HOURS)+r') ноль ('+choices(GENMIN)+r')\b',re.I)
MILLI=re.compile(r'\b('+choices(GEN_NUM)+r') (?:миллилитр(?:ов|а)?|мл)\b',re.I)
SPACED_DATE=re.compile(r'\b(на|от|до|к|после|дата|откроют|закроют|пройдут|состоится|пройдёт|начнётся|назначен[ао]?) (\d\d?) (\d\d?) ((?:19|20)\d\d)\b',re.I)
THREE=re.compile(r'\b('+SIDE+r') (?:на|х|x|×) ('+SIDE+r') (?:на|х|x|×) ('+SIDE+r') ('+choices(LENGTH)+r')\b',re.I)


# Десятки с единицами и творительный падеж. Короткий список
# окончаний относится к единицам измерения, без единицы выражение
# остаётся словесным и не интерпретируется как время.
OBLIQUE={**GEN_NUM}
for t,w in enumerate(('двадцати','тридцати','сорока','пятидесяти','шестидесяти','семидесяти','восьмидесяти','девяноста'),2):
    OBLIQUE[w]=t*10
    OBLIQUE.update({w+' '+k:t*10+v for k,v in GENMIN.items()})
OBLIQUE.update({w:n for n,w in enumerate('одним двумя тремя четырьмя пятью шестью семью восемью девятью десятью одиннадцатью двенадцатью тринадцатью четырнадцатью пятнадцатью шестнадцатью семнадцатью восемнадцатью девятнадцатью двадцатью'.split(),1)})
OB_UNITS={stem+end:abbr for abbr,stem in {**UNIT,'г':'грамм','кг':'килограмм','л':'литр','мл':'миллилитр','%':'процент'}.items() for end in ('ом','ами','а','ов','ах','у','ам')}
MEASURE=re.compile(r'\b('+choices(OBLIQUE)+r') ('+choices(OB_UNITS)+r')\b',re.I)


def period(m):
    # «На два дня» и «через три дня» – длительность и срок.
    # Только отметку часа разрешено превращать в 14:00 или 15:00.
    if m[3].lower()=='дня' and not m[2] and not re.search(r'\bчас(?:а|ов)?\b',m[0]):
        if not re.search(r'\b(?:в|к|ровно|около|после|до|с) $',m.string[:m.start()],re.I): return m[0]
    h=HOURS[m[1].lower()]
    if not 1<=h<=12: return m[0]
    part=m[3].lower()
    if part in ('утра','вечера') and h==12: return m[0]
    if part in ('дня','вечера') and h<12: h+=12
    if part=='ночи' and h==12: h=0
    minutes=SPOKEN_MINUTES[m[2].lower()] if m[2] else 0
    return f'{h:02}:{minutes:02}'


def spaced(m):
    import datetime
    try: return m[1]+' '+datetime.date(int(m[4]),int(m[3]),int(m[2])).strftime('%d.%m.%Y')
    except ValueError: return m[0]


# Диктовка сумм до миллиона. Каждая тройка разрядов – целая
# часть с необязательными сотнями. Сочетание «двадцать две»
# используется именно для числа тысяч. Не запускаем на датах и кодах.
CARDINAL={k:v for k,v in NUMERIC.items() if isinstance(v,int) and 0<v<100}
for w,v in list(CARDINAL.items()):
    if w.endswith((' один',' два')):
        CARDINAL[w.rsplit(' ',1)[0]+(' одна' if v%10==1 else ' две')]=v
TRIPLET='(?:'+choices(HUNDREDS)+'(?: '+choices(CARDINAL)+')?|'+choices(CARDINAL)+')'
PRICE=re.compile(r'\b(?:('+TRIPLET+r') )?(тысяча|тысячу|тысячи|тысяч)(?: ('+TRIPLET+r'))? (рубль|рубля|рублей|евро|доллар(?:ов|а)?|тенге)\b',re.I)


def money(m):
    def chunk(words):
        if words in CARDINAL: return CARDINAL[words]
        start,_,tail=words.partition(' ')
        return HUNDREDS[start]+(CARDINAL[tail] if tail else 0)
    # В «до трёх тысяч» или «пять с половиной тысяч» множитель
    # не распознан. Только «тысяча» и «тысячу» допускают пропуск 1.
    if not m[1] and m[2].lower() not in ('тысяча','тысячу'): return m[0]
    if re.search(r'\b(?:миллион\w*|миллиард\w*|целых|с половиной|\d+) $',m.string[:m.start()],re.I):
        return m[0]
    thousands=chunk(m[1].lower()) if m[1] else 1
    amount=thousands*1000+(chunk(m[3].lower()) if m[3] else 0)
    return str(amount)+' '+m[4]


def values(s):
    if re.search('[«»"]',s): return s
    def dates(m):
        import datetime
        a,b,c,d=m.groups()
        day=int(a) if a.isdigit() else DAY[a.lower()]
        month=MONTHNO.get(b.lower()) or DAY[b.lower().split()[-1]]
        year=int(d) if d else 2000+YEARS[c.lower()]
        try: return datetime.date(year,month,day).strftime('%d.%m.%Y')
        except ValueError: return m[0]
    def number(w):
        first,_,tail=w.lower().partition(' ')
        if first in HUNDREDS and tail in NUMERIC: return str(HUNDREDS[first]+NUMERIC[tail])
        return str(NUMERIC.get(w.lower(),w)).replace('.',',')
    def size(m):
        if MORE.search(m.string[:m.start()]): return m[0]
        return f'{number(m[1])} × {number(m[2])} {LENGTH[m[3].lower()]}'
    def fraction(m):
        if MORE.search(m.string[:m.start()]) or re.search(r'\bоколо $',m.string[:m.start()],re.I): return m[0]
        return FRACTIONS[m[1].lower()]+' '+PARTS[m[2].lower()]
    def code(m):
        # Опциональное определение перед кодом не должно поглотить ноль.
        prefix,digits=m.groups()
        if prefix.lower().endswith(' ноль'):
            prefix=prefix[:-5]
            digits='ноль '+digits
        return prefix+' '+''.join(DIGITS[w] for w in digits.lower().split())
    s=re.sub(r'\b(двум|трём|трем|четырём|четырем) с половиной (килограммам|метрам|литрам|граммам)\b',
             lambda m:str({'двум':2,'трём':3,'трем':3,'четырём':4,'четырем':4}[m[1].lower()])+',5 '+PARTS[m[2].lower()],s,flags=re.I)
    # При цифровой записи часа словарь периодов работает так же,
    # как для «в восемь утра». Не трогаем уже полное время 08:15.
    s=re.sub(r'\b([Вв] |[Кк] )(\d{1,2}) (?:час(?:а|ов)? )?(утра|дня|вечера|ночи)\b',
             lambda m:m[1]+f'{int(m[2])%12+(12 if m[3] in ("дня","вечера") else 0):02}:00'
             if 1<=int(m[2])<=12 and not (int(m[2])==12 and m[3] in ('утра','вечера')) else m[0],s)
    # Единицы разрешают преобразовать величину. Отдельную цифру
    # в номере кадра или неопределённый срок оставляем как есть.
    s=re.sub(r'\b(\d+) на (\d+) пиксел(?:я|ей|ь)\b',r'\1 × \2 пикселей',s,flags=re.I)
    s=re.sub(r'\b('+choices(FRACTIONS)+r') секунд(?:ы|у)?\b',
             lambda m:FRACTIONS[m[1].lower()]+' с' if not MORE.search(m.string[:m.start()]) else m[0],s,flags=re.I)
    # Целая единица и творительный падеж сотен. Не заменяем
    # «один» отдельно внутри составного числительного.
    s=re.sub(r'\bодин (миллиметр|сантиметр|метр|километр)\b',
             lambda m:'1 '+LENGTH[m[1].lower()] if not MORE.search(s[:m.start()]) and not re.search(r'\b(?:'+choices(NUMERIC)+r'|'+choices(HUNDREDS)+r') $',s[:m.start()],re.I) else m[0],s,flags=re.I)
    instrumental=dict(zip('ста двумястами тремястами четырьмястами пятьюстами шестьюстами семьюстами восемьюстами девятьюстами'.split(), range(100,1000,100)))
    s=re.sub(r'\b('+choices(instrumental)+r') (граммами|миллилитрами|килограммами|метрами|литрами)\b',
             lambda m:str(instrumental[m[1]])+' '+{'граммами':'г','миллилитрами':'мл','килограммами':'кг','метрами':'м','литрами':'л'}[m[2]]
             if not MORE.search(s[:m.start()]) else m[0],s)
    power={'вольт':'В','вольта':'В','ватт':'Вт','ватта':'Вт','ампер':'А','ампера':'А','амперу':'А'}
    digits={**OBLIQUE,**NUMERIC}
    s=re.sub(r'\b('+choices(digits)+r') ('+choices(power)+r')\b',
             lambda m:str(digits[m[1].lower()])+' '+power[m[2].lower()] if not MORE.search(m.string[:m.start()]) else m[0],s,flags=re.I)
    s=re.sub(r'\b(меньше|больше|около|дольше) ('+choices(OBLIQUE)+r') минут\b',
             lambda m:m[1]+' '+str(OBLIQUE[m[2].lower()])+' мин',s,flags=re.I)
    # Размер тиража и возраст в годах имеют явную единицу или
    # название. «Семь лет» как часть календарного года не меняем.
    s=re.sub(r'\b([Тт]ираж[ :]*) ('+choices(NUMERIC)+r')(?=[,;.!?]|$)',
             lambda m:m[1]+' '+str(NUMERIC[m[2]]),s)
    s=re.sub(r'\b([Вв]озраст[^.,;!?]*? (?:от|до)) ('+choices(GEN_NUM)+r') (лет|года)\b',
             lambda m:m[1]+' '+str(GEN_NUM[m[2]])+' '+m[3],s)
    s=PRICE.sub(money,s)
    s=SPACED_DATE.sub(spaced,s)
    # Распознаватель склоняет часы после «к», «до», «после».
    # Используем время суток только в сочетании с предлогом времени.
    s=re.sub(r'\b(к|до|после) ('+choices(GENHOURS)+r') (утра|вечера|дня|ночи)\b',
             lambda m:m[1]+' '+str(GENHOURS[m[2].lower()]%12+(12 if m[3].lower() in ('дня','вечера') else 0)).zfill(2)+':00'
             if 1<=GENHOURS[m[2].lower()]<=12 else m[0],s,flags=re.I)
    cardinal='сто двести триста четыреста пятьсот шестьсот семьсот восемьсот девятьсот'.split()
    oblique='ста двухсот трёхсот четырёхсот пятисот шестисот семисот восьмисот девятисот'.split()
    hundreds={w:n*100 for words in (cardinal,oblique) for n,w in enumerate(words,1)}
    measures_ru={**LENGTH,'граммов':'г','килограммов':'кг','литров':'л','миллилитров':'мл','тонн':'т'}
    s=re.sub(r'\b('+choices(hundreds)+r') ('+choices(measures_ru)+r')\b',
             lambda m:str(hundreds[m[1].lower()])+' '+measures_ru[m[2].lower()] if not MORE.search(s[:m.start()]) else m[0],s,flags=re.I)
    # Составное число перед единицей распознаём целиком. Иначе
    # завершающее «двадцати граммов» превратится в «ста 20 г».
    tail={k:v for k,v in {**NUMERIC,**OBLIQUE}.items() if isinstance(v,int) and 0<v<100}
    s=re.sub(r'\b('+choices(hundreds)+r') ('+choices(tail)+r') ('+choices(measures_ru)+r')\b',
             lambda m:str(hundreds[m[1].lower()]+tail[m[2].lower()])+' '+measures_ru[m[3].lower()]
             if not MORE.search(s[:m.start()]) else m[0],s,flags=re.I)
    s=re.sub(r'\b([Вв]) час (дня|ночи)\b',lambda m:m[1]+(' 13:00' if m[2]=='дня' else ' 01:00'),s)
    s=PARTDAY.sub(period,s)
    s=re.sub(r'\b(не позже|не раньше|после|до|к) ('+choices(GENHOURS)+r') ('+choices(k for k,v in GEN_NUM.items() if isinstance(v,int) and 10<=v<60)+r')\b(?! (?:минут|метр|секунд|час|килограмм|грамм|тысяч|миллион))',
             lambda m:f'{m[1]} {GENHOURS[m[2].lower()]:02}:{GEN_NUM[m[3].lower()]:02}',s,flags=re.I)
    s=CLOCKZERO.sub(lambda m:f'{m[1]} {CLOCK_HOURS[m[2].lower()]:02}:0{GENMIN[m[3].lower()]}',s)
    # Различаем «5 десятых» и «5» в следующем поле
    # по обязательной единице измерения в конце оборота.
    s=re.sub(r'\b(\d+) цел(?:ая|ых|ую|ой) (\d) десят(?:ая|ых|ую|ой) ('+choices(PARTS)+r')\b',
             lambda m:m[1]+','+m[2]+' '+PARTS[m[3].lower()],s,flags=re.I)
    s=re.sub(r'\b('+choices(NUMERIC)+r') миллилитр(?:а|ов)?\b',
             lambda m:str(NUMERIC[m[1].lower()])+' мл' if not MORE.search(s[:m.start()]) else m[0],s,flags=re.I)
    s=MILLI.sub(lambda m:str(GEN_NUM[m[1].lower()])+' мл' if not MORE.search(s[:m.start()]) else m[0],s)
    s=THREE.sub(lambda m:' × '.join(number(w) for w in m.groups()[:3])+' '+LENGTH[m[4].lower()]
                if not MORE.search(s[:m.start()]) else m[0],s)
    s=re.sub(r'\b(код(?: [а-яё-]+)?|номер(?: [а-яё-]+)?)\s*[:,—–-]\s*(ноль(?: '+choices(DIGITS)+r')+)\b',
             lambda m:m[0][:m.start(2)-m.start()]+''.join(DIGITS[w] for w in m[2].lower().split()),s,flags=re.I)
    # В коде возможны и отдельные цифры, и продиктованные парами:
    # «ноль ноль двадцать три». Учитываем двузначный хвост до
    # короткого правила для цифровой последовательности.
    s=re.sub(r'\b(код(?:ом|а|у|е)?(?: (?!ноль\b)[а-яё-]+)?|номер(?:ом|а|у|е)?(?: (?!ноль\b)[а-яё-]+)?) ((?:ноль )+)('+CODE_PAIR+r')\b',
             lambda m:m[1]+' '+'0'*m[2].count(' ')+str(NUM[m[3].lower()]),s,flags=re.I)
    s=CODES.sub(code,s)
    s=DATE.sub(dates,s)
    # При повторном предлоге час следует уже за датой. Внутри
    # величин или кода такое сочетание чисел временем не считаем.
    s=re.sub(r'(\b\d\d\.\d\d\.\d{4},? на )('+choices(HOURS)+r') ('+choices(SPOKEN_MINUTES)+r')(?=[.,;!?]|$)',
             lambda m:f'{m[1]}{HOURS[m[2]]:02}:{SPOKEN_MINUTES[m[3]]:02}',s)
    s=re.sub(r'\bноль (?=0\d\.\d\d\.\d{4}\b)','',s,flags=re.I)
    # «Два и восемь десятых» содержит целую и дробную часть.
    # Для двух отдельных мер единица стояла бы после каждой.
    s=re.sub(r'\b(\d+|'+choices(WHOLE)+r') и ([0-9]|'+TENTHS+r') десят(?:ая|ых|ую|ой) ('+choices(PARTS)+r')\b',
             lambda m:str(WHOLE.get(m[1].lower(),m[1]))+','+str(WHOLE.get(m[2].lower(),m[2]))+' '+PARTS[m[3].lower()],s,flags=re.I)
    # Начальный ноль дня уже входит в отформатированную дату.
    # Ноль, продиктованный в составе кода, убирать нельзя.
    s=re.sub(r'(?i)(^|(?:дата|число|от|с|до|на|за|по) )ноль (?=0[1-9]\.\d{2}\.\d{4}\b)',r'\1',s)
    # Перед двумя линейными размерами «метр» без числа означает
    # ровно один. Не затрагиваем падежные формы в остальной фразе.
    s=re.sub(r'\bметр на ('+SIDE+r') метр(?:а|ов)?\b',lambda m:'1 × '+number(m[1])+' м'
             if not re.search(r'\b(?:'+choices(NUMERIC)+r'|\d+) $',m.string[:m.start()]) else m[0],s)
    s=SIZE.sub(size,s)
    s=re.sub(r'\b(?:н[оу]л[ья]|нулю) целых ('+choices(GENMIN)+r') десятых ('+choices(PARTS)+r')\b',
             lambda m:'0,'+str(GENMIN[m[1].lower()])+' '+PARTS[m[2].lower()],s,flags=re.I)
    s=re.sub(r'\b(\d+) цел(?:ая|ых|ую|ой) ('+TENTHS+r') десят(?:ая|ых|ую|ой) ('+choices(PARTS)+r')\b',
             lambda m:m[1]+','+str(WHOLE[m[2].lower()])+' '+PARTS[m[3].lower()],s,flags=re.I)
    s=MIXED.sub(lambda m:f'{WHOLE[m[1].lower()]},{WHOLE[m[2].lower()]} '+PARTS[m[3].lower()] if not MORE.search(m.string[:m.start()]) else m[0],s)
    # После разбора десятых вторая сторона прямоугольника уже
    # содержит запятую. Обрабатываем пару до обычных мер длины.
    s=re.sub(r'\b('+SIDE+r') на (\d+,\d+) (мм|см|м|км)\b',
             lambda m:number(m[1])+' × '+m[2]+' '+m[3] if not MORE.search(m.string[:m.start()]) else m[0],s,flags=re.I)
    s=FRAC.sub(fraction,s)
    s=MEASURE.sub(lambda m:str(OBLIQUE[m[1].lower()])+' '+OB_UNITS[m[2].lower()]
                  if not MORE.search(s[:m.start()]) and not (m[1].lower() in FRACTIONS and re.search(r'\bоколо $',s[:m.start()],re.I))
                  and not re.search(r'\b(?:половиной|целых) $',s[:m.start()],re.I) else m[0],s)
    s=re.sub(r'\bот полутора до (?=\w+ (?:килограмм|литр|метр|тонн))','от 1,5 до ',s,flags=re.I)
    return s


# Необозначенный целый час допускается только на позиции начала
# события рядом с другим временем. Количества внутри «выдать две
# коробки» не должны стать ещё одним событием.
SLOT=re.compile(r'\b(?:(в|к) )?(?:(\d\d?:[0-5]\d)|('+choices(HOURS)+
                r')(?: ('+choices(SPOKEN_MINUTES)+r'))?)\b',re.I)
EVENT=re.compile(r'^(?:[—–-]|(?:не )?(?:[а-яё-]+(?:ть|ться|ём|им|аем|ем|ить|ти|емся|имся)|сбор|сборка|разборка|переход|пересчёт|начало|конец|открытие|выезд|встреча|прогулка|экскурсия|выдача|заезд|планёрка|совещание|осмотр|презентация|консультация|погрузка|пересадка|посадка|регистрация|интервью|ужин|завтрак|отъезд|обед|показ|приём|старт|финиш|запуск|звонок|проверка|урок|репетиция|перерыв|подъём|подготовка|тренировка|пробежка|разминка|заминка|практика|переезд|выход|переговоры|просмотр|финал|доклад|лекция|занятие|приезд|поездка|дорога|проверяем|ужинаем|завтракаем|вылет|прилёт|инструктаж|прогон|построение|примерка|возвращение|отдых|сон|перекус|доставка|вручение|награждение|подведение|подписание|высадка|выселение|заселение|отправление|отправка|прибытие|сдача|разъезд|перенос|сдача|дегустация|маршрут)\b)',re.I)
CHUNK=re.compile(r'^(?:\d|(?:%|кг|см|м|мм|штук|рублей|человек|минуты?|часов|дней)\b)')


def schedule(s):
    # В «в половине третьего дня» за словом «третьего» стоит
    # порядковое, минутная часть относится к предыдущему часу.
    # Время суток читаем целиком до проверки первого слота.
    def half_hour(m):
        h=HALF[m[1].lower()]
        if m[2]:
            h=h%12+(12 if m[2].lower() in ('вечера','дня') else 0)
        else:
            # «Половина седьмого» неоднозначна. В рамках одного
            # расписания после явного дневного времени выбираем
            # ближайшую следующую отметку, только если она ещё
            # сегодня. Упоминание утра или следующего дня важнее.
            previous=list(re.finditer(r'\b(1[2-9]|2[0-3]):([0-5]\d)\b',m.string[:m.start()]))
            if previous and h<12:
                last=previous[-1]
                if ((h+12,30)>(int(last[1]),int(last[2])) and
                        not re.search(r'\b(?:завтра|утром|на следующий|следующ\w*|наутро|ночью|вчера|послезавтра|день|через)\b',m.string[last.end():],re.I)):
                    h+=12
        return f'в {h:02}:30'
    # «В десять без пяти» – на пять минут раньше десяти.
    # Обрабатывается в расписании, где уже есть соседнее событие.
    before={k:v for k,v in OBLIQUE.items() if isinstance(v,int) and 0<v<=30}
    s=re.sub(r'\b([Вв] )?('+choices(HOURS)+r') без ('+choices(before)+r')(?: минут)?\b',
             lambda m:(m[1] or '')+f'{(HOURS[m[2].lower()]-1)%24:02}:{60-before[m[3].lower()]:02}',s)
    s=re.sub(r'\bв половине ('+choices(HALF)+r')(?: (утра|ночи|дня|вечера))?\b',half_hour,s,flags=re.I)
    if re.match(r'^(?:в |к )?\d\d?(?: |:)[0-5]\d\b',s,re.I) and len(BARE.findall(s))+len(re.findall(r'\b\d\d?:\d\d\b',s))>=2:
        s=BARE.sub(lambda m:f'{int(m[1]):02}:{m[2]}',s)
    if not re.match(r'(?:(?:в|к) )?(?:\d\d?:\d\d|полдень\b|'+choices(HOURS)+r'\b)',s,re.I): return
    s=re.sub(r'\b(в )?('+choices(HOURS)+r') (?:час|часа|часов)\b(?! (?:утра|вечера|дня|ночи))',
             lambda m:(m[1] or '')+f'{HOURS[m[2].lower()]:02}:00' if m[1] or m.start()==0 or re.search(r'[.,;] $',s[:m.start()]) else m[0],s,flags=re.I)
    # Перед нормализацией количеств, пока час ещё словесный.
    s=re.sub(r'\b('+choices(HOURS)+r') ровно\b',lambda m:f'{HOURS[m[1].lower()]:02}:00',s,flags=re.I)
    # Нормализуем полную пару до общего распознавания количеств:
    # в начале предложения распознаватель возвращает заглавную букву.
    # Иначе «Шестнадцать ноль пять» может распасться на 16 и 00:05.
    s=re.sub(r'\b('+choices(HOURS)+r') ноль ('+choices(DIGITS)+r')\b',
             lambda m:f'{HOURS[m[1].lower()]:02}:0{DIGITS[m[2].lower()]}',s,flags=re.I)
    # В речи пропускают начальный ноль минут. Считать «в семь
    # пять» часами можно только перед действием и в окружении
    # других отметок, не в выражении «в семь пять человек».
    if re.search(r'\b\d\d?:[0-5]\d\b',s) or re.match(r'(?:в |к )?'+choices(HOURS)+r' '+choices(SPOKEN_MINUTES)+r' ',s,re.I):
        s=re.sub(r'\b([Вв] )?('+choices(HOURS)+r') ('+choices(DIGITS)+r') (?!(?:'+choices(NUMERIC)+r')\b)(?=(?:не )?\w+(?:ть|ться|ем|им|ём|емся|имся)\b)',
                 lambda m:(m[1] or '')+f'{HOURS[m[2].lower()]:02}:0{DIGITS[m[3].lower()]} ',s)
    s=quantities(measures(repair(s)))
    s=re.sub(r'\bв полдень\b','в 12:00',s,flags=re.I)
    s=re.sub(r'\b('+choices(HOURS)+r') ровно\b',lambda m:f'{HOURS[m[1].lower()]:02}:00',s,flags=re.I)
    if re.search(r'\b(или|либо|между|вместо|не раньше|не позже|от|до) (?:в )?(?:\d\d?:|'+choices(HOURS)+r'\b)',s,re.I): return
    # Вводный союз на границе двух предложений не относится
    # к предыдущему слоту и не должен подавлять вторую отметку.
    s=re.sub(r'(?<=[.;]) И (?=в (?:\d\d?:|'+choices(HOURS)+r'\b))',' ',s)
    spans=[]
    for m in SLOT.finditer(s):
        pre,stamp,h,mm=m.groups()
        tail=s[m.end():].lstrip()
        if tail.startswith((',',':',';')) and pre: tail=tail[1:].lstrip()
        if not tail or CHUNK.match(tail): continue
        if not stamp and not mm and not EVENT.match(tail) and not (pre and spans and re.match(r'\w+ не \w+(?:ём|ем|им|ть)\b',tail)): continue
        if len(spans)==1 and not stamp and not pre and not mm and not EVENT.match(s[spans[-1][1]:m.start()].strip(' ,;.')): continue
        if not stamp: stamp=f'{HOURS[h.lower()]:02}:{SPOKEN_MINUTES[mm.lower()] if mm else 0:02}'
        spans.append((m.start(),m.end(),('К ' if pre and pre.lower()=='к' else '')+stamp))
    if len(spans)<2 or spans[0][0]: return
    out=''
    for i,(a,b,stamp) in enumerate(spans):
        end=spans[i+1][0] if i+1<len(spans) else len(s)
        desc=s[b:end].strip(' ,.;:—–-')
        if i+1<len(spans): desc=re.sub(r'(?:,? и|, а)$','',desc)
        if not desc or re.search(r'\b(?:до|после|в|или|по|от|между|через|на|к)$',desc,re.I): return
        out+=stamp+' '+desc+', '
    result=events(out[:-2])
    if result and '\n' in result: return punctuation(re.sub(r'(?<!только)(?<!даже)(?<=\w) если\b',', если',result))
