#!/bin/bash
set -euo pipefail

macos_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$macos_dir/.." && pwd)
# A picker running from this bundle is restarted after the swap (M-809) unless
# --no-restart or INTERDIMUX_NO_RESTART=1. restart.sh selects only this exact
# bundle's resident picker, never one from another path or an automation run.
restart=1
for argument in "$@"; do
  case $argument in
    --no-restart) restart=0 ;;
    *) echo 'usage: build.sh [--no-restart]' >&2; exit 2 ;;
  esac
done
if [[ ${INTERDIMUX_NO_RESTART:-} == 1 ]]; then restart=0; fi
# build.sh copied on its own (tests/test_cargo_artifacts.py) has no restart.sh.
if [[ ! -f $macos_dir/restart.sh ]]; then restart=0; fi
if [[ $(uname -s) != Darwin ]]; then
  echo 'The native picker requires macOS 13 or later.' >&2
  exit 1
fi
for tool in cargo xcrun; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Missing $tool; install Rust and the Xcode Command Line Tools before building." >&2
    exit 1
  fi
done

build="$macos_dir/build"
app="$build/Interdimux Picker.app"
mkdir -p "$build"
stage=$(mktemp -d "$build/.bundle.XXXXXX")
cleanup() {
  if [[ -d "$stage/previous.app" && ! -e "$app" ]]; then
    mv "$stage/previous.app" "$app"
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
bundle="$stage/Interdimux Picker.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources"

# An explicit host target overrides both environment and Cargo config targets.
# With --target Cargo writes under target/<host>, never target/release.
host=$(cargo --version --verbose | sed -n 's/^host: //p')
case "$host" in
  ''|*[!a-zA-Z0-9_-]*) echo "Cannot determine Cargo's host target." >&2; exit 1 ;;
esac
cargo build --release --locked --features macos-picker --target "$host" \
  --manifest-path "$root/rust/Cargo.toml" --target-dir "$root/rust/target"
helper="$root/rust/target/$host/release/imux"
[ -x "$helper" ] || { echo 'Cargo did not produce the host helper.' >&2; exit 1; }
# `imux macos-poke` inherits the Rex server's environment, so a shipped helper
# must not let it choose what to exec: the debug-only test override's name
# must be absent (rust/src/mac_poke.rs).
if grep -aq INTERDIMUX_POKE_OPEN "$helper"; then
  echo 'The release helper reads INTERDIMUX_POKE_OPEN; it must not be bundled.' >&2
  exit 1
fi
# Preserve the ordinary frontend's canonical path too. Copy to a sibling first
# so an existing helper is replaced only after the new copy is complete.
mkdir -p "$root/rust/target/release"
published=$(mktemp "$root/rust/target/release/.imux.XXXXXX")
if ! cp -p "$helper" "$published" || ! mv -f "$published" "$root/rust/target/release/imux"; then
  rm -f "$published"
  exit 1
fi
MACOSX_DEPLOYMENT_TARGET=13.0 xcrun swiftc -O \
  -target "$(uname -m)-apple-macosx13.0" \
  "$macos_dir"/Sources/*.swift -framework AppKit \
  -o "$bundle/Contents/MacOS/InterdimuxPicker"
cp "$helper" "$bundle/Contents/Helpers/imux"
cp "$macos_dir/Info.plist" "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist" >/dev/null
# open.sh compares the stamp's mtime with the sources; the content is a UTC
# build id that the open trace records to tell builds apart without a path.
date -u +%Y%m%dT%H%M%SZ > "$bundle/Contents/Resources/build-stamp"
# Feature marker for the Rex action: this bundle's picker listens on its
# trigger socket and its helper has `imux macos-poke`. Older bundles lack it,
# so the action keeps starting `open` for them.
touch "$bundle/Contents/Resources/socket-trigger"
# Feature marker for the Rex integration's config-load prewarm (M-809): this
# picker accepts interdimux-picker://prewarm and --prewarm and stays hidden.
# Older bundles lack it, so loading the configuration never shows them.
touch "$bundle/Contents/Resources/prewarm"
# The shared Rex palette can route directly to each native tool.
touch "$bundle/Contents/Resources/native-tools"

# Find this bundle's resident picker before the swap. A picker launched from
# the new bundle in between is then not a candidate, so it is not stopped.
residents=
if ((restart)); then residents=$(bash "$macos_dir/restart.sh" find "$app") || residents=; fi
# Only replace the generated bundle after both compilers have succeeded.
if [[ -e "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$bundle" "$app"
printf 'Built %s\n' "$app"
# The running picker keeps the old build until it restarts: stop it and
# prewarm the new one, so the next press runs the new build, warm.
if [[ -n $residents ]] && ! bash "$macos_dir/restart.sh" stop "$app" <<<"$residents"; then
  echo 'Could not restart the running picker; choose Quit in its Actions menu (Cmd+K).' >&2
fi
