"""Run the GigaAM-v4 RNN-T on CPU with the pinned INT8 ONNX encoder."""
import json
import sys
import wave
from pathlib import Path

from audio_blocks import RATE, blocks, waveform
from recognition_rules import block_cue, milliseconds, timed_words

ENGINES = Path(__file__).resolve().parent / "engines"
MODEL = ENGINES / "giga-onnx"


def seconds(cue):
    return {**cue, "start": cue["start"] / 1000, "end": cue["end"] / 1000}


def words(result, offset, end):
    # Keep the existing server-stage interchange format in seconds.
    return [seconds(word) for word in timed_words(result, milliseconds(offset), milliseconds(end))]


def recognize_blocks(wav_path, model=None, *, hotwords=""):
    # Install this runtime alongside the optional model. PyTorch stays
    # unloaded during the accelerated path and remains available on failure.
    sys.path.insert(0, str(ENGINES / "sherpa-runtime"))
    import sherpa_onnx

    model = MODEL if model is None else model
    recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=str(model / "encoder.int8.onnx"), decoder=str(model / "decoder.onnx"),
        joiner=str(model / "joiner.onnx"), tokens=str(model / "tokens.txt"),
        sample_rate=RATE, feature_dim=64, num_threads=1, model_type="nemo_transducer",
        # Keep the no-hints path byte-for-byte compatible with earlier builds.
        **({"decoding_method": "modified_beam_search", "modeling_unit": "bpe",
            "bpe_vocab": str(Path(__file__).with_name("Dictation") / "bpe.vocab"),
            "hotwords_file": hotwords, "hotwords_score": 1.5} if hotwords else {}),
    )
    segments = []
    with wave.open(str(wav_path), "rb") as audio:
        for offset, samples in blocks(audio):
            stream = recognizer.create_stream()
            stream.accept_waveform(RATE, waveform(samples))
            recognizer.decode_stream(stream)
            result = stream.result
            end = offset + len(samples) / RATE
            cue = block_cue(result, milliseconds(offset), milliseconds(end))
            if cue is not None:
                segments.append({**seconds(cue), "words": words(result, offset, end)})
    return segments


def recognize(wav_path, result_path):
    segments = recognize_blocks(wav_path)
    Path(result_path).write_text(json.dumps(segments, ensure_ascii=False), encoding="utf-8")


if __name__ == "__main__":
    recognize(*sys.argv[1:])
