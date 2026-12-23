"""Редактура разговорных конструкций перед общей разметкой текста.

На входе всегда исходная строка. Правила используют явные опоры в речи,
а при недостатке контекста оставляют решение прежнему редактору.
"""
import re

from numbers_ru import HOURS, choices
from spoken_values import values
from structure import ACTION, SUM, cap, sentence


# Телефон, уже распознанный с плюсом, не разрезаем на поля по пробелам.
# Для адреса преобразуем только названия знаков. По звуку нельзя отличить
# написание фамилии в латинице от произвольного логина с тем же чтением.
PHONE = r"\+\d(?:[ ()-]*\d){6,14}"
CONTACT = re.compile(
    r"(?:(?P<label>(?:мой |наш )?(?:номер телефона|телефон|мобильный))[: —–-]+"
    r"(?P<phone>" + PHONE + r")[.,;]? +)?"
    r"(?P<mail>(?:моя |наша )?(?:электронная )?почта|e-mail|email)[: —-]+"
    r"(?P<login>[\w+-]+(?:[.]|\s+точка\s+)[\w-]+|[\w+-]+) +собака +"
    r"(?P<domain>[\w-]+(?: +точка +[\w-]+)*?) +точка +(?P<zone>[a-z]{2,}|ру|рф|ком|нет|орг)[.!]?", re.I)


def contacts(text):
    # GigaAM иногда выделяет «+» пробелом. Убираем его только перед
    # телефонным номером внутри контактной строки, не в «2 + 7000000».
    compact = re.sub(r"(?<!\d)\+ +(?=\d)", "+", text)
    match = CONTACT.fullmatch(compact)
    if not match:
        # В произвольном сообщении с номером предпочтительнее дословный
        # результат, чем потеря + или части номера при повторной разметке.
        return text if re.search(PHONE, compact) else None
    zone = match['zone'].lower()
    suffix = {'ру': 'ru', 'ком': 'com', 'нет': 'net', 'орг': 'org'}.get(zone, zone)
    login = re.sub(' +точка +', '.', match['login'], flags=re.I)
    domain = re.sub(' +точка +', '.', match['domain'].lower())
    rows = []
    if match['phone']:
        rows.append(cap(match['label']) + ': ' + match['phone'])
    rows.append(cap(match['mail']) + ': ' + login + '@' + domain + '.' + suffix)
    return '\n'.join(rows)


# Сигналом отмены служит целая конструкция «в X, нет, не в X, а в Y».
# Разные значения до и после "не" не считаем повтором. Будущее событие
# и его место не должны превратиться в придуманные «Вопрос / Ответ».
HOUR = r"(?:[01]?\d|2[0-3])(?::[0-5]\d)?|(?:" + choices(HOURS) + r")"
CLOCK = re.compile(
    rf"\bв +(?P<first>{HOUR})\b[.,; —–-]+нет[.,; —–-]+не +в +(?P<retract>{HOUR})\b"
    rf"[.,; ]+а +(?P<last>в +(?:{HOUR})\b)", re.I)
STATION = re.compile(
    r"\b(?P<prep>возле|около|у|на) +(?:метро|станции(?: метро)?) +[А-ЯЁ][а-яё-]+"
    r"[, ]+(?:точнее|вернее)[, ]+(?P<place>(?P=prep) +(?:(?:метро|станции) +)?[А-ЯЁ][а-яё-]+)\b")


def corrected_time(text):
    if not CLOCK.search(text):
        return None

    def hour(value):
        return str(HOURS.get(value.lower(), value)).removesuffix(':00').lstrip('0')

    def correct(m):
        if hour(m['first']) != hour(m['retract']):
            return m[0]
        return cap(m['last']) if m[0][0].isupper() else m['last']

    revised = CLOCK.sub(correct, text)
    if revised == text:
        return None
    revised = STATION.sub(r"\g<place>", revised)
    revised = re.sub(r"\b((?:возле|у|около|на) метро)[, ]+\1\b", r"\1", revised, flags=re.I)
    return sentence(values(revised))


