#!/usr/bin/env python3
"""Локальная проверка диктовки без микрофона и пользовательских записей.

python3 Scripts/test-dictation.py generate "$out/Audio2TXTVAD"
Скопируйте папку в tmp/Audio2TXTVAD контейнера Debug-приложения с моделями.
Запустите его с --audio2txt-vad-smoke и заберите оттуда result.json.
python3 Scripts/test-dictation.py check "$out/Audio2TXTVAD" "$out/result.json"

Для генерации нужны NumPy и системные голоса macOS Milena и Samantha.
Для сверки достаточно стандартной библиотеки Python и исходной папки.
"""
import argparse
import hashlib
import json
import re
import subprocess
import tempfile
import wave
from pathlib import Path


RATE = 16_000
CASES = {"silence", "noise", "okay-en", "okay-ru", "phrase", "noise-last", "noise-first", "dictionary"}
BOUNDARY_MS = 19_000


def generate(folder):
    import numpy as np

    def say(voice, text, quiet=False):
        # Вывод сразу в PCM. Не меняем громкость Mac и не используем сеть.
        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch) / "word.wav"
            subprocess.run(["say", "-v", voice, "-o", str(path),
                            "--data-format=LEI16@16000", text], check=True)
            with wave.open(str(path)) as audio:
                if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (RATE, 1, 2):
                    raise ValueError(f"Неожиданный формат речи {voice}")
                pcm = np.frombuffer(audio.readframes(audio.getnframes()), dtype="<i2").astype(np.float32)
        pcm /= 32768
        if quiet:
            # Уровень короткой реплики совпадает с macOS DictationVADSmoke.py.
            pcm *= 0.008 / np.sqrt(np.mean(pcm * pcm))
        return pcm

    # Тот же шум, на котором GigaAM без детектора возвращал ложное «Okay».
    noise = np.random.default_rng(42).normal(0, 0.009, RATE).astype(np.float32)
    phrase = say("Milena", "Это проверка диктовки.")
    # При 20 с диктовка ищет паузу с 18-й секунды. Перед фразой
    # оставляем 400 мс тишины с серединой на 19 с. Второй блок
    # захватит 1,5 с контекста и должен сохранить исходный таймкод.
    boundary = BOUNDARY_MS * RATE // 1000
    noise_end = boundary - RATE // 5
    samples = {
        "silence": np.zeros(RATE, dtype=np.float32),
        "noise": noise,
        "okay-en": say("Samantha", "Okay", quiet=True),
        "okay-ru": say("Milena", "Окей", quiet=True),
        "phrase": phrase,
        "dictionary": say("Milena", "Открой Трелио и найди задачу."),
        "noise-last": np.concatenate((np.pad(phrase, (0, boundary - len(phrase))), np.tile(noise, 6))),
        "noise-first": np.concatenate((np.resize(noise, noise_end), np.zeros(2 * RATE // 5),
                                       phrase, np.zeros(6 * RATE))),
    }
    folder.mkdir(parents=True, exist_ok=True)
    manifest = {}
    for name, pcm in samples.items():
        path = folder / f"vad-{name}.wav"
        with wave.open(str(path), "wb") as audio:
            audio.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
            audio.writeframes(np.clip(np.rint(pcm * 32768), -32768, 32767).astype("<i2").tobytes())
        manifest[name] = hashlib.sha256(path.read_bytes()).hexdigest()
    (folder / "fixtures.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Готово {len(manifest)} WAV в {folder}")


def check(folder, result):
    report = json.loads(result.read_text())
    manifest = json.loads((folder / "fixtures.json").read_text())
    samples = report["samples"]
    errors = [f"{name} — {reason}" for name, reason in report["errors"].items()]
    if set(samples) != CASES or set(manifest) != CASES:
        errors.append("Нужны все записи в манифесте и отчёте")
    for name in sorted(CASES & samples.keys() & manifest.keys()):
        sample = samples[name]
        source = folder / f"vad-{name}.wav"
        if sample["sha256"] != manifest[name] or hashlib.sha256(source.read_bytes()).hexdigest() != manifest[name]:
            errors.append(f"{name} — обработан другой WAV")
        with wave.open(str(source)) as audio:
            duration = round(audio.getnframes() * 1000 / audio.getframerate())
        cues = sample["dictation"]["cues"]
        if any(c.get("speaker") is not None or not 0 <= c["start"] < c["end"] <= duration for c in cues):
            errors.append(f"{name} — неверные метки времени или говорящих")
        text = " ".join(c["text"] for c in cues)
        words = re.findall(r"\w+", text.lower())
        print(f"{name} — {text or 'без текста'}")
        if name in {"silence", "noise"}:
            if cues:
                errors.append(f"{name} — ложная речь")
        elif name == "dictionary":
            if "Трелио" not in re.findall(r"\w+", text):
                errors.append("dictionary — подсказка и точное написание не сработали")
            separated = " ".join(c["text"] for c in sample.get("diarized", {}).get("cues", []))
            if "Трелио" not in re.findall(r"\w+", separated):
                errors.append("dictionary — словарь не сработал с разделением по говорящим")
        elif name.startswith("okay-"):
            # Разрешаем транслитерацию настоящего слова и пунктуацию.
            if words not in (["okay"], ["окей"], ["ok"], ["ок"]):
                errors.append(f"{name} — пропало или исказилось короткое слово")
        else:
            if words != ["это", "проверка", "диктовки"]:
                errors.append(f"{name} — потеря слов или лишний текст на шуме")
            if name == "noise-first" and any(c["start"] < BOUNDARY_MS for c in cues):
                errors.append("noise-first — сдвиг таймкода после отброшенного шума")
            if name == "noise-last" and any(c["end"] > BOUNDARY_MS for c in cues):
                errors.append("noise-last — речь появилась в шумовом хвосте")
        if name in {"okay-en", "okay-ru", "phrase", "dictionary"} and sample["dictation"] != sample.get("regular"):
            errors.append(f"{name} — текст или время отличаются от обычного режима")
    if errors:
        raise SystemExit("\n".join(errors))
    print("Все восемь проверок диктовки и четыре сравнения обычной расшифровки пройдены.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("generate").add_argument("folder", type=Path)
    verify = actions.add_parser("check")
    verify.add_argument("folder", type=Path)
    verify.add_argument("result", type=Path)
    args = parser.parse_args()
    if args.action == "generate":
        generate(args.folder)
    else:
        check(args.folder, args.result)
