"""Собираем одинаковую версию редактора офлайн для каждого клиента."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

WEIGHTS = "36659b9ffb19c156d6cbde4eca712cca0cef170d5c01526efd1ad849b1a80160"
URL = "https://github.com/ivaschru/audio2txt/releases/download/dictation-editor-v11/editor-v11.onnx"


def prepare(dest, mobile=False):
    source = Path(__file__).parent / "editor"
    dest.mkdir(parents=True, exist_ok=True)
    for file in source.iterdir():
        if file.suffix in {".py", ".json", ".txt"}:
            shutil.copyfile(file, dest / file.name)
    # Граф больше лимита одного Git-объекта. Получаем его только при сборке,
    # чтобы пользователь мог диктовать сразу после обновления без сети.
    model = dest / ("editor.ort" if mobile else "editor.onnx")
    checksum = "39ed4bff380acdfd969e484544067296016cfd79fa3c749072bc75ef59039e2f" if mobile else WEIGHTS
    url = URL.replace("editor-v11.onnx", "editor-v11.ort") if mobile else URL
    def matches(path):
        with path.open("rb") as f:
            h = hashlib.sha256()
            for part in iter(lambda: f.read(1024 * 1024), b""):
                h.update(part)
        return h.hexdigest() == checksum
    if model.is_file() and matches(model):
        return
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        pending = Path(tmp) / model.name
        local = os.environ.get("AUDIO2TXT_EDITOR_ORT" if mobile else "AUDIO2TXT_EDITOR_MODEL")
        if local:
            shutil.copyfile(local, pending)
        else:
            subprocess.run(["curl", "-fsSL", "--retry", "3", url, "-o", str(pending)], check=True)
        if not matches(pending):
            raise ValueError("Контрольная сумма редактора v11 не совпадает")
        pending.replace(model)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), "--ort" in sys.argv)
