#!/bin/bash
# Builds Search for Linux and runs it.
#
#   ./Linux/run.sh                 optimised (release) build, then run
#   ./Linux/run.sh --debug         debug build: slow, for chasing bugs
#   ./Linux/run.sh --build-only    lay it out in Linux/.run without starting
#
# CEF wants its libraries and resources beside the executable, so the build
# is laid out in Linux/.run: the binary, CEF's Release/ and Resources/ files
# (linked, not copied), and the interface in UI/ (linked, so editing
# Sources/SearchLinux/UI shows on the next reload).
#
# Environment: SEARCH_GLASS=compositor|wallpaper|off forces the glass mode,
# SEARCH_GPU=0|1|2 forces how Chromium draws (0 software, 1 GPU with shared
# frames, 2 GPU with frames copied; the default is Settings › Performance),
# SEARCH_DARK=1/0 forces dark/light.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
config=release
start=1
for arg in "$@"; do
  case "$arg" in
    --release) config=release ;;
    --debug) config=debug ;;
    --build-only) start=0 ;;
  esac
done

"$here/fetch-cef.sh" >/dev/null
(cd "$here" && swift build -c "$config" --product search)
bin="$(cd "$here" && swift build -c "$config" --show-bin-path)/search"

run="$here/.run"
mkdir -p "$run"
for f in "$here"/.cef/Release/* "$here"/.cef/Resources/*; do
  ln -sfn "$f" "$run/$(basename "$f")"
done
# Copied, not linked: CEF starts its helpers from /proc/self/exe, and the
# resources are found beside that path.
cp -f "$bin" "$run/search"
ln -sfn "$here/Sources/SearchLinux/UI" "$run/UI"
# The Swift runtime goes beside it too (Fedora's Swift has no static one),
# so the build runs on a desktop without Swift installed: it finds them
# through its $ORIGIN rpath.
ldd "$bin" | awk '/libswift|libFoundation|libdispatch|libBlocksRuntime|lib_Foundation/ {print $3}' |
  while read -r lib; do [ -f "$lib" ] && cp -fL "$lib" "$run/"; done

[ "$start" = 1 ] && exec "$run/search"
echo "Laid out in $run"
