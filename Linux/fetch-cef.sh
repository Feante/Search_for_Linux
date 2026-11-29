#!/bin/bash
# Downloads the pinned CEF build for Linux, checks it, and unpacks it into
# Linux/.cef (git-ignored). Run again after changing the pin; it does
# nothing when that version is already unpacked.
#
# The pin moves with Chromium's security releases: take the newest
# "stable" linux64 "minimal" entry from https://cef-builds.spotifycdn.com/index.json
# and copy its name and sha1 here.
set -euo pipefail

CEF_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
CEF_SHA1="ec558d6b418d5e31c8ee630f53c3983128d1cbe0"

here="$(cd "$(dirname "$0")" && pwd)"
dest="$here/.cef"
name="cef_binary_${CEF_VERSION}_linux64_minimal"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/search-linux"

if [ -f "$dest/.version" ] && [ "$(cat "$dest/.version")" = "$CEF_VERSION" ]; then
  echo "CEF $CEF_VERSION already in $dest"
  exit 0
fi

mkdir -p "$cache"
archive="$cache/$name.tar.bz2"
if [ ! -f "$archive" ] || ! echo "$CEF_SHA1  $archive" | sha1sum -c --quiet - 2>/dev/null; then
  echo "Downloading CEF $CEF_VERSION…"
  url="https://cef-builds.spotifycdn.com/$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$name.tar.bz2")"
  curl -fL --retry 3 -o "$archive.part" "$url"
  mv "$archive.part" "$archive"
fi
echo "$CEF_SHA1  $archive" | sha1sum -c --quiet -

rm -rf "$dest" "$dest.part"
mkdir -p "$dest.part"
tar -xjf "$archive" -C "$dest.part" --strip-components=1
echo "$CEF_VERSION" > "$dest.part/.version"
mv "$dest.part" "$dest"
echo "CEF $CEF_VERSION unpacked in $dest"
