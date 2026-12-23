#!/bin/bash
set -euo pipefail

bundle="${1:?Pass the Audio2TXT application bundle}"
identity="$(printenv AUDIO2TXT_SIGN_IDENTITY || printf -- -)"
entitlements="$(dirname "$0")/Resources/Audio2TXT.entitlements"
sign_options=(--timestamp=none)
if [[ "$identity" == "Developer ID Application:"* ]]; then
    sign_options=(--options runtime --timestamp)
fi

# Sign nested helpers before the main app. Only the app requests microphone
# access. Hardened Runtime requires its Audio Input entitlement in addition
# to the user's separate macOS privacy permission.
sparkle="$bundle/Contents/Frameworks/Sparkle.framework"
# Декодер Python и ONNX Runtime тоже содержат исполняемый код. После
# выделения среза в package.sh подписываем оба файла до подписи приложения.
decoder="$bundle/Contents/Resources/Dictation/sherpa_onnx/lib"
for component in "$decoder/"*.so "$decoder/"libonnxruntime.*.dylib \
    "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" \
    "$sparkle/Versions/B/XPCServices/"*.xpc "$sparkle" "$bundle/Contents/MacOS/uv"; do
    codesign --force --sign "$identity" "${sign_options[@]}" "$component"
done
codesign --force --sign "$identity" "${sign_options[@]}" --entitlements "$entitlements" "$bundle"
codesign --verify --strict --deep "$bundle"

# Read back the executable's signature after re-signing a thin bundle too.
# A structurally valid signature can still silently omit the microphone grant.
if [[ "$(codesign -d --xml --entitlements - "$bundle" 2>/dev/null |
          /usr/bin/plutil -extract 'com\.apple\.security\.device\.audio-input' raw -)" != true ]]; then
    printf 'Missing Audio Input entitlement in %s\n' "$bundle" >&2
    exit 1
fi