# Две рублёвые суммы могут быть разными статьями расходов. Заменяем
# только явную поправку внутри одного названного денежного поля. Сохраняем
# десятичную часть, единицу и следующую фразу об условиях оплаты.
PRICE = r"\d+(?:[ \u00a0\u202f]\d{3})*(?:[,.]\d+)? *(?:рубл(?:ь|я|ей)\b|₽)"
MONEY = re.compile(
    r"(?P<field>\b(?:составляет|стоимость|цена|стоит|сумма|итого|к оплате|бюджет|взнос)"
    r"(?: +(?:участия|проекта|заказа|билета))?[: —–-]+)" + PRICE +
    r"[.,; —–-]+(?:нет|точнее|вернее)[.,; —–-]+(?P<amount>" + PRICE + r")", re.I)


def group_price(text):
    # Группируем только целые рубли, не годы, коды или цифры после запятой.
    return re.sub(r"(?<![\d.,])\d{4,}(?= *(?:рубл|₽))",
                  lambda m: re.sub(r"(?<=\d)(?=(?:\d{3})+$)", " ", m[0]), text, flags=re.I)


def corrected_price(text):
    if not re.search(r"\b(?:нет|точнее|вернее)\b", text, re.I) or not re.search(r"рубл|₽", text, re.I):
        return None
    normalized = values(text)
    def confirmed(m):
        # «15 000 рублей нет, 15 500 рублей есть» описывает наличие,
        # не самоисправление. Не сворачиваем такое противопоставление.
        if re.match(r"(?i) +(?:есть|были|остались|нет)\b", normalized[m.end():]):
            return m[0]
        return m['field'] + m['amount']

    corrected = MONEY.sub(confirmed, normalized)
    if corrected == normalized:
        return None
    return re.sub(r"(" + PRICE + r")[, ]+(предоплата|аванс|доплата|остаток)\b",
                  lambda m: m[1] + '. ' + cap(m[2]), corrected, flags=re.I)


# В списке покупок разделяем короткие группы товаров, сохраняя количество
# и зависимые слова. «Хлеб с сыром и ветчиной» не режем внутри дополнения.
SHOP = re.compile(
    r"^(?:так[, ]+)?(?P<lead>(?:(?:мне |нам )?(?:надо|нужно|необходимо|не забудь) +"
    r"(?:[^.,;:!?]+? +)?(?:в +магазин[., ]+|в +супермаркет[., ]+)?)?купить)[: ]+"
    r"(?P<goods>[^.?!]+)(?:[.!?] *(?P<after>.*))?$", re.I)


def groceries(text):
    m = SHOP.fullmatch(text)
    if not m or m['goods'].count(',') < 2:
        return None
    items = re.split(r",\s*(?:(?:а |и )?ещ[её] +|и +)?", m['goods'], flags=re.I)
    if any(not part or re.search(r"\b(?:если|когда|чтобы|котор\w*|либо|или|потом|потому|но|кроме|а)\b", part, re.I)
           or re.match(r"(?:не +)?" + ACTION + r"\b", part, re.I) for part in items):
        return None
    if not re.search(r"\b(?:с|со|для|в|на|из|по|без|под|к|от|между)\b", items[-1], re.I):
        last = re.split(r" +и +(?:ещ[её] +)?", items[-1], flags=re.I)
        if len(last) == 2 and not re.match(ACTION + r"\b", last[1], re.I):
            items[-1:] = last
    title = re.sub(r"[,.] +купить$", " и купить", m['lead'], flags=re.I)
    result = cap(title) + ':\n' + '\n'.join('☐ ' + cap(item.strip()) for item in items)
    if m['after']:
        result += '\n\n' + sentence(m['after'])
    return result


