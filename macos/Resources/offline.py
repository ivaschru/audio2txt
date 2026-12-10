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


def download(url, destination, expected, *, fallback=None):
    if check(destination, expected):
        return
    with tempfile.TemporaryDirectory(prefix=".download-", dir=destination.parent) as directory:
        temporary = Path(directory) / destination.name

        def fetch(source, retries):
            # A stalled connection also needs to yield to the alternate host.
            subprocess.run(["/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
                            "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "15",
                            "--speed-limit", "1024", "--speed-time", "20",
                            "--retry", str(retries), source, "-o", temporary], check=True)
            return check(temporary, expected)

        if fallback:
            try:
                # Fail over after the first transport or integrity failure.
                verified = fetch(url, 0)
            except subprocess.CalledProcessError:
                verified = False
            if not verified:
                print(f"{destination.name}: пробую загрузить с audio2txt.ru.", file=sys.stderr, flush=True)
                verified = fetch(fallback, 2)
        else:
            verified = fetch(url, 2)

        # A partial or mismatched response may never become a cache entry.
        if not verified:
            raise RuntimeError(f"Контрольная сумма {destination.name} не совпала.")
        temporary.replace(destination)


def setup(root, bundled_uv=None):
    root.mkdir(parents=True, exist_ok=True)
    uv = next((p for p in (bundled_uv, shutil.which("uv"), "/opt/homebrew/bin/uv", "/usr/local/bin/uv",
                           str(Path.home() / ".local/bin/uv")) if p and os.access(p, os.X_OK)), None)
    if uv is None:
        raise RuntimeError("Для первой установки моделей нужен uv (docs.astral.sh/uv).")
    python = root / "python/bin/python"
    if not python.is_file():
        subprocess.run([uv, "venv", "--python", "3.12", root / "python"], check=True)
    # Dictation still uses the local Sherpa Python package and the same
    # ASR files. The portable transcriber needs neither native FFmpeg nor GGUF.
    portable = PORTABLE_BUNDLE.is_dir()
    packages = [] if portable else ["imageio-ffmpeg==0.6.0"]
    if not (root / "ready").is_file():
        packages += ["sherpa-onnx==1.12.40", "sherpa-onnx-core==1.12.40", "numpy==2.2.6"]
    if packages:
        subprocess.run([uv, "pip", "install", "--python", python, *packages], check=True)
    for name, digest in MODEL_FILES.items():
        download(f"{ASR}/{name}", root / name, digest, fallback=f"{MODEL_MIRROR}/{name}")
    if portable:
        # Keep model files outside the signed bundle. Both sources must
        # supply the exact same bytes as the published browser revision.
        diar = root / PORTABLE_DIAR_MODEL
        diar.mkdir(exist_ok=True)
        for source, digest in PORTABLE_DIAR_FILES.items():
            name = Path(source).name
            download(f"{PORTABLE_DIAR}/{source}", diar / name, digest,
                     fallback=f"https://audio2txt.ru/audio/local-assets/model/{PORTABLE_DIAR_MODEL}/{name}")
        (root / "ready").touch()
        (root / "ready-portable-v1").touch()
        return
    arch, digest = ARCHIVES[platform.machine()]
    archive = root / "nemo.tar.gz.tmp"
    nemo = root / "nemo"
    if not (nemo / "lib/libnemo_speech_asr_c.dylib").is_file():
        name = f"nemo-speech-0.3.0-macos-{arch}-cpu.tar.gz"
        download(f"https://github.com/NVIDIA/NeMo-Speech.cpp/releases/download/v0.3.0/{name}", archive, digest)
        nemo.mkdir(exist_ok=True)
        subprocess.run(["/usr/bin/tar", "-xzf", archive, "-C", nemo, "--strip-components", "1",
                        "--no-same-owner"], check=True)
        archive.unlink()
    download(f"{DIAR}/{DIAR_FILE}", root / DIAR_FILE, DIAR_SHA, fallback=f"{MODEL_MIRROR}/{DIAR_FILE}")
    (root / "ready").touch()
    (root / "ready-v2").touch()


def portable_transcript(root, audio, directory, *, distinguish_speakers):
    # The commands and WebAssembly come from the signed app. The separate
    # model cache is prepared from the locked revisions in setup().
    bundle = PORTABLE_BUNDLE
    sys.path.insert(0, str(bundle))
    from portable_commands import diarization_command, normalization_command, recognition_command

    pcm = directory / "mono.wav"
    asr = directory / "words.json"
    speakers = directory / "speakers.json"
    subprocess.run(normalization_command(bundle, audio, pcm), check=True)
    with wave.open(str(pcm), "rb") as wav:
        duration = wav.getnframes() / wav.getframerate()
        if duration > 6 * 3600:
            raise RuntimeError("Запись длится больше 6 часов.")

    subprocess.run(recognition_command(bundle, pcm, asr, diarize=distinguish_speakers,
                                       model_dir=root), check=True)
    document = json.loads(asr.read_text(encoding="utf-8"))["document"]
    if distinguish_speakers and document["cues"]:
        subprocess.run(diarization_command(bundle, pcm, asr, speakers,
                                           model_dir=root / PORTABLE_DIAR_MODEL), check=True)
        document = json.loads(speakers.read_text(encoding="utf-8"))
    # Playback metadata can round AAC differently. Keep the decoded bounds
    # when the app later exports or uploads the exact same cues.
    document["duration_ms"] = int(duration * 1000 + 0.5)
    return document

def recognize(root, audio, output, *, distinguish_speakers=True):
    if PORTABLE_BUNDLE.is_dir():
        # Keep the imported recording untouched. Closing the temporary
        # directory removes all intermediate audio even if a model fails.
        with tempfile.TemporaryDirectory(prefix="audio2txt-local-") as directory:
            document = portable_transcript(root, audio, Path(directory), distinguish_speakers=distinguish_speakers)
    else:
        document = native_transcript(root, audio, distinguish_speakers=distinguish_speakers)
    if not document["cues"]:
        raise RuntimeError("В записи не обнаружена речь.")
    output.write_text(json.dumps(document, ensure_ascii=False), encoding="utf-8")


def native_transcript(root, audio, *, distinguish_speakers):
    import imageio_ffmpeg

    # Python runs in isolated mode. The shared engine modules live beside
    # this script in the signed app, outside user-supplied import paths.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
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
        segments = recognize_blocks(wav_path, root)
        turns = []
        if distinguish_speakers and segments:
            turns = speaker_turns(wav_path, root / "nemo/lib/libnemo_speech_asr_c.dylib", root / DIAR_FILE)
        document = assemble_segments(segments, turns, duration, distinguish_speakers=distinguish_speakers)
    return document


if __name__ == "__main__":
    try:
        mode, folder, *arguments = sys.argv[1:]
        if mode == "setup":
            setup(Path(folder), *arguments)
        elif mode == "recognize":
            audio, output, *flags = arguments
            if flags not in ([], ["--no-speakers"]):
                raise ValueError("Invalid local recognition option.")
            recognize(Path(folder), Path(audio), Path(output), distinguish_speakers=not flags)
        else:
            raise ValueError(mode)
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
