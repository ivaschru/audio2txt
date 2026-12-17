#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")"
weights="$(cd "${1:?Pass the checked Models-v1 directory}" && pwd -P)"
precision="${2:-fp16}"
converter="$PWD/../ios/Scripts/keyboard-coreml.py"
graph="$PWD/NativeInference/graphs/gigaam-weight-only.onnx"
mkdir -p .build
staging="$(mktemp -d "$PWD/.build/audio2txt-coreml.XXXXXXXX")"
# Publish only the compiled candidate models. Temporary graphs contain
# expanded weights and must not enter source control or an installer.
if ! (
    for frames in 256 2200; do
        mkdir -p "$staging/$frames"
        cd "$staging/$frames"
        uv run --isolated --no-project --python 3.12 \
            --with coremltools==9.0 --with numpy==2.2.6 --with onnx==1.18.0 \
            --with onnxsim==0.8.1 --with onnxruntime==1.24.4 --with ml-dtypes==0.5.4 \
            python "$converter" "$weights" --graph "$graph" --frames "$frames" --precision "$precision" >&2 || exit 1
        if [[ "$frames" == 256 ]]; then
            mv phrase-encoder.onnx "$staging/"
        else
            cmp phrase-encoder.onnx "$staging/phrase-encoder.onnx" || exit 1
            rm phrase-encoder.onnx
        fi
        rm -rf -- Phrase*.mlpackage linear.onnx fixed.onnx fixed.onnx.data
    done
); then
    rm -rf -- "$staging"
    exit 1
fi
printf '%s\n' "$staging"
