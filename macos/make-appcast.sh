#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Build and sign the DMG before generating its feed entry. Only the public
# manifest and archive leave the build machine. Sparkle signs with Keychain.
bundle="${AUDIO2TXT_BUNDLE:-$PWD/dist/Audio2TXT.app}"
metadata="$bundle/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$metadata")"
build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$metadata")"
min_os="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$metadata")"
# Label the image with the actual slices so an Intel build is not advertised
# as Apple Silicon (or the reverse) by the updater and download links.
case "$(lipo -archs "$bundle/Contents/MacOS/Audio2TXT")" in
    *" "*) printf 'Use a single-architecture installer from package.sh.\n' >&2; exit 1 ;;
    arm64) target_arch=arm64 ;;
    x86_64) target_arch=x86_64 ;;
    *) printf 'Unsupported Audio2TXT architectures.\n' >&2; exit 1 ;;
esac
asset="Audio2TXT-$version-$build-macOS-$target_arch.dmg"
dmg="${AUDIO2TXT_DMG_FILE:-$PWD/Audio2TXT-$version-macOS-$target_arch.dmg}"
signer="$PWD/.build/artifacts/sparkle/Sparkle/bin/sign_update"
account=ru.audio2txt.macos
key=(--account "$account")
if [[ -n "${AUDIO2TXT_SPARKLE_KEY_FILE:-}" ]]; then
    key=(--ed-key-file "$AUDIO2TXT_SPARKLE_KEY_FILE")
fi
# The two delivery routes carry identically signed packages. The XML
# differs because each route serves its own enclosure and must be signed
# independently as the final bytes the updater will read.
feed_url="${1:-https://audio2txt.ru/audio/assets/macos/appcast-$target_arch.xml}"
# Never stage the legacy feed or pair an Intel download with the ARM feed.
if [[ "${feed_url##*/}" != "appcast-$target_arch.xml" ]]; then
    printf 'Expected appcast-%s.xml for this installer.\n' "$target_arch" >&2
    exit 1
fi
asset_origin="${2:-${feed_url%/*}}"
target="${3:-$PWD/dist/updates}"
feed="$target/${feed_url##*/}"
mkdir -p "$target"
codesign --verify --strict "$dmg"
signature="$("$signer" "${key[@]}" -p "$dmg")"
size="$(stat -f '%z' "$dmg")"
if [[ "${AUDIO2TXT_APPCAST_ONLY:-0}" != 1 ]]; then
    cp -p "$dmg" "$target/$asset"
fi
cat > "$feed" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Audio2TXT для Mac</title>
    <link>$feed_url</link>
    <sparkle:bundleIdentifier>$account</sparkle:bundleIdentifier>
    <item>
      <title>Audio2TXT $version</title>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$min_os</sparkle:minimumSystemVersion>
      <enclosure url="$asset_origin/$asset" type="application/x-apple-diskimage"
                 length="$size" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
"$signer" "${key[@]}" "$feed"
"$signer" "${key[@]}" --verify "$feed"
"$signer" "${key[@]}" --verify "$dmg" "$signature"
printf '%s\n' "$target"
