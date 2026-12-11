#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")"

# Use the release engine and build script locally and in CI. The build already
# runs --self-test. Explicit ad-hoc signing keeps this command independent of
# the developer's production keychain identity.
engine="$(./prepare-portable-engine.sh)"
AUDIO2TXT_PORTABLE_ENGINE="$engine" AUDIO2TXT_SIGN_IDENTITY=- ./build.sh

mkdir -p .build/smoke
xcrun swiftc -parse-as-library Sources/Audio2TXT/NativeActionMenu.swift Tests/MenuSmoke.swift \
    -o .build/smoke/MenuSmoke
.build/smoke/MenuSmoke
node Tests/normalize-smoke.mjs "$engine/decoder"
