"""One resident GigaAM worker. The private pipe carries PCM, never file paths."""
import base64
import json
import os
import platform
import subprocess
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import sherpa_onnx

# Isolated Python ignores the script directory as an import path. Resolve
# helpers from the same signed bundle directory as the dictation worker.
sys.path.insert(0, str(Path(__file__).resolve().parent))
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


def coreml_helper():
    # The shared Windows worker and Intel builds use the same CPU code.
    if (sys.platform != "darwin" or platform.machine() != "arm64"
            or os.environ.get("AUDIO2TXT_ENCODER") == "cpu"):
        return None
    contents = Path(__file__).resolve().parents[2]
    if (contents / "Resources/CoreML/phrase-encoder.onnx").is_file():
        return contents / "MacOS/Audio2TXT"
    return None


class Decoder:
    """Keep the same Python CPU recognizer and stitcher on both platforms."""

    def __init__(self, root):
        self.root = root
        self.hints = ()
        self.cpu = None
        self.child = None
        self.try_metal = False
        self.configured = False
        self.helper = coreml_helper()

    def configure(self, hints):
        if self.configured and hints == self.hints:
            self.try_metal = self.child is not None
            return
        self.close()
        self.cpu = None
        self.hints = hints
        if self.helper:
            try:
                self.child = subprocess.Popen([self.helper, "--dictation-encoder", self.root],
                                              stdin=subprocess.PIPE, stdout=subprocess.PIPE)
                self.send("\n".join(hints).encode("utf-8"))
            except OSError:
                self.close()
        self.try_metal = self.child is not None
        # Prep the usual CPU model while the native helper builds its Metal
        # pipelines. The first phrase can finish even if Metal is still cold.
        if not self.try_metal or os.environ.get("AUDIO2TXT_ENCODER") != "metal":
            self.cpu = configured_recognizer(self.root, hints)
        self.configured = True

    def close(self):
        if self.child:
            # EOF closes the recognizer and its weights, including on quit
            # or when a different dictionary starts a new worker session.
            try:
                self.child.stdin.close()
            except BrokenPipeError:
                pass
            self.child.stdout.close()
            self.child.wait()
            self.child = None

    def send(self, data):
        self.child.stdin.write(base64.b64encode(data) + b"\n")
        self.child.stdin.flush()

    def decode(self, samples):
        if self.try_metal:
            try:
                self.send(samples.tobytes())
                line = self.child.stdout.readline().strip()
                if line and line != b"null":
                    result = SimpleNamespace(**json.loads(base64.b64decode(line)))
                    # Keep the CPU model only while using it. Both engines
                    # remain governed by the existing dictation unload timer.
                    self.cpu = None
                    return result
                if not line:
                    self.close()
            except (OSError, ValueError):
                self.close()
            # Metal can be reconsidered at the next gesture. A CPU decision
            # stays in force across every overlapping block of this one.
            self.try_metal = False
        # Retry only the ASR part on CPU. VAD and overlap handling have not
        # consumed the block yet, so a failed acceleration cannot duplicate it.
        if self.cpu is None:
            self.cpu = configured_recognizer(self.root, self.hints)
        if os.environ.get("AUDIO2TXT_ENCODER_REPORT") == "1":
            print("GigaAM encoder: CPU", file=sys.stderr, flush=True)
        stream = self.cpu.create_stream()
        stream.accept_waveform(RATE, samples)
        self.cpu.decode_stream(stream)
        return stream.result


def run(root):
    decoder = Decoder(root)
    try:
        run_session(decoder)
    finally:
        decoder.close()


def run_session(decoder):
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
            decoder.configure(hint_lines(settings.get("hints", "")))
            stitcher = DictationStitcher()
            spelling = Spelling(settings.get("spelling", ""))
            reply(ready=True)
            continue
        if not decoder.configured:
            decoder.configure(())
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
            result = decoder.decode(samples)
        # A noise-only final chunk can still commit words carried forward
        # from a previous decode, so it must also reach the stitcher.
        stable = stitcher.append(result, frames, leading, trailing)
        reply(text=spelling.append(stable, final=trailing == 0))


if __name__ == "__main__":
    try:
        run(Path(sys.argv[1]))
    except Exception:
        # Model errors must never write decoded words or captured audio to logs.
        reply(error="Не удалось загрузить модель или распознать диктовку.")
        sys.exit(1)
