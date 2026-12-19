#!/usr/bin/env bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
destination="${1:-"$project/bin/windows-release"}"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
dotnet="${AUDIO2TXT_DOTNET:-dotnet}"
makensis="${AUDIO2TXT_MAKENSIS:-makensis}"
# Use the assembly version for both the install directory and the filename.
version="$(python3 -c 'from xml.etree import ElementTree as ET; import sys; print(ET.parse(sys.argv[1]).findtext(".//Version"))' "$project/Audio2TXT.csproj")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
self_contained="${AUDIO2TXT_SELF_CONTAINED:-false}"
suffix=Setup
defines=()

if [[ "$self_contained" == true ]]; then
    suffix=Offline-Setup
    # The full installer bundles uv. Both variants use the exact same pin.
    uv_origin="https://github.com/astral-sh/uv/releases/download/0.11.27/uv-x86_64-pc-windows-msvc.zip"
    uv_sha="b7e32288ce0e289dbe94d2cac7adbb008f74f0e038542a2d9969dd50eb7056ee"
    if [[ -n "${AUDIO2TXT_UV_ARCHIVE:-}" ]]; then
        cp "$AUDIO2TXT_UV_ARCHIVE" "$work/uv.zip"
    else
        curl -fsSL --retry 2 "$uv_origin" -o "$work/uv.zip"
    fi
    printf '%s  %s\n' "$uv_sha" "$work/uv.zip" | shasum -a 256 -c -
fi

"$dotnet" restore "$project/Audio2TXT.csproj" --artifacts-path "$work/out" -r win-x64 --locked-mode
"$dotnet" publish "$project/Audio2TXT.csproj" -c Release --artifacts-path "$work/out" -r win-x64 --self-contained "$self_contained" --no-restore \
    -p:DebugType=None -p:DebugSymbols=false -o "$work/app"
"${AUDIO2TXT_BUILD_PYTHON:-python3}" -B "$project/prepare_engine.py" "$work/app/Resources"
if [[ "$self_contained" == true ]]; then
    unzip -p "$work/uv.zip" uv.exe > "$work/app/Resources/uv.exe"
else
    defines+=("-DNEEDS_RUNTIME")
fi

# Подписывающая команда получает только имя файла. Ключ и настройки
# штампа времени остаются у поставщика подписи, вне репозитория и NSIS.
if [[ -n "${AUDIO2TXT_SIGN_TOOL:-}" ]]; then
    "$AUDIO2TXT_SIGN_TOOL" "$work/app/Audio2TXT.exe"
    defines+=("-DSIGN_TOOL=$AUDIO2TXT_SIGN_TOOL")
fi

# NSIS runs on Mac while generating the x64 application's Windows setup EXE.
cd "$project"
"$makensis" -V2 ${defines[@]+"${defines[@]}"} "-DVERSION=$version" "-DPAYLOAD=$work/app" \
    "-DOUTPUT=$destination/Audio2TXT-$version-Windows-x64-$suffix.exe" Installer.nsi
if [[ -n "${AUDIO2TXT_SIGN_TOOL:-}" ]]; then
    "$AUDIO2TXT_SIGN_TOOL" "$destination/Audio2TXT-$version-Windows-x64-$suffix.exe"
fi
