#!/bin/bash
set -euo pipefail
# Xcode caches absolute paths. Resolve macOS aliases such as /var before
# using separate build folders for the two architectures.
cd -P "$(dirname "$0")"
swift build -c release
bin="$(swift build -c release --show-bin-path)"
bundle="$PWD/dist/Audio2TXT.app"
# Build in a fresh directory, so no helper or legacy module can carry over.
staging="$(mktemp -d "$PWD/.build/audio2txt-bundle.XXXXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
destination="$bundle"
bundle="$staging/Audio2TXT.app"
mkdir -p "$bundle/Contents/"{MacOS,Resources,Frameworks}
# Embed the checksum-verified framework from the pinned Swift package.
# ditto preserves the framework's versioned symlinks.
sparkle="$bundle/Contents/Frameworks/Sparkle.framework"
ditto ".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$sparkle"
uv="$(command -v uv)"
if [[ -n "${AUDIO2TXT_INTEL_UV:-}" ]]; then
    # Build both entry points. A universal launcher with an ARM-only uv
    # would open on Intel but could never install the local engine.
    lipo -verify_arch arm64 "$bin/Audio2TXT"
    lipo -verify_arch arm64 "$uv"
    lipo -verify_arch x86_64 "$AUDIO2TXT_INTEL_UV"
    # SwiftPM can use the same Xcode products path for either triple.
    # A separate build directory keeps the second build from replacing ARM.
    intel_options=(--scratch-path "$PWD/.build/Intel" --triple x86_64-apple-macosx15.0)
    swift build -c release "${intel_options[@]}"
    intel_bin="$(swift build -c release "${intel_options[@]}" --show-bin-path)"
    lipo -create "$bin/Audio2TXT" "$intel_bin/Audio2TXT" -output "$bundle/Contents/MacOS/Audio2TXT"
    lipo -create "$uv" "$AUDIO2TXT_INTEL_UV" -output "$bundle/Contents/MacOS/uv"
else
    install -m 755 "$bin/Audio2TXT" "$bundle/Contents/MacOS/Audio2TXT"
    install -m 755 "$uv" "$bundle/Contents/MacOS/uv"
fi
install -m 644 Resources/Info.plist "$bundle/Contents/Info.plist"
# A staged release can reuse the verified engine files from the last
# installer while the shared recognition changes still await parity checks.
runtime="${AUDIO2TXT_RUNTIME_RESOURCES:-$PWD/Resources}"
install -m 644 "$runtime"/{offline.py,dictation.py,setup-models.sh} "$bundle/Contents/Resources/"
for module in audio_blocks.py recognition_rules.py recognize_onnx.py diarize.py; do
    if [[ -f "$runtime/$module" ]]; then install -m 644 "$runtime/$module" "$bundle/Contents/Resources/"; fi
done
engine="$bundle/Contents/Resources/portable-engine"
if [[ -n "${AUDIO2TXT_PORTABLE_ENGINE:-}" ]]; then
    # Copy only the prepared runtime. Models are downloaded by setup to the
    # user's cache and their bytes are checked against the browser revision.
    prepared="$AUDIO2TXT_PORTABLE_ENGINE"
    mkdir -p "$engine/bin"
    install -m 755 "$prepared/bin/node" "$engine/bin/node"
    for script in portable_commands.py worker.js check-asr-timing.cjs check-diarizer-timing.mjs timing-fixture-pcm.cjs; do
        install -m 644 "$prepared/$script" "$engine/"
    done
    for directory in decoder runtime diarizer; do
        ditto "$prepared/$directory" "$engine/$directory"
    done
    install -m 644 "$prepared/Node.LICENSE.txt" "$engine/"
    lipo -verify_arch arm64 "$engine/bin/node"
    if [[ -n "${AUDIO2TXT_INTEL_UV:-}" ]]; then
        lipo -verify_arch x86_64 "$engine/bin/node"
    fi
fi
install -m 644 Resources/{uv-LICENSE-MIT,uv-LICENSE-APACHE} "$bundle/Contents/Resources/"
swift Resources/Icon.swift "$bundle/Contents/Resources/Audio2TXT.icns"

# A distribution certificate and notarization are separate from a valid
# development signature used for the pilot on this Mac.
identity="$(printenv AUDIO2TXT_SIGN_IDENTITY || printf -- -)"
sign_options=(--timestamp=none)
if [[ "$identity" == "Developer ID Application:"* ]]; then
    sign_options=(--options runtime --timestamp)
fi
if [[ -d "$engine" ]]; then
    # V8 compiles WebAssembly under hardened runtime. Intel V8 also needs
    # executable memory outside MAP_JIT. Attach that exception only to the
    # x86_64 slice of the Node helper, leaving the ARM slice and app hardened.
    cat > "$staging/node-entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.cs.allow-jit</key><true/></dict></plist>
PLIST
    node="$engine/bin/node"
    entitlements="$staging/node-entitlements.plist"
    if [[ -n "${AUDIO2TXT_INTEL_UV:-}" ]]; then
        intel_entitlements="$staging/node-intel-entitlements.plist"
        cp "$entitlements" "$intel_entitlements"
        /usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.allow-unsigned-executable-memory bool true' "$intel_entitlements"
        for slice in arm64 x86_64; do
            lipo -thin "$slice" "$node" -output "$staging/node-$slice"
            chmod 755 "$staging/node-$slice"
        done
        codesign --force --sign "$identity" "${sign_options[@]}" \
            --entitlements "$entitlements" "$staging/node-arm64"
        codesign --force --sign "$identity" "${sign_options[@]}" \
            --entitlements "$intel_entitlements" "$staging/node-x86_64"
        lipo -create "$staging/node-arm64" "$staging/node-x86_64" -output "$node"
        arch -x86_64 "$node" -e 'new WebAssembly.Module(new Uint8Array([0,97,115,109,1,0,0,0]))'
    else
        codesign --force --sign "$identity" "${sign_options[@]}" --entitlements "$entitlements" "$node"
    fi
    codesign --verify --strict "$node"
    arch -arm64 "$node" -e 'new WebAssembly.Module(new Uint8Array([0,97,115,109,1,0,0,0]))'
fi
# Sign nested executables first so the final signature seals the same updater
# and helpers that will be installed from the DMG.
for component in "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" \
    "$sparkle/Versions/B/XPCServices/"*.xpc "$sparkle" "$bundle/Contents/MacOS/uv" "$bundle"; do
    codesign --force --sign "$identity" "${sign_options[@]}" "$component"
done
codesign --verify --strict --deep "$bundle"
if [[ -n "${AUDIO2TXT_INTEL_UV:-}" ]]; then
    arch -arm64 "$bundle/Contents/MacOS/Audio2TXT" --self-test
    arch -x86_64 "$bundle/Contents/MacOS/Audio2TXT" --self-test
else
    "$bundle/Contents/MacOS/Audio2TXT" --self-test
fi
mkdir -p "$(dirname "$destination")"
# Keep the last complete bundle until the new signature and tests pass.
if [[ -e "$destination" ]]; then mv "$destination" "$staging/previous.app"; fi
mv "$bundle" "$destination"
printf '%s\n' "$destination"
