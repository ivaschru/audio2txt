#!/bin/bash
# Capture the real Russian UI from a prebuilt Debug-iphonesimulator app.
# Usage: Scripts/store-screenshots.sh /path/to/Audio2TXT.app /path/to/output
# Requires Xcode, Python 3 and the local macOS Russian voice Milena.
set -euo pipefail

app=${1:?Provide the Debug simulator .app path}
output=${2:?Provide a screenshot directory}
bundle=ru.audio2txt.ios
mkdir -p "$output"

# Every operation uses the ID we just created. Never select "booted", install
# over someone's test app, or change the status bar of another simulator.
# Without an explicit runtime simctl picks the newest compatible installed iOS.
device=$(xcrun simctl create "Audio2TXT Store $$" com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max)
cleanup_store_device() {
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device"
}
trap cleanup_store_device EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

xcrun simctl bootstatus "$device" -b
xcrun simctl status_bar "$device" override --time '9:41' \
    --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 \
    --batteryState charged --batteryLevel 100
xcrun simctl install "$device" "$app"
preview="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents/StorePreview"

# Create only synthetic content inside the disposable app container. Speech is
# rendered locally. The script supplies the corresponding example text, so this
# is a UI fixture, not a measurement of speech or speaker recognition quality.
python3 -B - "$preview" <<'PY'
import json
from datetime import datetime
from pathlib import Path
import subprocess
import sys
import uuid
import wave

root = Path(sys.argv[1])
reference = datetime(2001, 1, 1)  # Swift's default Date Codable epoch.

def entry(title, day, hour, minute, seconds):
    return {
        "id": str(uuid.uuid4()).upper(), "title": title, "duration": seconds,
        "created": (datetime(2026, 12, day, hour, minute) - reference).total_seconds(),
        "cabinet": {}, "jobs": {}, "suppressedCabinet": [],
    }

dialogue = [
    "Где встречаемся в субботу?",
    "У старого маяка. Оттуда пойдём вдоль моря.",
    "До заката успеем?",
    "Да, если выйдем в четыре. Я ещё хочу заглянуть на пристань.",
    "Тогда я возьму фотоаппарат.",
    "Отлично! А на обратном пути зайдём в кофейню у парка.",
]
walk = entry("Прогулка у моря", 12, 9, 15, 0)
folder = root / walk["id"]
folder.mkdir(parents=True)
walk["audioFile"] = "source.wav"
cues = []
sample_rate = 16000
with wave.open(str(folder / walk["audioFile"]), "wb") as target:
    target.setparams((1, 2, sample_rate, 0, "NONE", "not compressed"))
    for number, line in enumerate(dialogue):
        voice = number % 2
        clip = folder / f"{number}.aiff"
        pcm = clip.with_suffix(".wav")
        subprocess.run(["/usr/bin/say", "-v", "Milena", "-r", ("170", "190")[voice],
                        "-o", str(clip), line], check=True)
        subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1",
                        str(clip), str(pcm)], check=True)
        if number:
            target.writeframes(b"\0\0" * (sample_rate // 3))
        start = target.getnframes() * 1000 // sample_rate
        with wave.open(str(pcm), "rb") as source:
            target.writeframes(source.readframes(source.getnframes()))
        cues.append(dict(start=start, end=target.getnframes() * 1000 // sample_rate,
                         speaker=str(voice + 1), text=line))
        clip.unlink()
        pcm.unlink()
    walk["duration"] = target.getnframes() / sample_rate
walk["localText"] = {"speakers": {"1": "Говорящий 1", "2": "Говорящий 2"}, "cues": cues}

# Older examples are text-only, as after local audio cleanup. No silent audio
# files or speech models are needed for the rows shown on the library screen.
items = [walk]
for title, day, hour, minute, seconds, excerpt in [
    ("Интервью с архитектором", 5, 15, 30, 1548, "Площадь стала продолжением набережной."),
    ("Идеи для подкаста", 4, 18, 12, 132, "Хочу записать звуки утреннего города."),
    ("Планёрка редакции", 4, 10, 0, 1002, "К пятнице соберём фотографии для обложки."),
    ("Лекция о городских садах", 3, 12, 35, 2854, "Начнём с истории первого сада."),
    ("Маршрут на выходные", 2, 19, 20, 73, "Сначала пройдём через парк."),
    ("Репетиция выступления", 1, 14, 45, 607, "Сегодня поговорим о городской среде."),
]:
    item = entry(title, day, hour, minute, seconds)
    item["localText"] = {"speakers": {}, "cues": [dict(start=0, end=3200, text=excerpt)]}
    items.append(item)
(root / "library.json").write_text(json.dumps(items, ensure_ascii=False), encoding="utf-8")
PY

capture_store_screen() {
    local scene=$1 theme=$2 path="$output/$3"
    xcrun simctl ui "$device" appearance "$theme"
    xcrun simctl launch --terminate-running-process "$device" "$bundle" \
        -AppleLanguages '(ru)' -AppleLocale ru_RU --audio2txt-store-preview "$scene"

    # Wait for the app to load the expected fixture before allowing the push or
    # sheet animation to settle. Each launch has its own marker in the new device.
    local deadline=$((SECONDS + 45))
    until [[ -f "$preview/$scene.ready" ]]; do
        if (( SECONDS >= deadline )); then
            echo "Preview failed to open $scene. Check the Debug build and library fixture." >&2
            return 1
        fi
        sleep 0.25
    done
    sleep 2

    # Ask the simulator for its unmasked display. If the runtime adds an alpha
    # channel to PNG, capture an opaque JPEG directly from the very same screen.
    local file="$preview/$scene.png"
    xcrun simctl io "$device" screenshot --mask=ignored --type=png "$file"
    if sips -g hasAlpha "$file" | grep -q 'hasAlpha: yes'; then
        file="$preview/$scene.jpg"
        xcrun simctl io "$device" screenshot --mask=ignored --type=jpeg "$file"
    fi
    local dimensions
    dimensions=$(sips -g pixelWidth -g pixelHeight "$file" |
        awk '/pixelWidth:/ {w=$2} /pixelHeight:/ {h=$2} END {print w "x" h}')
    if [[ "$dimensions" != 1320x2868 ]]; then
        echo "Unexpected iPhone 6.9-inch screenshot size: $dimensions" >&2
        return 1
    fi
    cp "$file" "$path.${file##*.}"
}

capture_store_screen transcript light 01-transcript
capture_store_screen library light 02-library
capture_store_screen recording dark 03-recording
capture_store_screen export light 04-export
