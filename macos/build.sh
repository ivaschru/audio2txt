#!/bin/bash
set -euo pipefail
# Xcode caches absolute paths. Resolve macOS aliases such as /var before
# using separate build folders for the two architectures.
cd -P "$(dirname "$0")"
# Core ML models are a separate candidate so neither the existing release
# pipeline nor an Intel build can silently package the large experiment.
if [[ -n "${AUDIO2TXT_COREML_MODELS:-}" ]]; then
    if [[ "$(uname -m)" != arm64 || -n "${AUDIO2TXT_INTEL_UV:-}" ||
          -z "${AUDIO2TXT_PORTABLE_ENGINE:-}" ]]; then
        printf 'Core ML models require a native Apple Silicon candidate build.\n' >&2
        exit 1
    fi
fi
# The portable workers still own timing and assembly. For the shipped
# engine both Mac architectures run the same native model bridge.
build_binary() {
    local architecture="$1"
    shift
    local config=(-c release "$@") paths path
    if [[ -n "${AUDIO2TXT_PORTABLE_ENGINE:-}" ]]; then
        paths="$(./prepare-native-inference.sh "$architecture")" || return
        config+=(-Xswiftc -I -Xswiftc "$PWD/NativeInference")
        while IFS= read -r path; do
            config+=(-Xlinker "$path")
        done <<< "$paths"
        config+=(-Xlinker -lc++ -Xlinker -framework -Xlinker Accelerate -Xlinker -framework -Xlinker CoreML)
    fi
    # bash does not preserve errexit inside the command substitution used by
    # the caller. Report the failing build instead of returning a missing path.
    swift build "${config[@]}" >&2 || return
    swift build -c release "$@" --show-bin-path
}
bin="$(build_binary "$(uname -m)")"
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
    # Xcode 16's lipo takes the input before -verify_arch, which consumes
    # the remaining arguments as architecture names.
    lipo "$bin/Audio2TXT" -verify_arch arm64
    lipo "$uv" -verify_arch arm64
    lipo "$AUDIO2TXT_INTEL_UV" -verify_arch x86_64
    # SwiftPM can use the same Xcode products path for either triple.
    # A separate build directory keeps the second build from replacing ARM.
    intel_options=(--scratch-path "$PWD/.build/Intel" --triple x86_64-apple-macosx15.0)
    intel_bin="$(build_binary x86_64 "${intel_options[@]}")"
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
install -m 644 "$runtime"/{offline.py,setup-models.sh} Resources/model-sizes.json "$bundle/Contents/Resources/"
# Match the worker to the native dictation protocol even when packaging uses
# a staged file-recognition engine. Share the source of the timing rules.
dictation="$bundle/Contents/Resources/Dictation"
mkdir -p "$dictation"
install -m 644 Resources/{dictation.py,dictation_dictionary.py,dictation_stitch.py,recognition_rules.py} "$dictation/"
install -m 644 ../shared/transcription/dictation/{bpe.vocab,GigaAM.LICENSE} "$dictation/"
# Every Mac build ships the same Silero model and license inside the signed
# bundle. Verify cached bytes too, so local builds and CI use the same graph.
vad_cache="$PWD/.build/silero_vad.onnx"
vad_source="$vad_cache"
if [[ ! -f "$vad_source" ]]; then
    vad_source="$staging/silero_vad.onnx"
    curl -fsSL --retry 2 --max-time 60 \
        'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx' -o "$vad_source"
fi
printf '%s  %s\n' 9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6 "$vad_source" \
    | shasum -a 256 -c - >&2
if [[ "$vad_source" != "$vad_cache" ]]; then mv "$vad_source" "$vad_cache"; fi
install -m 644 "$vad_cache" "$PWD/Resources/silero-LICENSE" "$dictation/"
for module in audio_blocks.py recognition_rules.py recognize_onnx.py diarize.py; do
    if [[ -f "$runtime/$module" ]]; then install -m 644 "$runtime/$module" "$bundle/Contents/Resources/"; fi
done
engine="$bundle/Contents/Resources/portable-engine"
if [[ -n "${AUDIO2TXT_PORTABLE_ENGINE:-}" ]]; then
    # Only the checked browser assets and their license notices are
    # packaged. An older build cache may still contain a Node executable.
    prepared="$AUDIO2TXT_PORTABLE_ENGINE"
    manifest="$PWD/Resources/engine.sha256"
    (cd "$prepared" && shasum -a 256 -c "$manifest")
    mkdir -p "$engine"/{runtime,diarizer,decoder}
    while read -r digest file; do
        install -m 644 "$prepared/$file" "$engine/$file"
    done < "$manifest"
    for directory in decoder runtime diarizer; do
        for notice in "$prepared/$directory/"*.LICENSE* "$prepared/$directory/"*Notices*; do
            if [[ -f "$notice" ]]; then install -m 644 "$notice" "$engine/$directory/"; fi
        done
    done
    install -m 644 Resources/EngineHost/{index.html,host.js,prepare.js} "$engine/"
    # Descriptions of the Apple graphs are signed with the app. Their bulk
    # tensors stay in the model cache used by the existing downloader.
    graphs=NativeInference/graphs
    (cd "$graphs" && shasum -a 256 -c sha256.txt)
    mkdir -p "$bundle/Contents/Resources/PortableEngine"
    install -m 644 "$graphs/"*.onnx "$bundle/Contents/Resources/PortableEngine/"
fi
if [[ -n "${AUDIO2TXT_COREML_MODELS:-}" ]]; then
    coreml="$bundle/Contents/Resources/CoreML"
    mkdir -p "$coreml"
    install -m 644 "$AUDIO2TXT_COREML_MODELS/phrase-encoder.onnx" "$coreml/"
    for frames in 256 2200; do
        mkdir -p "$coreml/$frames"
        for stage in 0 1 2 3 4; do
            model="Phrase$stage.mlmodelc"
            ditto "$AUDIO2TXT_COREML_MODELS/$frames/$model" "$coreml/$frames/$model"
        done
    done
fi
install -m 644 Resources/{uv-LICENSE-MIT,uv-LICENSE-APACHE} "$bundle/Contents/Resources/"
swift Resources/Icon.swift "$bundle/Contents/Resources/Audio2TXT.icns"

./sign-bundle.sh "$bundle"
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
