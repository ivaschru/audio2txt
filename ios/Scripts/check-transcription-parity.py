"""Сравнить итог обычной расшифровки одного WAV на iOS и сервере.

На входе результат OverlapSmoke и итоговый документ portable-v2 с тем же
режимом говорящих и тем же словарём. Не передавайте черновые слова ASR
до разделения голосов. Диктовка проверяется отдельно.
"""
import argparse
import json
from pathlib import Path


def document(path):
    data = json.loads(path.read_text(encoding="utf-8"))
    # API выдаёт карточку с document, обработчик и iOS пишут сам документ.
    doc = data.get("document", data)
    if not doc or not isinstance(doc.get("speakers"), dict) or not doc.get("cues"):
        raise ValueError(f"{path.name} не содержит готовой расшифровки")
    # Swift опускает nil, обработчик пишет null. Для реплики без говорящего
    # это один результат. Пробелы, регистр и пунктуацию оставляем как есть.
    cues = [(row["start"], row["end"], row.get("speaker"), row["text"]) for row in doc["cues"]]
    return doc["speakers"], cues


def compare(server, device):
    expected_names, expected = document(server)
    actual_names, actual = document(device)
    errors = []
    if expected_names != actual_names:
        errors.append("различаются имена или идентификаторы говорящих")
    if len(expected) != len(actual):
        errors.append(f"число реплик на сервере {len(expected)}, на iPhone {len(actual)}")
    # Выводим позиции расхождений без цитирования пользовательских записей.
    for i, (left, right) in enumerate(zip(expected, actual), 1):
        for field, a, b in zip(("начало", "конец", "говорящий", "текст"), left, right):
            if a != b:
                errors.append(f"реплика {i}, поле «{field}»")
    if errors:
        raise SystemExit("\n".join(errors))
    print(f"PASS — совпадают все реплики ({len(expected)}), текст, таймкоды и говорящие")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("iphone", type=Path)
    args = parser.parse_args()
    compare(args.server, args.iphone)
