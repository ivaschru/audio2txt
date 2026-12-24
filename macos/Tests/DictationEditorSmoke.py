"""Проверка готового текста на том же редакторе и весах, что в приложении."""
import os
import sys
import tempfile
from pathlib import Path

bundle = Path(__file__).resolve().parents[1] / "dist/Audio2TXT.app/Contents/Resources/Dictation"
# Редактор загружает ONNX Runtime из соседнего модуля Sherpa.
# Воспроизводим оба пути воркера без пакетов из старой установки.
sys.path[:0] = [str(bundle / "Editor"), str(bundle)]
from format_phrase import format_phrase as apply
sys.path.insert(0, str(bundle.parent))
import offline

# Тест получает веса в отдельный каталог, как реальная установка. Приложение
# не должно зависеть от наличия сети, если эти байты уже проверены.
assert not any((bundle / "Editor").glob("*.onnx"))
cache = tempfile.TemporaryDirectory()
root = Path(cache.name)
path = root / offline.EDITOR_FILE
assert apply("исходный текст", path) == "исходный текст"
if os.environ.get("AUDIO2TXT_EDITOR_MODEL"):
    path.symlink_to(os.environ["AUDIO2TXT_EDITOR_MODEL"])
offline.download_models([offline.editor_file(root)])
assert offline.check(path, offline.EDITOR_SHA)


def format_phrase(raw):
    return apply(raw, path)


# Микрофон и распознаватель не нужны. На входе уже законченная диктовка,
# в том числе случай, когда у склейки нет второго варианта того же слова.
for raw, expected in [
    ("Мы договорились и Можно предложить другой вариант.",
     "Мы договорились и можно предложить другой вариант."),
    # В длинной фразе редактор v11 убирает многоточие. У проверки
    # до расстановки знаков осталось бы «и Можно» в готовом тексте.
    ("Осмотрим заказ и… Можно предложить другой день, если вам так будет удобнее, "
     "вы можете выбрать время самостоятельно через сервис",
     "Осмотрим заказ и можно предложить другой день, если вам так будет удобнее, "
     "вы можете выбрать время самостоятельно через сервис."),
    ("Думаю, что Нужно будет проверить документы.",
     "Думаю, что нужно будет проверить документы."),
    ("Проверили, но Нельзя менять цену.", "Проверили, но нельзя менять цену."),
    ("Проверили, и Можно не торопиться.", "Проверили, и можно не торопиться."),
    ("Первое — проверить счёт, второе — Можно позвонить.",
     "1. Проверить счёт.\n2. Можно позвонить."),
]:
    actual = format_phrase(raw)
    assert actual == expected, (raw, actual)

# Заглавная после настоящей границы, в имени или в точном написании
# не должна пропадать только из-за близости союза.
for raw in [
    "Можно начать.",
    "Всё готово. Можно начинать.",
    "Готово? Можно продолжать.",
    "Он спросил: «Можно войти?»",
    "Придут Роман и Анастасия.",
    "Попросим и Романа проверить расчёты.",
    "Проверьте ИНН и НДС.",
    "Сравним macOS и iOS.",
    "Проверим и МОЖНО начинать.",
]:
    actual = format_phrase(raw)
    assert actual == raw, (raw, actual)
cache.cleanup()
print("Downloaded dictation editor casing passed.")
