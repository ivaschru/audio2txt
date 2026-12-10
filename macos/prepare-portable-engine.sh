#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
base=https://audio2txt.ru/audio/local-assets/portable-v1
output="$PWD/dist/portable-engine"
shared="$PWD/../shared/transcription/portable-engine"
temporary="$(mktemp -d)"
trap 'rm -rf -- "$temporary"' EXIT
mkdir -p "$output" "$temporary/runtime"
# Stage downloads outside the bundle. Build only after verifying the same
# pinned WASM and Node releases used by Audio2TXT 1.0.1.
ditto "$shared" "$temporary/runtime"
mkdir -p "$temporary/runtime/bin"
while read -r checksum file; do
    curl -fsSL --retry 2 "$base/$file" -o "$temporary/runtime/$file"
done < "$shared/wasm.sha256"
(cd "$temporary/runtime"; shasum -a 256 -c wasm.sha256 >&2)

while read -r checksum file; do
    curl -fsSL --retry 2 "https://nodejs.org/dist/v26.9.0/$file" -o "$temporary/$file"
    (cd "$temporary"; printf '%s  %s\n' "$checksum" "$file" | shasum -a 256 -c >&2)
    directory="${file%.tar.xz}"
    tar -xf "$temporary/$file" -C "$temporary" "$directory/bin/node"
done < runtime/node.sha256
lipo -create "$temporary"/node-v26.9.0-darwin-{arm64,x64}/bin/node -output "$temporary/runtime/bin/node"
ditto "$temporary/runtime" "$output"
printf '%s\n' "$output"
