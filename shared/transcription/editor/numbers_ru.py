"""Локальная нормализация явных количеств. Фразы без единицы остаются словами."""
import re

SMALL = ("ноль один два три четыре пять шесть семь восемь девять десять одиннадцать "
         "двенадцать тринадцать четырнадцать пятнадцать шестнадцать семнадцать "
         "восемнадцать девятнадцать").split()
TENS = "ноль десять двадцать тридцать сорок пятьдесят шестьдесят семьдесят восемьдесят девяносто".split()
DIGITS = dict(zip(SMALL[:10], '0123456789'))
UNITS = {'кг':'килограммов', 'см':'сантиметров', 'км':'километров', 'л':'литров',
         'минут':'минут', 'рублей':'рублей', 'процентов':'процентов'}
SHORT = {v:k for k,v in UNITS.items()}
SHORT.update({'процентов':'%', 'процента':'%', 'процент':'%', 'килограмма':'кг', 'литра':'л', 'метра':'м',
              'метров':'м', 'сантиметра':'см', 'километра':'км'})
MONTHS = 'января февраля марта апреля мая июня июля августа сентября октября ноября декабря'.split()
DAYS = ('первого второго третьего четвёртого пятого шестого седьмого восьмого девятого десятого '
        'одиннадцатого двенадцатого тринадцатого четырнадцатого пятнадцатого шестнадцатого '
        'семнадцатого восемнадцатого девятнадцатого двадцатого').split()
DAYNUM = {s:i+1 for i,s in enumerate(DAYS)}
DAYNUM.update({'двадцать '+s:i+21 for i,s in enumerate(DAYS[:9])})
DAYNUM.update({'тридцатого':30,'тридцать первого':31})


def words(n):
    if n < 20:
        return SMALL[n]
    return (TENS[n//10] + (' '+SMALL[n%10] if n%10 else ''))


def choices(items):
    # Сначала длинные названия. Иначе «тридцать пять» распалось бы на два числа.
    return '(?:'+'|'.join(sorted(map(re.escape,items),key=len,reverse=True))+')'


NUM = {words(i):i for i in range(100)}
NUM.update({'полтора':'1,5', 'полторы':'1,5', 'два с половиной':'2,5', 'три с половиной':'3,5'})
CODE = re.compile(r'\b(код(?: скидки| кладовой)?|номер ячейки|индекс)\s*:?\s+('
                  +choices(DIGITS)+r'(?:\s+'+choices(DIGITS)+r'){1,7})\b',re.I)
QUANTITY = re.compile(r'\b('+choices(NUM)+r'|\d+(?:,\d+)?)\s+('+choices(SHORT)+r')\b',re.I)
DATE = re.compile(r'\b('+choices(DAYNUM)+r')\s+('+choices(MONTHS)+r')\b',re.I)
# Не достраиваем «в три» до 15:00. Поддерживается явно произнесённая
# пара часов и минут. Только после «в», чтобы не менять обычные количества.
HOURS = {words(i):i for i in range(24)}
MINUTES = {words(i):i for i in range(10,60)}
MINUTES['ноль ноль']=0
CLOCK = re.compile(r'\b(в)\s+('+choices(HOURS)+r')\s+('+choices(MINUTES)+r')\b(?!\s+'+
                   choices(SHORT)+r'\b)',re.I)
# Если распознан только хвост составного числа, оставляем его целиком.
# Так «сто двадцать сантиметров» не станет «сто 20 см».
COMPOUND = re.compile(r'\b(?:сто|двести|триста|четыреста|пятьсот|шестьсот|семьсот|восемьсот|девятьсот|тысяч[аи]?|миллион(?:а|ов)?)\s+$',re.I)


def normalize(text):
    def measure(m):
        if COMPOUND.search(m.string[:m.start()]):
            return m[0]
        count=m[1].lower()
        return f"{NUM.get(count,count)} {SHORT[m[2].lower()]}"

    text=CODE.sub(lambda m:m[1]+' '+''.join(DIGITS[w] for w in m[2].lower().split()),text)
    text=DATE.sub(lambda m:str(DAYNUM[m[1].lower()])+' '+m[2].lower(),text)
    text=CLOCK.sub(lambda m:f'{m[1]} {HOURS[m[2].lower()]:02}:{MINUTES[m[3].lower()]:02}',text)
    return QUANTITY.sub(measure,text)
