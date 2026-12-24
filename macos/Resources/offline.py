"""Local processing. Only the explicit setup operation makes network requests."""
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

ASR = "https://huggingface.co/Altushkins/GigaAM-v4-onnx/resolve/f19f6cc687410b5e9e5bb5953f8415feda43fc51/gigaam-v4-rnnt"
DIAR = "https://huggingface.co/nvidia/Nemotron-3-Diarization/resolve/52a432672732425e4c19765b9fec9b5810e6f4ba"
# Version this route with the pinned files. The browser has its own lifecycle:
# its Nemotron ONNX cannot replace the GGUF required by the native engine.
MODEL_MIRROR = "https://audio2txt.ru/audio/macos-models/v1"
EDITOR_FILE = "editor-v11.onnx"
EDITOR_SHA = "36659b9ffb19c156d6cbde4eca712cca0cef170d5c01526efd1ad849b1a80160"
EDITOR_URL = "https://github.com/ivaschru/audio2txt/releases/download/dictation-editor-v11/editor-v11.onnx"
ARCHIVES = {
    "arm64": ("aarch64", "2c3a7a719b778daeb14f147e011891f16e4b2ac62388d8b8d8b365cc2eebdf15"),
    "x86_64": ("x86_64", "97e98aa5eb82dffa4f513f26336b5301d792c9fb43f720ac8f9520a0e92ffe3f"),
}
MODEL_FILES = {
    "encoder.int8.onnx": "0d46e94184d9894ccef618cb2a2f9cfe6579a5bb82bb3a8ee2a8f36ecc06154e",
    "decoder.onnx": "556831dbabe2e889d1ec3cfa7e28a3e246ad675fca43639542bd2816a2e88ad2",
    "joiner.onnx": "7f827da91e0663858b729100c6ee729ed6ad767d3d5f558cae2a9eafda77bd37",
    "tokens.txt": "70ed28ed3cf7fa3eafebce34b3e0b24db20270bc",
}
DIAR_FILE = "Nemotron-3-Diarization.q8_0.gguf"
DIAR_SHA = "08456d9e22cd9a323c0364d98375f3746d6e68507ebb705cd46438c534c7a3a1"
PORTABLE_BUNDLE = Path(__file__).resolve().with_name("portable-engine")
PORTABLE_DIAR_MODEL = "nemotron-353b6f8"
PORTABLE_OVERLAP_MODEL = "convtasnet-da50e0f"
PORTABLE_OVERLAP_URL = "https://huggingface.co/welcomyou/convtasnet-libri2mix-16k-onnx/resolve/da50e0fa7789356790994bc898290134fef5d42d/convtasnet_16k.onnx"
PORTABLE_OVERLAP_SHA = "22185d8e13bf5251c0eeab09e52099ac76c063cd9a5e5df1f5c242f535f6f151"
PORTABLE_DIAR = "https://huggingface.co/onnx-community/Nemotron-3-Diarization-ONNX/resolve/353b6f8ad2cac3580e982d7fbdf0a010786b0406"
PORTABLE_DIAR_FILES = {
    "config.json": "a758bf59867e27a7d92cf7a9149cae6dfc212b408b2ba74bfb87994708a803c5",
    "processor_config.json": "91726746788a024a2f0f2f699a6c3667f0d74e6a0e9288fc44fe3018e23af68e",
    "onnx/model_quantized.onnx": "fff7d18c7439c9fdc1c6c4dfec924cb42d3344264ca879780dfaf7ee886e6c1e",
    "onnx/model_quantized.onnx_data": "002d7483e1c865c35c82220fdb378f185ff213c6d35922b38ae421c8ec72c338",
}


def check(path, expected):
    if not path.is_file():
        return False
    with path.open("rb") as stream:
        if len(expected) == 40:
            # Hugging Face's small text file is addressed by its Git blob hash.
            return hashlib.sha1(f"blob {path.stat().st_size}\0".encode() + stream.read()).hexdigest() == expected
        return hashlib.file_digest(stream, "sha256").hexdigest() == expected


def report_model_progress(received, total, verified=False, detail=None):
    # Swift читает каждую строку сразу. Вывод uv и ошибки curl остаются
    # диагностикой, поэтому у сообщений прогресса свой префикс.
    print("audio2txt-models " + json.dumps({
        "receivedBytes": received, "totalBytes": total, "verified": verified, "detail": detail,
    }), flush=True)


def download_models(files, *, before_editor=None):
    # Размеры закреплены за контрольными суммами. Заголовок Content-Length
    # не нужен даже при перенаправлении на зеркало. Готовые файлы проверяем
    # до расчёта общего объёма, иначе полоса меняла бы масштаб на ходу.
    sizes = json.loads(Path(__file__).with_name("model-sizes.json").read_text())
    missing = [(url, path, digest, mirror) for url, path, digest, mirror in files
               if not check(path, digest)]
    total = sum(sizes[digest] for _, _, digest, _ in missing)
    done = 0
    for url, path, digest, mirror in missing:
        # Редактор последний в очереди. До начала его передачи все файлы
        # распознавания уже проверены, даже если часть была в кеше.
        if digest == EDITOR_SHA and before_editor is not None:
            before_editor()
        end = done + sizes[digest]

        def progress(received, detail=None):
            # Обе попытки пишут один и тот же файл с начала. Засчитываем
            # его ровно один раз и только после проверки в download.
            report_model_progress(min(done + received, end), total, detail=detail)

        download(url, path, digest, fallback=mirror, on_bytes=progress)
        done = end
        report_model_progress(done, total, verified=done == total)


