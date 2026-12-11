#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")"
architecture="${1:?Pass arm64 or x86_64}"
bridge="$PWD/NativeInference"
cache="$PWD/.build/audio2txt-native-deps"
sherpa=https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.12.40
ios_ort=https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.24.4
mkdir -p "$cache/$architecture"
cd "$cache"

download() {
    local url="$1" file="$2" digest="$3"
    if [[ ! -f "$file" ]]; then
        curl -fsSL --retry 2 "$url" -o "$file.part"
        mv "$file.part" "$file"
    fi
    printf '%s  %s\n' "$digest" "$file" | shasum -a 256 -c - >&2
}

# Link only the static macOS libraries. The iOS archives supply public
# headers for the same Sherpa and ONNX Runtime versions used in the bundle.
download "$sherpa/sherpa-onnx-v1.12.40-osx-universal2-static-no-tts-lib.tar.bz2" mac.tar.bz2 837d6070a054a0c8da9cb121d31a33ef3a999629bce8f97329547a2a84fd1333
download "$sherpa/sherpa-onnx-v1.12.40-ios-no-tts.tar.bz2" ios.tar.bz2 5d2c874e74cae83d0730857c30699307036c3df0c49af371fdf2ad2aad3a214c
download "$ios_ort/onnxruntime-ios-static-xcframework-1.24.4.zip" ort.zip e26253544e5977ee82821dc201a71ee802f9eec78483005bf5e81352146527c6
tar -xjf mac.tar.bz2
tar -xjf ios.tar.bz2 ./build-ios-no-tts/sherpa-onnx.xcframework/Headers
ort_headers=onnxruntime-ios-static-xcframework-1.24.4/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/Headers
unzip -oq ort.zip "$ort_headers/*"

output="$cache/$architecture"
xcrun --sdk macosx clang++ -target "$architecture-apple-macos15.0" -std=c++17 -O3 -fobjc-arc \
    -DA2_WEIGHT_ONLY=1 -DA2_APPLE_LINEAR=1 -DA2_APPLE_NEMOTRON=1 \
    -Ibuild-ios-no-tts/sherpa-onnx.xcframework/Headers -I"$ort_headers" \
    -c "$bridge/Inference.mm" -o "$output/Inference.o"

# Keep the rest of the original session object. Hide only the factory that
# the bridge replaces to register the Accelerate kernels for these graphs.
xcrun nm -gU "$output/Inference.o" |
    awk '$NF ~ /^__ZN11sherpa_onnx21GetSessionOptionsImplE/ {print $NF}' > "$output/factory.txt"
libraries="$cache/sherpa-onnx-v1.12.40-osx-universal2-static-no-tts-lib/lib"
lipo -thin "$architecture" "$libraries/libsherpa-onnx-core.a" -output "$output/core.a"
xcrun nmedit -R "$output/factory.txt" -o "$output/sherpa-core.a" "$output/core.a"

printf '%s\n' "$output/Inference.o"
for library in "$libraries/"*.a; do
    if [[ "${library##*/}" == libsherpa-onnx-core.a ]]; then
        library="$output/sherpa-core.a"
    fi
    printf '%s\n' "$library"
done
