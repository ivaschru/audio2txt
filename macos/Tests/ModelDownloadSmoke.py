"""Проверяем реальные события для Swift без сети и больших моделей."""
import hashlib
import io
import json
import sys
import tempfile
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Resources"))
import offline


def events(files):
    output = io.StringIO()
    with redirect_stdout(output):
        offline.download_models(files)
    return [json.loads(line.split(" ", 1)[1]) for line in output.getvalue().splitlines()
            if line.startswith("audio2txt-models ")]


# Проверяем комплект поставки и для переносимого движка, и для старого NeMo.
sizes = json.loads(Path(offline.__file__).with_name("model-sizes.json").read_text())
for digest in [*offline.MODEL_FILES.values(), *offline.PORTABLE_DIAR_FILES.values(),
               offline.PORTABLE_OVERLAP_SHA, offline.DIAR_SHA, offline.EDITOR_SHA,
               *(digest for _, digest in offline.ARCHIVES.values())]:
    assert sizes[digest] > 0


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    files = []
    sizes = {}
    contents = {"cached": b"ready", "first": b"abc", "second": b"defghij"}
    for name, data in contents.items():
        # Формат Git blob используется и для реального tokens.txt.
        digest = hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()
        sizes[digest] = len(data)
        files.append((name, root / name, digest, "mirror"))
    (root / "model-sizes.json").write_text(json.dumps(sizes))
    (root / "cached").write_bytes(contents["cached"])

    # SIGINT прерывает Python в ожидании curl. В этом случае нельзя
    # запускать зеркало или оставлять временный файл для следующей попытки.
    with patch.object(offline.subprocess, "Popen") as popen:
        popen.return_value.__enter__.return_value.wait.side_effect = KeyboardInterrupt
        try:
            offline.download("first", files[1][1], files[1][2], fallback="mirror",
                             on_bytes=lambda *args: None)
            raise AssertionError("Ожидалась отмена загрузки")
        except KeyboardInterrupt:
            assert popen.call_count == 1
            assert not list(root.glob(".download-*")) and not files[1][1].exists()
            assert files[0][1].read_bytes() == contents["cached"]

    def transfer(url, path, digest, *, fallback, on_bytes):
        if url == "second":
            on_bytes(4)
            on_bytes(0, "Повторная загрузка")
        path.write_bytes(contents[url])
        on_bytes(path.stat().st_size, "Проверка файла")
        assert offline.check(path, digest)

    with patch.object(offline, "__file__", str(root / "offline.py")), patch.object(offline, "download", transfer):
        frames = events(files)
        assert all(frame["totalBytes"] == 10 for frame in frames)
        assert [frame["receivedBytes"] for frame in frames] == [3, 3, 7, 3, 10, 10]
        assert not any(frame["verified"] for frame in frames[:-1])
        assert frames[-1]["verified"]
        assert events(files) == []
print("Model progress, retry and cached files passed")


# Проверяем старое окружение с ready и первую установку. Декодер всегда
# приезжает с приложением. Даже первый запуск не должен устанавливать
# вторую копию через pip, а обновление не требует сети для готовых весов.
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    (root / "python/bin").mkdir(parents=True)
    python = root / "python/bin/python"
    python.touch()
    with patch.object(offline, "PORTABLE_BUNDLE", root), patch.object(offline, "download_models"), \
            patch.object(offline.subprocess, "run") as install:
        offline.setup(root, sys.executable)
        install.assert_called_once_with([sys.executable, "pip", "install", "--python", python, "numpy==2.2.6"],
                                        check=True)
        assert (root / "ready").is_file()
        install.reset_mock()
        offline.setup(root, sys.executable)
        install.assert_not_called()
        assert offline.editor_file(root) not in offline.download_models.call_args.args[0]
        offline.setup(root, sys.executable, "dictation")
        assert offline.download_models.call_args.args[0].count(offline.editor_file(root)) == 1
# Воспроизводим обрыв на последнем файле новой установки. Уже готовые
# записи и диктовка должны работать без ещё одной сетевой попытки.
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    (root / "python/bin").mkdir(parents=True)
    (root / "python/bin/python").touch()

    def interrupt_editor(url, path, digest, **kwargs):
        if digest == offline.EDITOR_SHA:
            raise ConnectionError("Оборвалась передача редактора")
        assert not (root / "ready").exists()
        path.touch()

    with patch.object(offline, "PORTABLE_BUNDLE", root), patch.object(offline.subprocess, "run"), \
            patch.object(offline, "download", interrupt_editor), patch.object(offline, "report_model_progress"):
        try:
            offline.setup(root, sys.executable, "dictation")
            raise AssertionError("Ожидался обрыв сети")
        except ConnectionError:
            assert (root / "ready").exists() and (root / "ready-portable-overlap-v2").exists()
            assert not (root / offline.EDITOR_FILE).exists()
print("One bundled decoder, local model cache reused")
