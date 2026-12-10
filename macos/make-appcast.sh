#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Build and sign the DMG before generating its feed entry. Only the public
# manifest and archive leave the build machine. Sparkle signs with Keychain.
bundle="$PWD/dist/Audio2TXT.app"
metadata="$bundle/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$metadata")"
build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$metadata")"
min_os="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$metadata")"
# Label the image with the actual slices so an Intel build is not advertised
# as Apple Silicon (or the reverse) by the updater and download links.
case "$(lipo -archs "$bundle/Contents/MacOS/Audio2TXT")" in
    "arm64 x86_64"|"x86_64 arm64") target_arch=universal ;;
    arm64) target_arch=arm64 ;;
    x86_64) target_arch=x86_64 ;;
    *) printf 'Unsupported Audio2TXT architectures.\n' >&2; exit 1 ;;
esac
asset="Audio2TXT-$version-$build-macOS-$target_arch.dmg"
dmg="$PWD/Audio2TXT-$version-macOS-$target_arch.dmg"
signer="$PWD/.build/artifacts/sparkle/Sparkle/bin/sign_update"
account=ru.audio2txt.macos
# The two delivery routes carry identically signed packages. The XML
# differs because each route serves its own enclosure and must be signed
# independently as the final bytes the updater will read.
feed_url="${1:-https://audio2txt.ru/audio/assets/macos/appcast.xml}"
asset_origin="${2:-${feed_url%/*}}"
target="${3:-$PWD/dist/updates}"
feed="$target/${feed_url##*/}"
mkdir -p "$target"
codesign --verify --strict "$dmg"
signature="$("$signer" --account "$account" -p "$dmg")"
size="$(stat -f '%z' "$dmg")"
cp -p "$dmg" "$target/$asset"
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
"$signer" --account "$account" "$feed"
"$signer" --account "$account" --verify "$feed"
"$signer" --account "$account" --verify "$target/$asset" "$signature"
printf '%s\n' "$target"
