#!/usr/bin/env python3
"""Compare real app entry points on local audio. Prints metrics, never text."""
import argparse
import base64
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import time


def settings(cpu, backend="metal"):
    env = dict(os.environ, AUDIO2TXT_ENCODER_REPORT="1")
    env["AUDIO2TXT_ENCODER"] = "cpu" if cpu else backend
    return env


def backend_counts(log):
    return {kind: log.count(f"GigaAM encoder: {kind}") for kind in ("CPU", "Metal")}


def transcription(executable, models, audio, cpu, speakers):
    # One production transcription job per process. This time includes
    # model loading, audio decoding, diarization and result assembly.
    command = ["/usr/bin/time", "-l", executable, "--transcribe-local", models, audio]
    if not speakers:
        command.append("--no-speakers")
    start = time.perf_counter()
    completed = subprocess.run(command, env=settings(cpu), capture_output=True, check=True, timeout=360)
    elapsed = time.perf_counter() - start
    log = completed.stderr.decode(errors="replace")
    rss = re.search(r"(\d+)\s+maximum resident set size", log)
    return json.loads(completed.stdout), {
        "seconds": round(elapsed, 3),
        "appPeakMiB": round(int(rss[1]) / 2**20, 1) if rss else None,
        "blocks": backend_counts(log),
    }


def canonical_cues(document):
    # Speaker IDs are allocated per job. Number each speaker at their first
    # occurrence before comparing. A missing label stays missing.
    ids = {}
    cues = document.get("cues", document.get("segments"))
    if cues is None:
        raise ValueError("No transcript cue list")
    return [(cue["text"], cue["start"], cue["end"],
             None if (speaker := cue.get("speaker")) is None
             else ids.setdefault(speaker, len(ids) + 1)) for cue in cues]


def compare_cues(cpu, accelerated):
    before, after = canonical_cues(cpu), canonical_cues(accelerated)
    if not before:
        raise ValueError("The CPU fixture did not produce speech")
    lengths = len(before) == len(after)
    return {
        "sameText": [row[0] for row in before] == [row[0] for row in after],
        "sameTimes": [row[1:3] for row in before] == [row[1:3] for row in after],
        "sameSpeakers": [row[3] for row in before] == [row[3] for row in after],
        "maxTimeDeltaMs": max((abs(a - b) for x, y in zip(before, after)
                              for a, b in zip(x[1:3], y[1:3])), default=0) if lengths else None,
        "cues": [len(before), len(after)],
        "speakers": [len({row[3] for row in rows if row[3] is not None})
                     for rows in (before, after)],
    }


def dictation(bundle, models, audio, cpu, repeat, hints, spelling, *, backend="metal"):
    pcm = subprocess.run(["ffmpeg", "-v", "error", "-i", audio,
                          "-ar", "16000", "-ac", "1", "-f", "f32le", "-"],
                         capture_output=True, check=True, timeout=60).stdout
    # Reproduce the worker message boundaries of a forced cut during
    # continuous speech. Each side sees the same three seconds of context.
    frame_bytes = 4
    overlap = 3 * 16_000
    chunk_bytes = int(21.5 * 16_000) * frame_bytes
    begin, leading, messages = 0, 0, []
    while begin < len(pcm):
        end = min(begin + chunk_bytes, len(pcm))
        trailing = overlap if end < len(pcm) else 0
        messages.append({"pcm": base64.b64encode(pcm[begin:end]).decode(),
                         "leadingOverlap": leading, "trailingOverlap": trailing})
        begin, leading = end - trailing * frame_bytes, trailing
    script = bundle / "Contents/Resources/Dictation/dictation.py"
    with tempfile.TemporaryFile() as diagnostics, subprocess.Popen(
        [models / "python/bin/python", "-I", "-B", script, models],
        env=settings(cpu, backend), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=diagnostics,
    ) as worker:
        def response():
            return json.loads(worker.stdout.readline())

        def exchange(value):
            worker.stdin.write(json.dumps(value).encode() + b"\n")
            worker.stdin.flush()
            return response()

        start_message = {"start": {"hints": hints, "spelling": spelling}}
        try:
            assert response()["ready"]
            times, texts, warmup = [], [], None
            for _ in range(repeat):
                tick = time.perf_counter()
                assert exchange(start_message)["ready"]
                if warmup is None:
                    warmup = time.perf_counter() - tick
                tick = time.perf_counter()
                texts.append([exchange(message)["text"] for message in messages])
                times.append(time.perf_counter() - tick)
            worker.stdin.close()
            if worker.wait(timeout=20):
                raise RuntimeError("Dictation worker failed")
        finally:
            if worker.poll() is None:
                worker.terminate()
        diagnostics.seek(0)
        return texts, {
            "prepareSeconds": round(warmup, 3),
            "firstSeconds": round(times[0], 3),
            "warmMedianSeconds": round(statistics.median(times[1:]), 3) if repeat > 1 else None,
            "blocks": backend_counts(diagnostics.read().decode(errors="replace")),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("models", type=Path)
    parser.add_argument("audio", type=Path, nargs="+")
    parser.add_argument("--dictation", action="store_true")
    parser.add_argument("--no-speakers", action="store_true")
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--hints", default="")
    parser.add_argument("--spelling", default="")
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be at least 1")
    executable = args.bundle / "Contents/MacOS/Audio2TXT"
    matches = True
    for audio in args.audio:
        if args.dictation:
            options = (args.repeat, args.hints, args.spelling)
            cpu, cpu_stats = dictation(args.bundle, args.models, audio, True, *options)
            coreml, coreml_stats = dictation(args.bundle, args.models, audio, False, *options)
            # Dictation may choose punctuation and capitalization. Still
            # require the same words in order and report strict equality.
            def words(runs):
                return [re.findall(r"[^\W_]+", " ".join(chunks).casefold()) for chunks in runs]
            baseline = words(cpu)
            parity = {"sameText": cpu == coreml, "sameWords": bool(baseline[0]) and baseline == words(coreml)}
        else:
            cpu, cpu_stats = transcription(executable, args.models, audio, True, not args.no_speakers)
            coreml, coreml_stats = transcription(executable, args.models, audio, False, not args.no_speakers)
            parity = compare_cues(cpu, coreml)
        actual = bool(cpu_stats["blocks"]["CPU"] and coreml_stats["blocks"]["Metal"]
                      and not coreml_stats["blocks"]["CPU"])
        matches &= actual and (parity["sameWords"] if args.dictation else
                               all(ok for k, ok in parity.items() if k.startswith("same")))
        print(json.dumps({"file": audio.name, **parity, "allBlocksAccelerated": actual,
                          "cpu": cpu_stats, "coreml": coreml_stats}, ensure_ascii=False), flush=True)
    return 0 if matches else 1


if __name__ == "__main__":
    raise SystemExit(main())
