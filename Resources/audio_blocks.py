"""Split normalized 16 kHz PCM for either GigaAM-v4 runtime."""
import numpy as np

RATE = 16000


def blocks(audio):
    """Cut near a quiet frame and preserve each block's absolute offset."""
    total = audio.getnframes()
    while audio.tell() < total:
        start = audio.tell()
        block = np.frombuffer(audio.readframes(22 * RATE), dtype="<i2")
        if len(block) == 22 * RATE and audio.tell() < total:
            search = block[16 * RATE:].astype(np.float32).reshape(-1, 320)
            quiet = int(np.argmin(np.mean(np.abs(search), axis=1)))
            end = 16 * RATE + (quiet + 1) * 320
            audio.setpos(start + end)
            block = block[:end]
        if np.any(block):
            yield start / RATE, block


def waveform(samples):
    data = samples.astype(np.float32) / 32768
    floor = RATE // 4
    return np.pad(data, (0, floor - len(data))) if len(data) < floor else data
