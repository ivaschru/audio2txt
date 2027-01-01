#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."

for name in MACOS_SIGNING_CERTIFICATE MACOS_SIGNING_PASSWORD MACOS_NOTARY_KEY \
    MACOS_NOTARY_KEY_ID MACOS_NOTARY_ISSUER MACOS_SPARKLE_KEY; do
    if [[ -z "${!name:-}" ]]; then printf 'Missing protected release setting: %s\n' "$name" >&2; exit 1; fi
done

# Reject a duplicate/downgrade before provisioning a signing identity. All
# four architecture-specific feeds remain independent and will be compared again at publish.
release="$PWD/dist/release"
mkdir -p "$release"/{previous,github,mirror}
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' Resources/Info.plist)
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build" =~ ^[1-9][0-9]*$ ]]; then
    printf 'Set a release version and a positive integer build in Info.plist.\n' >&2; exit 1
fi
github=https://github.com/ravelin-ai/audio2txt/releases/download
mirror=https://audio2txt.ru/audio/assets/macos
for channel in github mirror; do
    origin="$mirror"; if [[ "$channel" == github ]]; then origin="$github/macos-updates"; fi
    for feed in appcast-arm64.xml appcast-x86_64.xml; do
        previous="$release/previous/$channel-$feed"
        curl -fsSL --retry 2 --max-time 25 "$origin/$feed" -o "$previous"
        old_build=$(xmllint --xpath 'string(//*[local-name()="version"][1])' "$previous")
        # The rehearsal uses the same signing path with the current version.
        # GitHub never runs the publish job for a rehearsal.
        if [[ ! "$old_build" =~ ^[1-9][0-9]*$ ]] ||
           [[ "${AUDIO2TXT_VERIFY_SIGNING:-false}" != true && "$build" -le "$old_build" ]]; then
            printf '%s %s already serves build %s. Increase CFBundleVersion before release.\n' "$channel" "$feed" "$old_build" >&2
            exit 1
        fi
    done
done

# Keys and their temporary keychain are outside the artifact paths. The only
# password passed to security(1) belongs to this randomly generated keychain.
build_umask=$(umask)
umask 077
private=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/audio2txt-signing.XXXXXXXX")
keychain="$private/signing.keychain-db"
prior_keychains=()
while IFS= read -r entry; do
    prior_keychains+=("$entry")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/')
cleanup() {
    security list-keychains -d user -s "${prior_keychains[@]}" >/dev/null 2>&1 || true
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf -- "$private"
}
trap cleanup EXIT
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -l -u -t 7200 "$keychain"
security unlock-keychain -p "$password" "$keychain"
# Prefer this isolated keychain during codesign and restore the old list on exit.
security list-keychains -d user -s "$keychain" "${prior_keychains[@]}"
printf '%s' "$MACOS_SIGNING_CERTIFICATE" | base64 -D > "$private/certificate.p12"
printf '%s' "$MACOS_SIGNING_PASSWORD" | swift ci/ImportCertificate.swift "$private/certificate.p12" "$keychain"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
identity=$(security find-identity -v -p codesigning "$keychain" | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p')
if [[ -z "$identity" || "$identity" == *$'\n'* ]]; then printf 'Expected one valid Developer ID Application identity.\n' >&2; exit 1; fi
printf '%s\n' "$MACOS_NOTARY_KEY" > "$private/notary.p8"
printf '%s\n' "$MACOS_SPARKLE_KEY" > "$private/sparkle.key"
export AUDIO2TXT_SIGN_IDENTITY="$identity"
export AUDIO2TXT_NOTARY_PROFILE=Audio2TXT-Actions AUDIO2TXT_NOTARY_KEYCHAIN="$keychain"
export AUDIO2TXT_SPARKLE_KEY_FILE="$private/sparkle.key"
xcrun notarytool store-credentials "$AUDIO2TXT_NOTARY_PROFILE" --keychain "$keychain" \
    --key "$private/notary.p8" --key-id "$MACOS_NOTARY_KEY_ID" --issuer "$MACOS_NOTARY_ISSUER" >/dev/null
unset MACOS_SIGNING_CERTIFICATE MACOS_SIGNING_PASSWORD MACOS_NOTARY_KEY MACOS_SPARKLE_KEY

# Keep the signing material private, but build the distributable app with
# the runner's original file modes. A 077 mask also makes directories in
# the installed app accessible only to the user who copied it.
umask "$build_umask"
./package.sh
signer="$PWD/.build/artifacts/sparkle/Sparkle/bin/sign_update"
# A wrong but valid secret could sign an update current installations reject.
# Verify the feeds being replaced. The legacy appcast.xml stays pinned
# to 1.5.1 on both hosts and is never part of a new release artifact.
for architecture in arm64 x86_64; do
    feed="appcast-$architecture.xml"
    for channel in github mirror; do
        "$signer" --ed-key-file "$AUDIO2TXT_SPARKLE_KEY_FILE" --verify "$release/previous/$channel-$feed"
    done
    dmg="$PWD/dist/installers/Audio2TXT-$version-$build-macOS-$architecture.dmg"
    # Sign the entry using the app inside this specific architecture's DMG.
    mount=$(mktemp -d "$private/volume.XXXXXXXX")
    hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$dmg" >/dev/null
    (
        trap 'hdiutil detach "$mount" >/dev/null' EXIT
        export AUDIO2TXT_BUNDLE="$mount/Audio2TXT.app" AUDIO2TXT_DMG_FILE="$dmg" AUDIO2TXT_APPCAST_ONLY=1
        ./make-appcast.sh "$github/macos-updates/$feed" "$github/macos-v$version" "$release/github"
        ./make-appcast.sh "$mirror/$feed" "$mirror" "$release/mirror"
    )
    cp "$dmg" "$release/"
done

# Corresponding LGPL source for the currently pinned FFmpeg decoder. If the
# decoder changes, update the source archive and both checksums together.
grep -Fxq 'c074417bb676a29ae942dd37c5ba9c444699767dbb746ed2338781a75da89fca  decoder/ffmpeg-core.wasm' \
    ../shared/transcription/portable-engine/wasm.sha256
curl -fsSL --retry 2 --max-time 80 "$github/macos-v1.1.1/ffmpeg-portable-source.tar.gz" -o "$release/ffmpeg-portable-source.tar.gz"
(cd "$release" && printf '%s  %s\n' b7e2cb5725001b9e85f5f0260c332d0d7fb93b3776170c5db9e46275c7083a60 ffmpeg-portable-source.tar.gz | shasum -a 256 -c -)
(cd "$release" && shasum -a 256 "Audio2TXT-$version-$build-macOS-"{arm64,x86_64}.dmg ffmpeg-portable-source.tar.gz > release.sha256)
printf '%s\n' "macos-v$version" > "$release/tag"
git rev-parse HEAD > "$release/commit"
