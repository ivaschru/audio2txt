#!/bin/bash
set -euo pipefail
cd -P "${1:?Pass the staged release directory}"

for name in GH_TOKEN MACOS_MIRROR_HOST MACOS_MIRROR_KNOWN_HOSTS MACOS_MIRROR_SSH_KEY; do
    if [[ -z "${!name:-}" ]]; then printf 'Missing protected publish setting: %s\n' "$name" >&2; exit 1; fi
done
if [[ ! "$MACOS_MIRROR_HOST" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+$ ]]; then
    printf 'MACOS_MIRROR_HOST must be deploy-user@host.\n' >&2; exit 1
fi
repo=ravelin-ai/audio2txt
github="https://github.com/$repo/releases/download"
mirror=https://audio2txt.ru/audio/assets/macos
mirror_dir=/opt/ravelin-audio/macos-updates
tag=$(cat tag)
commit=$(cat commit)
# The dispatch builds an exact main commit. Never tag a newer main or
# publish assets supplied by another workflow as this release.
[[ "$tag" =~ ^macos-v[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ "$commit" =~ ^[a-f0-9]{40}$ && "$commit" = "${GITHUB_SHA:?}" ]]
[[ "$commit" = "$(gh api "repos/$repo/commits/main" --jq .sha)" ]]
shasum -a 256 -c release.sha256
if gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
    printf 'Release %s already exists. Recover it with its original artifact before retrying.\n' "$tag" >&2; exit 1
fi

umask 077
private=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/audio2txt-publish.XXXXXXXX")
trap 'rm -rf -- "$private"' EXIT
printf '%s\n' "$MACOS_MIRROR_KNOWN_HOSTS" > "$private/known_hosts"
printf '%s\n' "$MACOS_MIRROR_SSH_KEY" > "$private/mirror-key"
chmod 600 "$private/mirror-key"
unset MACOS_MIRROR_SSH_KEY MACOS_MIRROR_KNOWN_HOSTS
connect=(ssh -i "$private/mirror-key" -o IdentitiesOnly=yes -o BatchMode=yes
    -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$private/known_hosts" "$MACOS_MIRROR_HOST")

# Compare the live state before writing to either service. The mirror also
# checks these snapshots under its lock during the final rename.
for feed in appcast-arm64.xml appcast-x86_64.xml; do
    curl -fsSL --retry 2 --max-time 25 "$github/macos-updates/$feed?before=$tag" -o "$private/feed"
    cmp "previous/github-$feed" "$private/feed"
    curl -fsSL --retry 2 --max-time 25 "$mirror/$feed?before=$tag" -o "$private/feed"
    cmp "previous/mirror-$feed" "$private/feed"
done
stage=$("${connect[@]}" "umask 077; mktemp -d '$mirror_dir/.release.XXXXXXXX'")
# Avoid treating an unexpected shell banner as a path or remote command.
[[ "$stage" =~ ^/opt/ravelin-audio/macos-updates/\.release\.[a-zA-Z0-9]+$ ]]
# Ship only the files for the two active feeds. Reusing an old artifact
# directory must not republish a legacy universal installer or its feed.
installers=(Audio2TXT-*-macOS-arm64.dmg Audio2TXT-*-macOS-x86_64.dmg)
tar -cf - "${installers[@]}" release.sha256 mirror/appcast-{arm64,x86_64}.xml previous/mirror-appcast-{arm64,x86_64}.xml | "${connect[@]}" "tar -xf - -C '$stage'"
"${connect[@]}" "bash -s -- '$mirror_dir' '$stage'" <<'MIRROR_ASSETS'
set -euo pipefail
base=$1
stage=$2
cd "$stage"
# The source archive is published on GitHub and is not copied to the mirror.
grep '\.dmg$' release.sha256 | sha256sum -c -
exec 9>"$base/.publish.lock"
flock -x 9
for feed in appcast-arm64.xml appcast-x86_64.xml; do
    cmp "previous/mirror-$feed" "$base/$feed"
done
for file in Audio2TXT-*.dmg; do
    [[ ! -e "$base/$file" ]]
    install -m 0644 "$file" "$base/.$file.pending"
    mv "$base/.$file.pending" "$base/$file"
done
MIRROR_ASSETS

# Confirm both destinations while the old feed still serves existing clients.
# GitHub publishes the prepared draft only after checking its stored assets.
printf '%s\n' "${RELEASE_NOTES:-Audio2TXT ${tag#macos-v} для macOS.}" > "$private/notes.md"
gh release create "$tag" -R "$repo" --target "$commit" --draft --title "Audio2TXT ${tag#macos-v} для macOS" \
    --notes-file "$private/notes.md" "${installers[@]}" ffmpeg-portable-source.tar.gz
gh release view "$tag" -R "$repo" --json assets > "$private/github-assets.json"
while read -r digest file; do
    [[ "$(jq -r --arg file "$file" '.assets[]|select(.name==$file)|.digest' "$private/github-assets.json")" == "sha256:$digest" ]]
    if [[ "$file" == *.dmg ]]; then
        curl -fsSL --retry 2 --max-time 150 "$mirror/$file" -o "$private/download"
        cmp "$file" "$private/download"
    fi
done < release.sha256
gh release edit "$tag" -R "$repo" --draft=false --latest

while read -r digest file; do
    curl -fsSL --retry 2 --max-time 150 "$github/$tag/$file" -o "$private/download"
    cmp "$file" "$private/download"
done < release.sha256
# Recheck GitHub after upload, because another release could have finished
# while these installers were transferring.
for feed in appcast-arm64.xml appcast-x86_64.xml; do
    curl -fsSL --retry 2 --max-time 25 "$github/macos-updates/$feed?activate=$tag" -o "$private/feed"
    cmp "previous/github-$feed" "$private/feed"
done
gh release upload macos-updates -R "$repo" --clobber github/appcast-arm64.xml github/appcast-x86_64.xml
for feed in appcast-arm64.xml appcast-x86_64.xml; do
    curl -fsSL --retry 2 --max-time 25 "$github/macos-updates/$feed?verify=$tag" -o "$private/feed"
    cmp "github/$feed" "$private/feed"
done

"${connect[@]}" "bash -s -- '$mirror_dir' '$stage'" <<'MIRROR_FEEDS'
set -euo pipefail
base=$1
stage=$2
exec 9>"$base/.publish.lock"
flock -x 9
for feed in appcast-arm64.xml appcast-x86_64.xml; do
    cmp "$stage/previous/mirror-$feed" "$base/$feed"
done
for feed in appcast-arm64.xml appcast-x86_64.xml; do
    install -m 0644 "$stage/mirror/$feed" "$base/.$feed.pending"
    mv "$base/.$feed.pending" "$base/$feed"
done
MIRROR_FEEDS
for feed in appcast-arm64.xml appcast-x86_64.xml; do
    curl -fsSL --retry 2 --max-time 25 "$mirror/$feed?verify=$tag" -o "$private/feed"
    cmp "mirror/$feed" "$private/feed"
done
gh release view "$tag" -R "$repo" --json url --jq .url
