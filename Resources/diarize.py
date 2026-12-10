"""Feed bounded PCM blocks to NVIDIA's diarization ABI with one speaker cache."""
import ctypes as c
import json
import sys
import wave
from pathlib import Path

import numpy as np

NEMO = Path(__file__).parent / "engines" / "nemo"
RATE = 16000
FRAMES = RATE * 30


class ModelConfig(c.Structure):
    """Layout from the pinned NeMo-Speech.cpp v0.3.0 include/nemo_speech/diar.h."""
    _fields_ = [
        ("size", c.c_size_t),
        ("model_path", c.c_char_p),
        ("gpu", c.c_int32),
        ("preset", c.c_char_p),
        ("chunk_frames", c.c_int32),
        ("right_context_frames", c.c_int32),
        ("left_context_frames", c.c_int32),
        ("fifo_frames", c.c_int32),
        ("spkcache_frames", c.c_int32),
        ("update_period_frames", c.c_int32),
    ]


class Segment(c.Structure):
    _fields_ = [("start_time", c.c_double), ("end_time", c.c_double), ("speaker", c.c_int32)]


def push_recording(audio, send):
    # Skip only digital silence. Keep two seconds at each gap so the model
    # sees the end of the preceding turn. Retain the mapping back to the
    # original recording instead of shifting any spoken word's timestamp.
    ranges = []
    position = elapsed = 0
    in_silence = False
    while data := audio.readframes(FRAMES):
        pcm = np.frombuffer(data, dtype="<i2")
        if np.any(pcm):
            count = len(pcm)
            in_silence = False
        else:
            count = 0 if in_silence else min(len(pcm), 2 * RATE)
            in_silence = True
        if count:
            samples = pcm[:count].astype(np.float32) / 32768
            send(samples)
            if ranges and ranges[-1][2] + ranges[-1][1] - ranges[-1][0] == position:
                start, _, source = ranges[-1]
                ranges[-1] = (start, elapsed + count, source)
            else:
                ranges.append((elapsed, elapsed + count, position))
            elapsed += count
        position += len(pcm)
    return ranges


def restore_timeline(segments, ranges):
    result = []
    for item in segments:
        first = round(item.start_time * RATE)
        last = round(item.end_time * RATE)
        for start, end, source in ranges:
            if start >= last:
                break
            left, right = max(first, start), min(last, end)
            if left < right:
                result.append(((source + left - start) / RATE,
                               (source + right - start) / RATE, item.speaker))
    return sorted(result)


def speaker_turns(wav_path, library, weights):
    api = c.CDLL(str(library))
    handle = c.c_void_p
    model = handle()
    stream = handle()

    def function(name, args, result=c.c_int):
        fn = getattr(api, name)
        fn.argtypes = args
        fn.restype = result
        return fn

    last_error = function("nemo_speech_asr_last_error", [], c.c_char_p)

    def verify(status):
        if status:
            raise RuntimeError(last_error() or b"NeMo diarization failed")

    create = function("nemo_speech_diar_create", [c.POINTER(ModelConfig), c.POINTER(handle)])
    destroy = function("nemo_speech_diar_destroy", [handle], None)
    open_stream = function("nemo_speech_diar_stream_open", [handle, c.POINTER(handle)])
    close_stream = function("nemo_speech_diar_stream_close", [handle], None)
    push = function("nemo_speech_diar_stream_push_f32",
                    [handle, c.POINTER(c.c_float), c.c_size_t, c.c_int32])
    finish = function("nemo_speech_diar_stream_finish", [handle])
    get_segments = function("nemo_speech_diar_segments",
                            [handle, c.c_void_p, c.POINTER(Segment), c.c_size_t, c.POINTER(c.c_size_t)])

    config = ModelConfig(size=c.sizeof(ModelConfig),
                         model_path=bytes(weights),
                         gpu=-1, preset=b"v3-offline", left_context_frames=-1)
    verify(create(c.byref(config), c.byref(model)))
    try:
        verify(open_stream(model, c.byref(stream)))
        try:
            # One stream keeps speaker assignments across the entire recording.
            # The library compacts finalized probabilities on long inputs.
            with wave.open(str(wav_path), "rb") as audio:
                ranges = push_recording(audio, lambda samples: verify(push(
                    stream, samples.ctypes.data_as(c.POINTER(c.c_float)), len(samples), RATE
                )))
            verify(finish(stream))
            count = c.c_size_t()
            verify(get_segments(stream, None, None, 0, c.byref(count)))
            segments = (Segment * count.value)()
            if count.value:
                verify(get_segments(stream, None, segments, count.value, c.byref(count)))
            result = restore_timeline(segments, ranges)
        finally:
            close_stream(stream)
    finally:
        destroy(model)
    return result


def diarize(wav_path, result_path):
    result = speaker_turns(wav_path, NEMO / "lib/libnemo_speech_asr_c.so", NEMO / "Nemotron-3-Diarization.q8_0.gguf")
    Path(result_path).write_text(json.dumps(result), encoding="utf-8")


if __name__ == "__main__":
    diarize(*sys.argv[1:])
