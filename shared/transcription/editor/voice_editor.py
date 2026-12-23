"""Адаптер для границ фраз GigaAM. Модель и её правила остаются в задаче 26."""
import re

from formatter import ORDS
from hybrid import Editor as Base
from structure import ACTION, SUM, cap, sentence
from dictation_edits import (contacts, corrected_time, corrected_price, discussion, group_price,
                             disfluencies, groceries)

# Пауза перед очередным пунктом даёт то запятую, то точку. Корректируем
# только последовательные явные «Первое — … Второе — …». «На первое»,
# «первое место», цитаты и перескоки номеров оставляем редактору.
mark = re.compile(r"(?:^|[.?!:;,] +)(" + "|".join(ORDS).replace("ё", "[её]") + r") +[—–-] +", re.I)
command = re.compile(r"(?<=[.!?]) +(?:новый абзац|конец списка)[.!,]? +", re.I)


# У распознавателя «И всё это…» может быть одним предложением, а старый
# разбор считал началом абзаца лишь «всё это» и оставлял «И.» у пункта.
# Положение союза восстанавливаем по исходнику. В цитатах его не переносим.
summary = r"(?:и +)?(?:" + SUM + r"|вот и (?:весь|вся|все|всё)\b)"
numbered_line = re.compile(r"(?m)^(\d+)\. ")
addition = re.compile(r"(?i)(?:[.,;] +| +)(?:и +|а +)?ещ[её] (?:надо|нужно) купить +(?=\S)")
shopping = re.compile(r"(?i)\b(?:список покупок|покупки|что (?:надо |нужно )?купить)\b")


# После явного названия списка и первого пункта человек может перейти
# от счёта к «дальше» и «ещё». В обычном рассказе эти слова неоднозначны,
# поэтому не используем их как команды без такого начала.
# «Первое» после паузы может быть распознано как «первый».
# Разбираем оба рода только под заголовком и при последовательном счёте.
masculine = "первый второй третий четвёртый пятый шестой седьмой восьмой девятый десятый".split()
ordinal_index = {form: i for forms in (ORDS, masculine) for i, form in enumerate(forms)}
start_list = re.compile(
    r"^(?:(привет|здравствуйте)[.!?,] +)?"
    r"((?:список(?: +(?:покупок|задач|дел|вещей|продуктов))?|покупки|задачи|планы)\b"
    r"(?: +(?:на|для|к|в) +[^.!?:;,\n]+?)?)[.:,;]? +"
    r"(?:первое|первый)(?:\s*[—–:-]\s*(?=\S)| +(?=" + ACTION + r"\b))", re.I)
change_item = re.compile(
    r"([.,;] +)(?:(?:а|и) +)?"
    r"(?P<next>дальше|далее|затем|следом|потом|ещ[её]|"
    + "|".join(ordinal_index).replace("ё", "[её]") + r")\b(?:\s*[—–:,]\s*| +)(?=\S)", re.I)
end_list = re.compile(r"(?<=[.!?]) +(?=" + summary + r")|(?<=[.!?]) +(?:конец списка|новый абзац)[.!,]? +", re.I)

