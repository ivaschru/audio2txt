#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
base=https://audio2txt.ru/audio/local-assets/portable-v1
shared="$PWD/../shared/transcription/portable-engine"
manifest="$PWD/Resources/engine.sha256"
mkdir -p dist
temporary="$(mktemp -d "$PWD/dist/.engine.XXXXXXXX")"
trap 'rm -rf -- "$temporary"' EXIT

# Fetch only the three compiled modules. All JS, including the decoder's
# browser entry point, is versioned alongside the sources. Verify the full
# set before switching the staging directory away from an older runtime.
ditto "$shared" "$temporary/engine"
while read -r checksum file; do
    curl -fsSL --retry 2 "$base/$file" -o "$temporary/engine/$file"
done < "$shared/wasm.sha256"
(cd "$temporary/engine" && shasum -a 256 -c "$manifest" >&2)
if [[ -e dist/portable-engine ]]; then mv dist/portable-engine "$temporary/previous"; fi
mv "$temporary/engine" dist/portable-engine
printf '%s\n' "$PWD/dist/portable-engine"
