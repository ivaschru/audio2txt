"""Упаковываем только код и словари. Веса устанавливает загрузчик моделей."""
from pathlib import Path
import shutil
import sys


def prepare(dest):
    source = Path(__file__).parent / "editor"
    dest.mkdir(parents=True, exist_ok=True)
    # Gradle и локальная сборка Windows переиспользуют каталог предыдущей
    # сборки. Старый граф не должен остаться там после смены способа доставки.
    for name in ("editor.onnx", "editor.ort"):
        (dest / name).unlink(missing_ok=True)
    for file in source.iterdir():
        if file.suffix in {".py", ".json", ".txt"}:
            shutil.copyfile(file, dest / file.name)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]))
