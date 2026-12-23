#!/bin/sh
# CLT-only local app wrapper. Build first; never changes a library or launches the app.
# SYNCR_BUILD_CONFIG=release wraps a `swift build -c release` executable instead of the debug one.
# Signed with this Mac's own certificate when signing-identity.sh made one, else ad hoc (`-`), which macOS takes for a new app each
# build and forgets its permissions. SYNCR_SIGN_IDENTITY names another.
set -eu
cd "$(dirname "$0")"
out=${1:-/tmp/Syncr-local.app}
config=${SYNCR_BUILD_CONFIG:-debug}
local_identity='Syncr Local Signing'
security find-certificate -c "$local_identity" >/dev/null 2>&1 || local_identity=-
identity=${SYNCR_SIGN_IDENTITY:-$local_identity}
case "$out" in *.app) ;; *) echo 'Output must end in .app' >&2; exit 1 ;; esac
case "$config" in debug|release) ;; *) echo 'SYNCR_BUILD_CONFIG must be debug or release' >&2; exit 1 ;; esac
[ ! -e "$out" ] || { echo 'Refusing to replace an existing path' >&2; exit 1; }
# A release without them looks whole and cannot sign in or answer through pi-ai, and its helper hides the one in a source tree.
if [ "$config" = release ] && [ ! -d ../companion-helper/node_modules/@earendil-works/pi-ai ]; then
  echo 'No companion helper packages: run `npm ci --omit=dev` in code/companion-helper first.' >&2; exit 1
fi
version=$(sh ../../scripts/version.sh version)
build=$(sh ../../scripts/version.sh build)
# The debug control file drives the app from outside, so a release bundle never carries it, nor the hitch recorder. The latency
# harness builds a release executable with the debug control (`-Xswiftc -DSYNCR_DEBUG_CONTROL`) and leaves it where this script looks.
if [ "$config" = release ]; then sh check-release-symbols.sh .build/release/SyncrMac; fi
mkdir -p "$out/Contents/MacOS" "$out/Contents/Frameworks" "$out/Contents/Resources"
cp Info.plist "$out/Contents/Info.plist"
# Stamp the one version before signing: editing the plist afterwards would break the seal.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$out/Contents/Info.plist"
cp Resources/Syncr.icns "$out/Contents/Resources/"
if [ -d ../companion-helper ]; then
  mkdir -p "$out/Contents/Resources/companion-helper"
  cp ../companion-helper/main.ts ../companion-helper/helper.ts ../companion-helper/package.json ../companion-helper/package-lock.json "$out/Contents/Resources/companion-helper/"
  if [ -d ../companion-helper/node_modules ]; then
    cp -R ../companion-helper/node_modules "$out/Contents/Resources/companion-helper/node_modules"
    # Development packages (the offline trial's) stay out: the bundle carries only what `npm ls --omit=dev` lists.
    # npm needs the real path: through a link such as /tmp it does not know the copied packages and tries to download them all.
    npm prune --prefix "$(cd "$out/Contents/Resources/companion-helper" && pwd -P)" --omit=dev --offline --ignore-scripts --no-audit --no-fund
  fi
fi
cp ".build/$config/SyncrMac" "$out/Contents/MacOS/"
cp Native/libsyncr_core.dylib "$out/Contents/Frameworks/"
# SwiftPM leaves rpaths into this checkout (`Native/`, the build folder) and the toolchain. Ahead of Frameworks, one makes the app load
# that copy of the core instead of its own, and each carries a local path into a release. The app loads only the core through @rpath,
# so they all go.
exe="$out/Contents/MacOS/SyncrMac"
rpaths() { otool -l "$1" | awk '$1 == "cmd" { rpath = $2 == "LC_RPATH" } rpath && $1 == "path" { sub(/^ *path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print }'; }
rpaths "$exe" | while IFS= read -r path; do install_name_tool -delete_rpath "$path" "$exe"; done
install_name_tool -add_rpath @executable_path/../Frameworks "$exe"
left=$(rpaths "$exe")
[ "$left" = "@executable_path/../Frameworks" ] || { printf 'The bundled app must have only the Frameworks rpath; it has:\n%s\n' "$left" >&2; exit 1; }
codesign --force --sign "$identity" "$out/Contents/Frameworks/libsyncr_core.dylib"
codesign --force --sign "$identity" "$out"
printf '%s\n' "$out"
