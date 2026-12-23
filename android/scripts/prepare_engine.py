"""Build-time vendor step. Ship immutable JS/WASM, never download executable code from the app."""
import hashlib
import os
from pathlib import Path
import shutil
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
SHERPA = (ROOT.parent / "shared/transcription/sherpa.version").read_text().strip()
OUT = ROOT / "app/build/generated/portable/engine"
NATIVE = ROOT / "app/build/generated/sherpa/sherpa-onnx.aar"
BASE = "https://audio2txt.ru/audio/local-assets/portable-v2/"
SPECIAL = {
    "sherpa-onnx.aar": f"https://github.com/k2-fsa/sherpa-onnx/releases/download/v{SHERPA}/sherpa-onnx-static-link-onnxruntime-{SHERPA}.aar",
    "silero_vad.onnx": "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx",
    "ort.wasm.min.mjs": "https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/ort.wasm.min.mjs",
}
# Optional read-only mirrors speed up development alongside the other clients.
# No mirror is trusted without the same postcondition as a fresh download.
MIRRORS = [Path(p) for p in os.getenv("AUDIO2TXT_ENGINE_MIRRORS", "").split(os.pathsep) if p]


def digest(item):
    hasher = hashlib.sha256()
    with item.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def prepare(relative, expected, target=None):
    if target is None:
        target = OUT / relative
    if target.is_file() and digest(target) == expected:
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as temp:
        candidate = Path(temp) / "download"
        for mirror in MIRRORS:
            local = mirror / relative
            if local.is_file() and digest(local) == expected:
                shutil.copyfile(local, candidate)
                break
        else:
            url = SPECIAL.get(relative, BASE + relative)
            print("Preparing", relative, flush=True)
            with urllib.request.urlopen(url, timeout=90) as source, candidate.open("wb") as stream:
                shutil.copyfileobj(source, stream)
            # portable-v2 uses relative imports. The Apple reference from build 27
            # uses the fixed origin path served by Android's private interceptor.
            # Only these two static imports may differ. The final SHA checks the
            # entire worker including the overlap and alignment algorithms.
            if relative == "diarizer/worker-pcm-v3.js":
                body = candidate.read_bytes()
                for filename in (b"model-cache-v2.js", b"pcm.js"):
                    body = body.replace(b'import"../' + filename, b'import"/audio/local-assets/' + filename)
                candidate.write_bytes(body)
        if digest(candidate) != expected:
            raise RuntimeError(f"Unverified engine component: {relative}. Review the shared contract first.")
        os.replace(candidate, target)


if __name__ == "__main__":
    for line in (ROOT / "scripts/engine.sha256").read_text().splitlines():
        checksum, name = line.split()
        prepare(name, checksum)
    # The single-threaded WASM recognizer cannot spin up SentencePiece.
    # Only jobs with hints use the checked native ASR library instead.
    prepare("sherpa-onnx.aar", "e0f88b189346d5063c5deed55f2e8b01b613921cf96f267aedee0c73a41b15ed", NATIVE)
    shared = ROOT.parent / "shared/transcription"
    for name in ("bpe.vocab", "GigaAM.LICENSE", "dictation.js", "dictation-worker.js", "silero.js"):
        shutil.copyfile(shared / "dictation" / name, OUT / name)
    for name in ("sherpa-onnx.LICENSE.txt", "onnxruntime.LICENSE", "onnxruntime.ThirdPartyNotices.txt"):
        shutil.copyfile(shared / "portable-engine/runtime" / name, OUT / name)
