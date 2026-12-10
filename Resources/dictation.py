"""One resident GigaAM worker. The private pipe carries PCM, never file paths."""
import base64
import json
import sys
from pathlib import Path

import numpy as np
import sherpa_onnx

RATE = 16000
MINIMUM = RATE // 4


def recognizer(root):
    # Keep the same GigaAM-v4 weights and Sherpa settings as local file ASR.
    # No diarization model, subprocess or network access is needed here.
    return sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=str(root / "encoder.int8.onnx"), decoder=str(root / "decoder.onnx"),
        joiner=str(root / "joiner.onnx"), tokens=str(root / "tokens.txt"),
        sample_rate=RATE, feature_dim=64, num_threads=1, model_type="nemo_transducer",
    )


def reply(**fields):
    print(json.dumps(fields, ensure_ascii=False), flush=True)


def run(root):
    model = recognizer(root)
    reply(ready=True)
    for line in sys.stdin.buffer:
        # Each finalized utterance gets its own stream. Dropping every stream
        # keeps the worker's retained memory independent of past dictations.
        samples = np.frombuffer(base64.b64decode(line), dtype="<f4")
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