def download(url, destination, expected, *, fallback, on_bytes):
    with tempfile.TemporaryDirectory(prefix=".download-", dir=destination.parent) as directory:
        temporary = Path(directory) / destination.name

        def fetch(source, retries, detail=None):
            # A stalled connection also needs to yield to the alternate host.
            command = ["/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
                       "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "15",
                       "--speed-limit", "1024", "--speed-time", "20",
                       "--retry", str(retries), source, "-o", temporary]
            on_bytes(0, detail)
            with subprocess.Popen(command) as transfer:
                previous = 0
                while True:
                    try:
                        status = transfer.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        status = None
                    try:
                        received = temporary.stat().st_size
                    except FileNotFoundError:
                        received = 0
                    if received != previous:
                        on_bytes(received, detail)
                    previous = received
                    if status is not None:
                        break
                if status != 0:
                    raise subprocess.CalledProcessError(status, command)
            on_bytes(received, "Проверка файла")
            return check(temporary, expected)

        if fallback:
            try:
                # Fail over after the first transport or integrity failure.
                verified = fetch(url, 0)
            except subprocess.CalledProcessError:
                verified = False
            if not verified:
                print(f"{destination.name}: пробую загрузить с audio2txt.ru.", file=sys.stderr, flush=True)
                verified = fetch(fallback, 2, "Повторная загрузка")
        else:
            verified = fetch(url, 2)

        # A partial or mismatched response may never become a cache entry.
        if not verified:
            raise RuntimeError(f"Контрольная сумма {destination.name} не совпала.")
        temporary.replace(destination)


def editor_file(root):
    # Отдельная операция для уже настроенного Mac. Проверка речи и разметки
    # здесь не нужна. Файл появится под рабочим именем только после SHA-256.
    return (EDITOR_URL, root / EDITOR_FILE, EDITOR_SHA, None)


def setup(root, bundled_uv=None, selection="speech"):
    root.mkdir(parents=True, exist_ok=True)
    uv = next((p for p in (bundled_uv, shutil.which("uv"), "/opt/homebrew/bin/uv", "/usr/local/bin/uv",
                           str(Path.home() / ".local/bin/uv")) if p and os.access(p, os.X_OK)), None)
    if uv is None:
        raise RuntimeError("Для первой установки моделей нужен uv (docs.astral.sh/uv).")
    python = root / "python/bin/python"
    if not python.is_file():
        subprocess.run([uv, "venv", "--python", "3.12", root / "python"], check=True)
    # Декодер и ONNX Runtime входят в приложение. Существующая установка
    # уже содержит NumPy и веса. Обновлять окружение вместе с ними не нужно.
    portable = PORTABLE_BUNDLE.is_dir()
    packages = [] if portable else ["imageio-ffmpeg==0.6.0"]
    if not (root / "ready").is_file():
        packages.append("numpy==2.2.6")
    if packages:
        subprocess.run([uv, "pip", "install", "--python", python, *packages], check=True)
    nemo = root / "nemo"
    needs_nemo = not portable and not (nemo / "lib/libnemo_speech_asr_c.dylib").is_file()
    files = [(f"{ASR}/{name}", root / name, digest, f"{MODEL_MIRROR}/{name}")
             for name, digest in MODEL_FILES.items()]
    if portable:
        diar = root / PORTABLE_DIAR_MODEL
        diar.mkdir(exist_ok=True)
        for source, digest in PORTABLE_DIAR_FILES.items():
            name = Path(source).name
            files.append((f"{PORTABLE_DIAR}/{source}", diar / name, digest,
                          f"https://audio2txt.ru/audio/local-assets/model/{PORTABLE_DIAR_MODEL}/{name}"))
        separation = root / PORTABLE_OVERLAP_MODEL
        separation.mkdir(exist_ok=True)
        files.append((PORTABLE_OVERLAP_URL, separation / "convtasnet_16k.onnx", PORTABLE_OVERLAP_SHA,
                      f"https://audio2txt.ru/audio/local-assets/model/{PORTABLE_OVERLAP_MODEL}/convtasnet_16k.onnx"))
        # Общий прогресс учитывает все недостающие файлы ровно один раз.
        # Наличие редактора не участвует в готовности обычной расшифровки.
        if selection == "dictation":
            files.append(editor_file(root))
        def mark_speech_ready():
            (root / "ready").touch()
            (root / "ready-portable-overlap-v2").touch()

        # Обрыв или отмена докачки редактора не должны закрыть доступ
        # к уже установленному распознаванию. При попадании в кеш редактора
        # вызова перед передачей не будет, поэтому отмечаем успех и в конце.
        download_models(files, before_editor=mark_speech_ready)
        mark_speech_ready()
        return

    # В сборке без WebKit-движка в общий объём входят также архив NeMo
    # для архитектуры этого Mac и модель GGUF вместо переносимого набора.
    archive = root / "nemo.tar.gz.tmp"
    if needs_nemo:
        arch, digest = ARCHIVES[platform.machine()]
        name = f"nemo-speech-0.3.0-macos-{arch}-cpu.tar.gz"
        files.append((f"https://github.com/NVIDIA/NeMo-Speech.cpp/releases/download/v0.3.0/{name}",
                      archive, digest, None))
    files.append((f"{DIAR}/{DIAR_FILE}", root / DIAR_FILE, DIAR_SHA, f"{MODEL_MIRROR}/{DIAR_FILE}"))
    if selection == "dictation":
        files.append(editor_file(root))
    download_models(files)
    if needs_nemo:
        nemo.mkdir(exist_ok=True)
        subprocess.run(["/usr/bin/tar", "-xzf", archive, "-C", nemo, "--strip-components", "1",
                        "--no-same-owner"], check=True)
        archive.unlink()
    (root / "ready").touch()
    (root / "ready-v2").touch()


