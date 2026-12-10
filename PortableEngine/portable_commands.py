"""Launch the same inference workers as the browser with local PCM and weights."""
from __future__ import annotations

from pathlib import Path

ASR_MODEL = "f19f6cc"
DIAR_MODEL = "nemotron-353b6f8"


def normalization_command(bundle: Path, source: Path, pcm: Path):
    # The decoder writes a canonical PCM16 WAV directly to the job directory.
    # This avoids retaining a second uncompressed copy for long uploads.
    return [
        str(bundle / "bin" / "node"), str(bundle / "decoder" / "check-portable-normalize.mjs"),
        str(bundle / "decoder" / "ffmpeg-core.js"), str(source), str(pcm), "wav",
    ]


def recognition_command(bundle: Path, pcm: Path, output: Path, *, diarize: bool, model_dir: Path | None = None):
    """Use bundled weights on the server or the checked model cache on Mac."""
    return [
        str(bundle / "bin" / "node"), str(bundle / "check-asr-timing.cjs"),
        str(bundle / "runtime"), str(bundle / "worker.js"),
        str(model_dir if model_dir is not None else bundle / "model" / ASR_MODEL), str(pcm), str(output),
        "speakers" if diarize else "plain",
    ]


def diarization_command(bundle: Path, pcm: Path, recognized: Path, output: Path, *, model_dir: Path | None = None):
    # A separate process releases all ASR memory before the larger batch is
    # handed to Nemotron, matching the browser's two dedicated worker passes.
    return [
        str(bundle / "bin" / "node"), str(bundle / "check-diarizer-timing.mjs"),
        str(bundle / "diarizer" / "worker-pcm-v3.js"),
        str(model_dir if model_dir is not None else bundle / "model" / DIAR_MODEL), str(pcm), str(recognized), str(output),
    ]
