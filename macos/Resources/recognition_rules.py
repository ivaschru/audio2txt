"""Shared integer-millisecond transcription rules of Audio2TXT, revision 1."""

import math
import unicodedata


def milliseconds(seconds):
    # Match the browser's Math.round for the nonnegative source timeline.
    return math.floor(max(0, seconds) * 1000 + 0.5)


def timed_words(result, begin, end):
    """Use the extent of speech tokens without extending it to delayed punctuation."""
    if not result.tokens or len(result.tokens) != len(result.timestamps):
        return []
    output = []
    boundary = True
    for token, timestamp in zip(result.tokens, result.timestamps):
        if not math.isfinite(timestamp):
            return []
        text = token.strip()
        if not text:
            boundary = boundary or bool(token)
            continue
        start = min(end - 1, begin + milliseconds(timestamp))
        stop = min(end, start + 40)
        if boundary or token[0].isspace():
            output.append({"text": text, "start": start, "end": stop})
        else:
            word = output[-1]
            word["text"] += text
            if any(not unicodedata.category(char).startswith("P") for char in text):
                word["end"] = max(word["end"], stop)
        boundary = token[-1].isspace()
    if " ".join(word["text"] for word in output).split() != result.text.split():
        return []
    return output


def block_cue(result, begin, end):
    """Recover the text and clamp token bounds to the unpadded source block."""
    if end <= begin or not (text := result.text.strip()):
        return None
    stamps = result.timestamps
    first = stamps[0] if stamps else None
    last = stamps[-1] if stamps else None
    start = min(end - 1, begin + milliseconds(first)) if first is not None and math.isfinite(first) else begin
    stop = min(end, begin + milliseconds(last) + 40) if last is not None and math.isfinite(last) else end
    return {"text": text, "start": start, "end": max(start + 1, stop)}


def speaker_document(words, turns, duration):
    """Assemble identical source words irrespective of the diarization backend."""
    cues = []
    speakers = {}
    turns = sorted(turns)
    active = []
    next_turn = 0
    previous_end = 0
    for word in words:
        if duration <= 0 or word["start"] >= duration:
            continue
        start = max(0, word["start"])
        end = min(duration, max(start + 1, word["end"]))
        # The 40 ms floor is used only for attribution, not exported bounds.
        comparison_end = max(end, start + 40)
        while next_turn < len(turns) and turns[next_turn][0] < comparison_end:
            active.append(turns[next_turn])
            next_turn += 1
        active = [turn for turn in active if turn[1] > start]
        coverage = {}
        covered_until = {}
        for turn_start, turn_end, speaker in active:
            left = max(start, turn_start, covered_until.get(speaker, start))
            right = min(comparison_end, turn_end)
            if right > left:
                coverage[speaker] = coverage.get(speaker, 0) + right - left
                covered_until[speaker] = right
        candidates = sorted(coverage, key=coverage.get, reverse=True)
        label = None
        if candidates:
            first = coverage[candidates[0]]
            required = 55 * (comparison_end - start)
            if len(candidates) == 1:
                required = min(required, 4000)
            if first * 100 >= required and (len(candidates) == 1 or coverage[candidates[1]] * 5 < first * 3):
                label = str(candidates[0])
                speakers[label] = f"Говорящий {label}"
        if (not cues or cues[-1]["speaker"] != label or start - previous_end > 3000
                or end - cues[-1]["start"] > 15000 or len(cues[-1]["text"]) > 240):
            cues.append({"start": start, "end": end, "speaker": label, "text": word["text"]})
        else:
            cues[-1]["text"] += " " + word["text"]
            cues[-1]["end"] = max(cues[-1]["end"], end)
        previous_end = end
    return {"speakers": speakers, "cues": cues}


def assemble_segments(segments, turns, duration, *, distinguish_speakers=True):
    # Without diarization the browser presents a timed cue per ASR block.
    # With diarization all words (including unlabeled speech) are assembled.
    def original_ms(cue):
        return {"text": cue["text"], "start": milliseconds(cue["start"]),
                "end": milliseconds(cue["end"])}

    if not distinguish_speakers:
        document = {"speakers": {}, "cues": []}
        for segment in segments:
            cue = original_ms(segment)
            if cue["start"] < duration:
                cue["end"] = min(duration, max(cue["start"] + 1, cue["end"]))
                document["cues"].append({**cue, "speaker": None})
        return document
    words = (original_ms(word) for segment in segments for word in (segment["words"] or [segment]))
    intervals = [(milliseconds(start), milliseconds(end), label) for start, end, label in turns]
    return speaker_document(words, intervals, duration)
