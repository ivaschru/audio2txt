#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bundle="${AUDIO2TXT_BUNDLE:-$PWD/dist/Audio2TXT.app}"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$bundle/Contents/Info.plist")"
# Label the image with the actual slices so an Intel build is not advertised
# as Apple Silicon (or the reverse) by the updater and download links.
case "$(lipo -archs "$bundle/Contents/MacOS/Audio2TXT")" in
    "arm64 x86_64"|"x86_64 arm64") target_arch=universal ;;
    arm64) target_arch=arm64 ;;
    x86_64) target_arch=x86_64 ;;
    *) printf 'Unsupported Audio2TXT architectures.\n' >&2; exit 1 ;;
esac
output="${AUDIO2TXT_DMG_OUTPUT:-$PWD/Audio2TXT-$version-macOS-$target_arch.dmg}"
codesign --verify --strict --deep "$bundle"

# Build Finder metadata without scripting the user's Finder session.
# Generate the 1x and Retina art at build time from the same vector layout.
staging="$(mktemp -d)"
cleanup() {
    for name in background.png background@2x.png Audio2TXT.dmg notarization.json; do
        if [[ -f "$staging/$name" ]]; then unlink "$staging/$name"; fi
    done
    rmdir "$staging"
}
trap cleanup EXIT
swift Resources/InstallerBackground.swift "$staging"
candidate="$staging/Audio2TXT.dmg"
uv tool run --isolated --from 'dmgbuild==1.6.7' dmgbuild -s Resources/installer-layout.py \
    -D "app=$bundle" -D "background=$staging/background.png" Audio2TXT "$candidate"

if identity="$(printenv AUDIO2TXT_SIGN_IDENTITY)"; then
    if [[ "$identity" == "Developer ID Application:"* ]]; then
        codesign --force --sign "$identity" --timestamp "$candidate"
        # A profile is a Keychain lookup name. notarytool fetches the
        # credential itself and keeps it out of the build arguments and logs.
        : "${AUDIO2TXT_NOTARY_PROFILE:?Set the notarytool Keychain profile for Developer ID distribution}"
        notary_args=(--keychain-profile "$AUDIO2TXT_NOTARY_PROFILE")
        if [[ -n "${AUDIO2TXT_NOTARY_KEYCHAIN:-}" ]]; then
            notary_args+=(--keychain "$AUDIO2TXT_NOTARY_KEYCHAIN")
        fi
        xcrun notarytool submit "$candidate" "${notary_args[@]}" \
            --wait --output-format json > "$staging/notarization.json"
        status="$(plutil -extract status raw "$staging/notarization.json")"
        if [[ "$status" != Accepted ]]; then
            printf 'Notarization status: %s\n' "$status" >&2
            exit 1
        fi
        xcrun stapler staple "$candidate"
        xcrun stapler validate "$candidate"
        spctl --assess --type open --context context:primary-signature --verbose=2 "$candidate"
    else
        codesign --force --sign "$identity" --timestamp=none "$candidate"
    fi
    codesign --verify --verbose=2 "$candidate"
fi

hdiutil verify -quiet "$candidate"
mv -f "$candidate" "$output"
