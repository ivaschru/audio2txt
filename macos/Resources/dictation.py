"""One resident GigaAM worker. The private pipe carries PCM, never file paths."""
import base64
import json
import sys
import tempfile
from pathlib import Path

# В режиме -I каталог скрипта отсутствует в sys.path. До первого импорта
# Sherpa выбираем версию из приложения. У прежних пользователей в окружении
# осталась старая библиотека. Её не обновляем и не удаляем при запуске.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import numpy as np
import sherpa_onnx
from dictation_dictionary import Spelling, hint_lines
from dictation_stitch import RATE, DictationStitcher

MINIMUM = RATE // 4
VAD_WINDOW = 512
VAD_TARGET_RMS = 0.032  # About -30 dBFS, for detection only.


def recognizer(root, hotwords=""):
    # Keep the same GigaAM-v4 weights and Sherpa settings as local file ASR.
    # No diarization model, subprocess or network access is needed here.
    return sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=str(root / "encoder.int8.onnx"), decoder=str(root / "decoder.onnx"),
        joiner=str(root / "joiner.onnx"), tokens=str(root / "tokens.txt"),
        sample_rate=RATE, feature_dim=64, num_threads=1, model_type="nemo_transducer",
        **({"decoding_method": "modified_beam_search", "modeling_unit": "bpe",
            "bpe_vocab": str(Path(__file__).with_name("bpe.vocab")),
            "hotwords_file": hotwords, "hotwords_score": 1.5} if hotwords else {}),
    )


def configured_recognizer(root, hints):
    if not hints:
        return recognizer(root)
    # Sherpa reads the context graph at construction time. On Windows the
    # writer must close its handle before native code opens the same file.
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "hints.txt"
        path.write_text("\n".join(hints) + "\n", encoding="utf-8")
        return recognizer(root, str(path))


def speech_detector(path):
    # Brief answers can end well before the usual 250 ms minimum. A slightly
    # lower confidence threshold also preserves more words over background noise.
    config = sherpa_onnx.VadModelConfig()
    config.sample_rate = RATE
    config.num_threads = 1
    config.silero_vad.model = str(path)
    config.silero_vad.window_size = VAD_WINDOW
    config.silero_vad.threshold = 0.4
    config.silero_vad.min_speech_duration = 0.08
    config.silero_vad.min_silence_duration = 0.2
    return sherpa_onnx.VoiceActivityDetector(config, buffer_size_in_seconds=30)


def contains_speech(detector, samples):
    # Each PCM message is an independent phrase candidate. Reset the model
    # and its pending spans before evaluating it so a previous utterance
    # cannot cause the next noise-only message to pass the gate.
    detector.reset()
    # Quiet one-word replies such as «да» can trigger the microphone input
    # yet be missed by Silero. Lift only the detector's copy, limiting gain
    # by its largest peak. The read-only PCM for GigaAM stays unchanged.
    rms = np.sqrt(np.mean(samples * samples))
    if 0 < rms < VAD_TARGET_RMS:
        samples = samples * min(VAD_TARGET_RMS / rms, 1.0 / np.max(np.abs(samples)))

    remainder = -len(samples) % VAD_WINDOW
    padded = np.pad(samples, (0, remainder)) if remainder else samples
    for start in range(0, len(padded), VAD_WINDOW):
        detector.accept_waveform(padded[start:start + VAD_WINDOW])
        # A single complete speech segment qualifies the entire chunk.
        if not detector.empty():
            return True
    # The user's key release can end the phrase before its trailing pause.
    detector.flush()
    return not detector.empty()


def reply(**fields):
    print(json.dumps(fields, ensure_ascii=False), flush=True)


def format_phrase(raw, root):
    # Редактор нужен только после остановки. При отказе модели сохраняем
    # результат GigaAM вместе с точным написанием, не выводя диктовку в лог.
    try:
        from format_phrase import format_phrase as format_local
        return format_local(raw, root / "editor-v11.onnx")
    except Exception:
        return raw


def run(root):
    smart = False
    fragments = []
    sys.path.insert(0, str(Path(__file__).with_name("Editor")))
    model = None
    hints = ()
    spelling = Spelling("")
    detector = speech_detector(Path(__file__).with_name("silero_vad.onnx"))
    stitcher = DictationStitcher()
    reply(ready=True)
    for line in sys.stdin.buffer:
        # Each finalized utterance gets its own stream. Dropping every stream
        # keeps the worker's retained memory independent of past dictations.
        request = json.loads(line)
        if "start" in request:
            settings = request["start"]
            fragments.clear()
            smart = settings.get("smart", False)
            hints_text = settings.get("hints", "")
            requested = hint_lines(hints_text)
            if model is None or requested != hints:
                # Release the old ONNX sessions before opening new ones.
                model = None
                model = configured_recognizer(root, requested)
                hints = requested
            # Sherpa's hints are lowercased. Keep the original spelling for
            # the join even if only capitalization changed between sessions.
            stitcher = DictationStitcher(hints_text)
            spelling = Spelling(settings.get("spelling", ""))
            reply(ready=True)
            continue
        if model is None:
            model = recognizer(root)
        samples = np.frombuffer(base64.b64decode(request['pcm']), dtype="<f4")
        frames = len(samples)
        leading, trailing = request['leadingOverlap'], request['trailingOverlap']
        result = None
        # When key-up immediately follows a forced cut, this request contains
        # only previously decoded context. Flush the pending tail as-is;
        # decoding it again would discard the context from before the overlap.
        has_new_audio = frames > leading
        if has_new_audio and contains_speech(detector, samples):
            # Silero classifies the chunk. GigaAM receives the original
            # samples, including the context on both sides of the boundary.
            if frames < MINIMUM:
                samples = np.pad(samples, (0, MINIMUM - frames))
            stream = model.create_stream()
            stream.accept_waveform(RATE, samples)
            model.decode_stream(stream)
            result = stream.result
        # A noise-only final chunk can still commit words carried forward
        # from a previous decode, so it must also reach the stitcher.
        stable = stitcher.append(result, frames, leading, trailing)
        text = spelling.append(stable, final=trailing == 0)
        if smart:
            # Стык может проходить посередине оговорки или списка. Буфер
            # принадлежит одной диктовке, даже если процесс переживёт отмену.
            fragments.append(text)
            if trailing:
                reply(text="")
                continue
            text = format_phrase("".join(fragments), root)
            fragments.clear()
        reply(text=text)


if __name__ == "__main__":
    try:
        run(Path(sys.argv[1]))
    except Exception:
        # Model errors must never write decoded words or captured audio to logs.
        reply(error="Не удалось загрузить модель или распознать диктовку.")
        sys.exit(1)
