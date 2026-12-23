"""Run the bundled speech detector without downloading GigaAM or using the mic."""
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

import numpy as np

bundle = Path(__file__).resolve().parents[1] / "dist/Audio2TXT.app/Contents/Resources/Dictation"
sys.path.insert(0, str(bundle))
from dictation import RATE, contains_speech, speech_detector, sherpa_onnx

# Тест не устанавливает Sherpa через pip. Проверяем также путь импорта,
# чтобы устаревший пакет из окружения не мог замаскировать ошибку упаковки.
version = Path(__file__).resolve().parents[2] / "shared/transcription/sherpa.version"
assert Path(sherpa_onnx.__file__).parent == bundle / "sherpa_onnx"
assert sherpa_onnx.__version__ == version.read_text().strip()

# Use the packaged graph, not the build cache. A working development copy
# must not hide an app bundle missing the model or the license.
assert (bundle / "silero-LICENSE").is_file()
detector = speech_detector(bundle / "silero_vad.onnx")
noise = np.random.default_rng(42).normal(0, 0.009, RATE).astype(np.float32)
assert not contains_speech(detector, noise)  # GigaAM alone returned "Okay."

# A spoken "Okay" must still pass, even at a low input level. Generate it
# locally so the test needs neither a recording nor a particular user's voice.
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "word.wav"
    subprocess.run(["say", "-o", str(path), "--data-format=LEI16@16000", "Okay"], check=True)
    with wave.open(str(path)) as audio:
        assert (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) == (RATE, 1, 2)
        word = np.frombuffer(audio.readframes(audio.getnframes()), dtype="<i2").astype(np.float32)

quiet = word * (0.008 / np.sqrt(np.mean(word * word)))
original = quiet.copy()
quiet.setflags(write=False)  # Same immutable buffer as a decoded pipe message.
assert contains_speech(detector, quiet)
np.testing.assert_array_equal(quiet, original)

# Exercise early exit on a completed segment, then immediately reuse the
# same detector. The prior utterance must never admit a noise-only chunk.
assert contains_speech(detector, np.pad(quiet, (0, RATE)))
assert not contains_speech(detector, noise)
assert not contains_speech(detector, np.zeros(RATE, dtype=np.float32))
print("Bundled dictation VAD smoke passed.")