def mixed_list(raw):
    heading = start_list.match(raw)
    if not heading or re.search('[«»“”"]', raw):
        return None
    # Итог и всё, что следует за ним, больше не участвуют в поиске
    # пунктов. Иначе «И всё это… Ещё…» захватит начало следующей мысли.
    body, *tail = end_list.split(raw[heading.end():], maxsplit=1)
    # В задачах «ещё надо + действие» вводит самостоятельное дело
    # даже без запятой. «Ещё не готов» и «нужно к нему» остаются
    # пояснениями. Для списка товаров действует отдельный разбор ниже.
    if re.search(r"(?i)\b(?:задач[аи]?|дел|планы)\b", heading[2]):
        body = re.sub(r"(?i)(?:[.,;] +| +)(?:и +|а +)?ещ[её] (?:нужно|надо) +(?=" + ACTION + r"\b)",
                      ", далее ", body)
    items = []
    pos = 0
    mixed = "первый" in heading[0].lower().split()
    for m in change_item.finditer(body):
        word = m['next'].lower().replace("четверт", "четвёрт")
        rest = body[m.end():]
        if word in ordinal_index:
            if ordinal_index[word] != len(items) + 1:
                return None
        else:
            # Сохраняем уточнения «ещё не собран», «ещё вчера», «к нему»,
            # а также предложения о месте или направлении.
            if re.match(r"(?i)(?:не|нет|только|пока|раз|вчера|сегодня|завтра|лучше|хуже|"
                        r"нужн\w*|надо|можно|осталось|он[аи]?|его|её|я|мы|это|к|на|по|в|до|для|с|от)\b", rest):
                continue
            mixed = True
        item = body[pos:m.start()].strip()
        if not item:
            return None
        items.append(item)
        pos = m.end()
    if not mixed or not items or not body[pos:].strip():
        return None
    items.append(body[pos:])
    hello = cap(heading[1]) + "!\n\n" if heading[1] else ""
    result = hello + cap(heading[2]) + ":\n" + "\n".join(
        f"{i}. {sentence(item)}" for i, item in enumerate(items, 1))
    if tail:
        result += "\n\n" + sentence(tail[0])
    return result

def finish_list(raw, result):
    lines = list(numbered_line.finditer(result))
    if len(lines) < 2 or re.search('[«»“”"]', raw):
        return result
    last = lines[-1]
    header = result[:lines[0].start()]
    before = result[:last.end()]
    tail = result[last.end():]
    if re.search(r"(?i)[.!?] +и +(?=" + SUM + ")", raw):
        tail = re.sub(r"(?<=[.!?]) +И[.]?\n\n(?=" + SUM + ")([А-ЯЁ])",
                      lambda m: "\n\nИ " + m[1].lower(), tail, count=1, flags=re.I)
    tail = re.sub(r"(?<=[.!?]) +(?=" + summary + ")", "\n\n", tail, count=1, flags=re.I)
    if not shopping.search(header):
        return before + tail

    # В списке покупок «ещё нужно купить …» – явное добавление. Сохраняем
    # количество, описание и ограничения. Ссылки на предыдущую вещь и
    # незавершённые обороты не должны создавать новый номер.
    item, gap, rest = tail.partition("\n\n")
    extra = addition.search(item)
    if extra and extra.start() and not re.search(r"(?i)\b(?:не|если|что|котор\w*|чтобы|пока|или|ли)\s*$",
                                                item[:extra.start()]):
        obj = item[extra.end():]
        if not re.search(r"(?i)^(?:к |для |под |на |ему |ей |его |её |их |с |ли |либо |или |не |только )|\b(?:нему|ней|этому|этой|него|неё|них)\b", obj):
            prev = item[:extra.start()].rstrip(".")
            item = prev + ".\n" + str(int(last[1])+1) + ". " + obj[:1].upper() + obj[1:]
        elif item[extra.start()] == " ":
            item = item[:extra.start()] + ". Ещё нужно купить " + obj
    # Отделяем приветствие только от однозначного заголовка.
    before = re.sub(r"^(Привет|Здравствуйте), +(?=список покупок\b)с",
                    r"\1!\n\nС", before, count=1, flags=re.I)
    return before + item + gap + rest


# У редактора v11 есть несколько независимых источников разметки ролей
# (пунктуация, шаблоны и выход нейросети). Условие общее для всех путей,
# включая повторную обработку списка и исправленной суммы.
role_line = re.compile(r"^[ \t]*(вопрос|ответ)[ \t]*:", re.I | re.M)
spoken_role = re.compile(r"\b(вопрос|ответ)\b", re.I)