def recognize(root, audio, output, *, distinguish_speakers=True, hotwords=""):
    if PORTABLE_BUNDLE.is_dir():
        # Keep the command-line entry point in sync with the library. The
        # executable runs the signed bundle's WebKit workers without any UI.
        binary = PORTABLE_BUNDLE.parents[1] / "MacOS" / "Audio2TXT"
        command = [binary, "--transcribe-local", root.resolve(), audio.resolve()]
        if not distinguish_speakers:
            command.append("--no-speakers")
        result = subprocess.run(command, stdout=subprocess.PIPE, check=True)
        document = json.loads(result.stdout)
    else:
        document = native_transcript(root, audio, distinguish_speakers=distinguish_speakers, hotwords=hotwords)
    if not document["cues"]:
        raise RuntimeError("В записи не обнаружена речь.")
    output.write_text(json.dumps(document, ensure_ascii=False), encoding="utf-8")


def native_transcript(root, audio, *, distinguish_speakers, hotwords=""):
    import imageio_ffmpeg

    # Python runs in isolated mode. The shared engine modules live beside
    # this script in the signed app, outside user-supplied import paths.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    # Сборка без WebKit тоже использует встроенную версию Sherpa.
    sys.path.insert(0, str(Path(__file__).resolve().with_name("Dictation")))
    from audio_blocks import RATE
    from diarize import speaker_turns
    from recognition_rules import assemble_segments, milliseconds
    from recognize_onnx import recognize_blocks

    with tempfile.TemporaryDirectory(prefix="audio2txt-local-") as directory:
        wav_path = Path(directory) / "mono.wav"
        subprocess.run([
            imageio_ffmpeg.get_ffmpeg_exe(), "-hide_banner", "-nostdin", "-loglevel", "error", "-y",
            "-protocol_whitelist", "file,pipe",
            "-format_whitelist", "wav,mp3,mov,aac,caf,flac,ogg,aiff,matroska,webm",
            "-threads", "1", "-i", audio, "-map", "0:a:0", "-vn",
            "-ac", "1", "-ar", str(RATE), "-c:a", "pcm_s16le", wav_path,
        ], check=True)
        with wave.open(str(wav_path), "rb") as wav:
            duration = milliseconds(wav.getnframes() / RATE)

        # The ASR pass sees the same blocks with or without speaker labels.
        # Nemotron adds labels to timed words afterwards; its edges must
        # never create new recognition excerpts out of quiet audio.
        segments = recognize_blocks(wav_path, root, hotwords=hotwords)
        turns = []
        if distinguish_speakers and segments:
            turns = speaker_turns(wav_path, root / "nemo/lib/libnemo_speech_asr_c.dylib", root / DIAR_FILE)
        document = assemble_segments(segments, turns, duration, distinguish_speakers=distinguish_speakers)
    return document


if __name__ == "__main__":
    try:
        mode, folder, *arguments = sys.argv[1:]
        if mode == "editor":
            download_models([editor_file(Path(folder))])
        elif mode == "setup":
            setup(Path(folder), *arguments)
        elif mode == "recognize":
            audio, output, *flags = arguments
            # Only the development bundle invokes this worker for file ASR.
            # The signed portable bundle passes hints directly to Sherpa.
            hotwords = ""
            if not PORTABLE_BUNDLE.is_dir() and flags[-2:-1] == ["--hotwords-file"]:
                hotwords = flags[-1]
                flags = flags[:-2]
            if flags not in ([], ["--no-speakers"]):
                raise ValueError("Invalid local recognition option.")
            recognize(Path(folder), Path(audio), Path(output), distinguish_speakers=not flags, hotwords=hotwords)
        else:
            raise ValueError(mode)
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
