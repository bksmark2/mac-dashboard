#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}/.."
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
case "${MACDASH_BUILD_MODE:-debug}" in
  debug) swift_flags=(-Onone); cargo_flags=(); profile=debug ;;
  release) swift_flags=(-O -whole-module-optimization); cargo_flags=(--release); profile=release ;;
  *) print -u2 "MACDASH_BUILD_MODE must be debug or release"; exit 2 ;;
esac
cargo_bin="${CARGO:-cargo}"
if ! command -v "$cargo_bin" >/dev/null 2>&1 && [[ -z "${CARGO:-}" && -x "$HOME/.cargo/bin/cargo" ]]; then
  cargo_bin="$HOME/.cargo/bin/cargo"
fi
"$cargo_bin" build --locked "${cargo_flags[@]}"
temp=$(/usr/bin/mktemp -d)
trap '[[ -d "$temp" ]] && /bin/rm -rf -- "$temp"' EXIT
bundle="$temp/Mac Dashboard.app"
mkdir -p "$bundle/Contents/MacOS"
cp Native/Info.plist "$bundle/Contents/Info.plist"
mkdir -p "$bundle/Contents/Resources"
cp Native/Assets/MacDashboard.icns "$bundle/Contents/Resources/"
/usr/bin/swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 "${swift_flags[@]}" Native/Dashboard.swift Native/FolderNavigation.swift Native/DashboardStyle.swift Native/Cleanup.swift Native/StorageBubbles.swift Native/Performance.swift Native/CoreGrid.swift Native/SpeedTest.swift Native/Processes.swift -o "$bundle/Contents/MacOS/MacBookDashboard"
cp "$CARGO_TARGET_DIR/$profile/macbook-dashboard" "$bundle/Contents/MacOS/macbook-dashboard-engine"
# Use an existing code-signing identity when provided; ad hoc is local development only.
signing_identity="${MACDASH_SIGN_IDENTITY:--}"
/usr/bin/codesign --force --sign "$signing_identity" "$bundle/Contents/MacOS/macbook-dashboard-engine"
/usr/bin/codesign --force --sign "$signing_identity" "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
output_dir="${MACDASH_OUTPUT_DIR:-$PWD/build}"
mkdir -p -- "$output_dir"
output="$output_dir/Mac Dashboard.app"
[[ ! -e "$output" && ! -L "$output" ]] || { print -u2 "A build already exists at $output"; exit 1; }
mv "$bundle" "$output"
print "$output"