def keep_spoken_roles(raw, formatted):
    labels = [role.casefold() for role in role_line.findall(formatted)]
    if not labels or formatted == raw:
        return formatted

    # Не снимаем префиксы с уже размеченного текста. К этому времени
    # редактор мог заменить точки на «?», потерять тире, убрать слова
    # из начала предложений и создать разрывы строк между репликами.
    # Для обычной диктовки сохраняем исходное сообщение целиком.
    source = raw.strip().casefold()
    if not source.startswith("вопрос") or labels != ["вопрос", "ответ"] * (len(labels) // 2):
        return raw
    parts = spoken_role.split(source)
    if parts[1::2] != labels:
        return raw

    # В «Вопрос решён. Ответ готов.» оба слова – подлежащие.
    # Явную пару отличают пауза после метки или вопросительная форма
    # самой фразы («вопрос кто придёт ответ Миша», «вопрос есть ли…»).
    for question in parts[2::4]:
        if not re.search(r"^\s*[:,.–—-]|\bли\b|^\s*(?:кто|что|как\w*|где|куда|когда|"
                         r"почему|зачем|сколько|откуда|чем|можно|ты|вы|мы|я|он[аи]?)\b", question):
            return raw
    return formatted


# Смотрим на итоговые границы: при оформлении «и… Можно предложить»
# пауза иногда исчезает. Одна заглавная после союза ничего не доказывает
# («и Роман»). Нужны модальное слово и следующий за ним инфинитив.
# Пробелы не пересекают границу пункта, кавычки или конец предложения.
modal_after_conjunction = re.compile(
    r"\b((?i:и|а|но|или|либо|что|если|когда|поэтому) +)"
    r"(Можно|Нельзя|Нужно|Надо|Необходимо|Следует|Стоит|Прид[её]тся)"
    r"(?= +(?:(?:будет|было|бы) +)?(?:не +)?" + ACTION + r"\b)"
)


class Editor(Base):
    def __call__(self, raw):
        text = keep_spoken_roles(raw, self._format_dictation(raw))
        return modal_after_conjunction.sub(lambda m: m[1] + m[2].lower(), text)

    def _format_dictation(self, raw):
        # Для законченной команды сохраняем ответ правила. Новая
        # классификация готового списка может превратить его в диалог
        # или лишить номер телефона знака «+». Цитаты не исполняем.
        if not re.search(r'[«»“”"\n@]|://', raw):
            for parse in (contacts, corrected_time, groceries, discussion, disfluencies):
                edited = parse(raw)
                if edited is not None:
                    return edited
            fixed = corrected_price(raw)
            if fixed:
                # Оставляем общей модели даты и проценты. Сумму, которую
                # автор отменил, ей уже не передаём.
                return group_price(super().__call__(fixed))
        numbered = mixed_list(raw)
        if numbered:
            return finish_list(raw, numbered)
        base = super().__call__(raw)
        return finish_list(raw, self.ordered(raw, base))

    def ordered(self, raw, base):
        if "первое" not in raw.lower() or re.search('[«»“”"]', raw):
            return base
        # Уважаем решение модели о том, была ли фраза командой. Явную
        # границу отделяем до разбора списка, чтобы абзац после не исчез.
        before, *tail = command.split(raw, maxsplit=1)
        suffix = ""
        if tail:
            _, gap, rest = base.partition("\n\n")
            if not gap or "\n\n" in rest or command.search(base):
                return base
            suffix = gap + rest
        markers = list(mark.finditer(before))
        order = [m[1].lower().replace("четвертое", "четвёртое") for m in markers]
        if len(order) < 2 or order != ORDS[:len(order)]:
            return base
        # Меняем только разделители перед нумерацией, не точки внутри
        # пунктов. Исходная расшифровка в интерфейсе остаётся дословной.
        normalized = before
        for item in reversed(markers[1:]):
            normalized = normalized[:item.start()] + ", " + item[1].lower() + normalized[item.end(1):]
        result = super().__call__(normalized) if normalized != raw else base
        numbered = re.findall(r"(?m)^(\d+)\. ", result)
        if numbered != [str(i+1) for i in range(len(order))]:
            return base
        # Без явного итога не выносим пояснение из последнего пункта
        # только из-за ещё одной точки. Явную команду вернём отдельно.
        head, sep, last = result.rpartition("\n" + numbered[-1] + ". ")
        last = re.sub(r"\n\n(?!" + summary + r")", " ", last, flags=re.I)
        return head + sep + last + suffix
