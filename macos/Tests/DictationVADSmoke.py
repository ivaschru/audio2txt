"""Test bundled VAD and dictation backend routing without GigaAM or the mic."""
import base64
import io
import os
import subprocess
import sys
import tempfile
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import numpy as np

app = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "dist/Audio2TXT.app"
bundle = app / "Contents/Resources/Dictation"
sys.path.insert(0, str(bundle))
import dictation
from dictation import Decoder, RATE, contains_speech, speech_detector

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


# The helper reports readiness by returning a "null" block while its GPU
# pipelines load. A subsequent chunk with overlap must use the same CPU
# decoder. Start a new gesture to use Metal, then test a GPU failure.
metal_reply = base64.b64encode(b'{"text":"Metal"}') + b"\n"
helper = Mock(stdin=io.BytesIO(), stdout=io.BytesIO(b"null\n" + metal_reply + b"null\n"))
cpu = Mock()
cpu.create_stream.return_value.result = SimpleNamespace(text="CPU")
with patch.dict(os.environ, {"AUDIO2TXT_ENCODER": "auto"}), \
        patch.object(dictation, "coreml_helper", return_value=Path("Audio2TXT")), \
        patch.object(dictation.subprocess, "Popen", return_value=helper), \
        patch.object(dictation, "configured_recognizer", return_value=cpu) as load_cpu:
    decoder = Decoder(Path("unused"))
    hints = ("проверка",)
    decoder.configure(hints)
    assert decoder.decode(quiet).text == "CPU"
    writes = helper.stdin.getvalue()
    assert decoder.decode(quiet).text == "CPU"
    assert helper.stdin.getvalue() == writes

    decoder.configure(hints)
    assert decoder.decode(quiet).text == "Metal"
    assert decoder.cpu is None
    assert decoder.decode(quiet).text == "CPU"
    writes = helper.stdin.getvalue()
    assert decoder.decode(quiet).text == "CPU"
    assert helper.stdin.getvalue() == writes
    assert load_cpu.call_count == 2
    assert cpu.decode_stream.call_count == 4
    for call in cpu.create_stream.return_value.accept_waveform.call_args_list:
        assert call.args[0] == RATE and call.args[1] is quiet
    decoder.close()
    helper.wait.assert_called_once()
print("Dictation CPU and Metal routing smoke passed.")
