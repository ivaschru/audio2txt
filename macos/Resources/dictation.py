"""One resident GigaAM worker. The private pipe carries PCM, never file paths."""
import base64
import json
import sys
from pathlib import Path

import numpy as np
import sherpa_onnx

RATE = 16000
MINIMUM = RATE // 4
VAD_WINDOW = 512


def recognizer(root):
    # Keep the same GigaAM-v4 weights and Sherpa settings as local file ASR.
    # No diarization model, subprocess or network access is needed here.
    return sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=str(root / "encoder.int8.onnx"), decoder=str(root / "decoder.onnx"),
        joiner=str(root / "joiner.onnx"), tokens=str(root / "tokens.txt"),
        sample_rate=RATE, feature_dim=64, num_threads=1, model_type="nemo_transducer",
    )


def speech_detector(path):
    # The preview uses the tested 16 kHz export and keeps the short onset
    # threshold that let quiet one-word answers through the synthetic test.
    config = sherpa_onnx.VadModelConfig()
    config.sample_rate = RATE
    config.num_threads = 1
    config.silero_vad.model = str(path)
    config.silero_vad.window_size = VAD_WINDOW
    config.silero_vad.threshold = 0.5
    config.silero_vad.min_speech_duration = 0.08
    config.silero_vad.min_silence_duration = 0.2
    return sherpa_onnx.VoiceActivityDetector(config, buffer_size_in_seconds=30)


def contains_speech(detector, samples):
    # Each PCM message is an independent phrase candidate. Reset the model
    # and its pending spans before evaluating it so a previous utterance
    # cannot cause the next noise-only message to pass the gate.
    detector.reset()
    remainder = -len(samples) % VAD_WINDOW
    padded = np.pad(samples, (0, remainder)) if remainder else samples
    for start in range(0, len(padded), VAD_WINDOW):
        detector.accept_waveform(padded[start:start + VAD_WINDOW])
    # The user's key release can end the phrase before its trailing pause.
    detector.flush()
    return not detector.empty()


def reply(**fields):
    print(json.dumps(fields, ensure_ascii=False), flush=True)


def run(root):
    model = recognizer(root)
    # The signed preview includes the detector next to this worker. Other
    # build configurations continue to use just the installed GigaAM model.
    vad_path = Path(__file__).with_name("silero_vad.onnx")
    detector = speech_detector(vad_path) if vad_path.is_file() else None
    reply(ready=True)
    for line in sys.stdin.buffer:
        # Each finalized utterance gets its own stream. Dropping every stream
        # keeps the worker's retained memory independent of past dictations.
        samples = np.frombuffer(base64.b64decode(line), dtype="<f4")
        if detector is not None and not contains_speech(detector, samples):
            reply(text="")
            continue
        # Silero classifies the chunk. GigaAM still receives the original
        # samples, including the context on both sides of detected speech.
        if len(samples) < MINIMUM:
            samples = np.pad(samples, (0, MINIMUM - len(samples)))
        stream = model.create_stream()
        stream.accept_waveform(RATE, samples)
        model.decode_stream(stream)
        reply(text=stream.result.text.strip())


if __name__ == "__main__":
    try:
        run(Path(sys.argv[1]))
    except Exception:
        # Model errors must never write decoded words or captured audio to logs.
        reply(error="Не удалось загрузить модель или распознать диктовку.")
        sys.exit(1)
