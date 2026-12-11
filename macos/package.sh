#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")"

# Universal assembly uses the same native build as a local Mac release, with
# Rosetta only for executing the Intel self-test on the Apple Silicon host.
arch -x86_64 /usr/bin/true || { printf 'Install Rosetta to test the Intel installer.\n' >&2; exit 1; }
intel_uv="${AUDIO2TXT_INTEL_UV:-$PWD/.build/release-uv/uv}"
if [[ -z "${AUDIO2TXT_INTEL_UV:-}" ]]; then
    archive="$PWD/.build/release-uv/uv-x86_64-apple-darwin.tar.gz"
    mkdir -p "$(dirname "$archive")"
    if [[ ! -f "$archive" ]]; then
        curl --fail --silent --show-error --location --retry 2 \
            'https://github.com/astral-sh/uv/releases/download/0.11.21/uv-x86_64-apple-darwin.tar.gz' \
            -o "$archive.part"
        mv "$archive.part" "$archive"
    fi
    printf '%s  %s\n' f3c8e5708a84b920c18b691214d54d2b0da6b984789caae95d47c95120cb7765 "$archive" | shasum -a 256 -c -
    tar -xf "$archive" --strip-components 1 -C "$(dirname "$archive")" 'uv-x86_64-apple-darwin/uv'
fi

export AUDIO2TXT_SIGN_IDENTITY="${AUDIO2TXT_SIGN_IDENTITY:--}"
engine="$(./prepare-portable-engine.sh)"
AUDIO2TXT_PORTABLE_ENGINE="$engine" AUDIO2TXT_INTEL_UV="$intel_uv" ./build.sh
./Tests/run.sh "$engine"

app="$PWD/dist/Audio2TXT.app"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Contents/Info.plist")
output="$PWD/dist/installers"
mkdir -p "$output"
temporary=$(mktemp -d "$PWD/dist/.installers.XXXXXXXX")
trap 'rm -rf -- "$temporary"' EXIT
sign_options=(--timestamp=none)
if [[ "$AUDIO2TXT_SIGN_IDENTITY" == 'Developer ID Application:'* ]]; then
    sign_options=(--options runtime --timestamp)
fi

for architecture in arm64 x86_64 universal; do
    bundle="$app"
    if [[ "$architecture" != universal ]]; then
        bundle="$temporary/$architecture/Audio2TXT.app"
        mkdir -p "$(dirname "$bundle")"
        ditto "$app" "$bundle"
        # Strip unused slices from the application and its executable helpers.
        # Any changed nested binary must be signed again before sealing the app.
        while IFS= read -r -d '' binary; do
            if ! file -b "$binary" | grep -q '^Mach-O'; then continue; fi
            if [[ "$(lipo -archs "$binary")" != "$architecture" ]]; then
                lipo -thin "$architecture" "$binary" -output "$temporary/thin"
                chmod 755 "$temporary/thin"
                mv "$temporary/thin" "$binary"
            fi
        done < <(find "$bundle/Contents" -type f -perm -111 -print0)
        sparkle="$bundle/Contents/Frameworks/Sparkle.framework"
        for component in "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" \
            "$sparkle/Versions/B/XPCServices/"*.xpc "$sparkle" "$bundle/Contents/MacOS/uv" "$bundle"; do
            codesign --force --sign "$AUDIO2TXT_SIGN_IDENTITY" "${sign_options[@]}" "$component"
        done
        arch "-$architecture" "$bundle/Contents/MacOS/Audio2TXT" --self-test
    fi
    name="Audio2TXT-$version-$build-macOS-$architecture.dmg"
    AUDIO2TXT_BUNDLE="$bundle" AUDIO2TXT_DMG_OUTPUT="$temporary/$name" ./make-dmg.sh
    mv "$temporary/$name" "$output/$name"
    # The publisher uses this byte size and not the local bundle directory.
    printf '%s\n' "$output/$name"
done