def disfluencies(text):
    # Снимаем повтор инфинитива и перезапуск местоимения вокруг вводного
    # оборота. Не объединяем «очень, очень», «да, да», «не» или числа.
    cleaned = re.sub(r"\b(" + ACTION + r")\b[, ]+\1\b", r"\1", text, flags=re.I)
    cleaned = re.sub(r"\b(я|мы|мне|нам|ты|вы|ему|ей|они|им)[, ]+(?:в общем|ну|как бы)[, ]+\1\b",
                     r"\1", cleaned, flags=re.I)
    if cleaned == text:
        return None
    cleaned = re.sub(r"\b(я|мы) вот (думаю|думаем|считаю|считаем)\b", r"\1 \2", cleaned, flags=re.I)
    cleaned = re.sub(r"\b(слушай(?:те)?|потому что|что|так как),? +ну[, ]+", r"\1 ", cleaned, flags=re.I)
    cleaned = re.sub(r"^(Слушай(?:те)?) +", r"\1, ", cleaned)
    return sentence(cleaned)


# Убираем отозванное предложение только при повторном названии той же
# функции после «хотя нет». Похожая просьба о другой функции остаётся.
POSTPONE = re.compile(
    r"^(?:и +)?(?:ещ[её] +)?(?:я (?:бы )?хотел[а]?,? чтобы мы добавили|давай добавим) +"
    r"(?:возможность +)?(?P<what>[^.?!,;]+)[., ]+хотя нет[, ]+"
    r"(?P<decision>давай +(?P<object>[^.?!,;]+?) +(?:пока +)?отложим)\b", re.I)
ORDINAL = re.compile(r"(?:^|(?<=[.!?;,:]) +)(во-первых|во-вторых|в-третьих|в-четв[её]ртых|в-пятых)[, :]+", re.I)


def discussion(text):
    marks = list(ORDINAL.finditer(text))
    expected = ["во-первых", "во-вторых", "в-третьих", "в-четвертых", "в-пятых"]
    if len(marks) < 2 or [m[1].lower().replace("ё", "е") for m in marks] != expected[:len(marks)]:
        return None
    # Не перестраиваем короткое «во-первых ...» в середине произвольной
    # фразы. Перечень начинается после точки, двоеточия или с начала текста.
    intro = text[:marks[0].start()]
    if intro and not intro.endswith(('.', ':', '!', '?')):
        return None
    result = []
    if intro:
        intro = re.sub(r", +короче, +", ", ", intro)
        intro = re.sub(r"(?i)\bполучается +(?=по [^.,]+ есть )", "", intro)
        intro = re.sub(r"\. +(?=Слушай(?:те)?,)", ".\n\n", intro)
        result.append(intro.rstrip('.:') + ('' if intro.endswith(('!', '?')) else ':'))
    parts = [text[m.end():(marks[i+1].start() if i+1<len(marks) else len(text))].strip(" ,;")
             for i,m in enumerate(marks)]
    # После второго и следующих тезисов точка может открывать
    # пояснение к этому же пункту. Выносим только явный итог, отдельную
    # просьбу или продолжение после продиктованной команды.
    boundary = (r"(?<=[.!?]) +(?:(?:конец списка|новый абзац)[,.!]? +|"
                r"(?=(?:и +)?(?:" + SUM + r"|остальное\b|ещ[её] я (?:бы )?хотел[а]?\b|давай\b)))")
    tail = re.split(boundary, parts[-1], maxsplit=1, flags=re.I)
    parts[-1] = tail[0]
    if any(not x for x in parts):
        return None
    result.append('\n'.join(f"{n}. {sentence(part)}" for n,part in enumerate(parts, 1)))
    if len(tail) == 2:
        def decision(m):
            first, *rest = m["what"].lower().split()
            other, *details = m["object"].lower().split()
            if rest == details and first in {other, other+'а', other+'я'}:
                return cap(m["decision"])
            return m[0]
        result.append(POSTPONE.sub(decision, tail[1]))
    return '\n\n'.join(result)
