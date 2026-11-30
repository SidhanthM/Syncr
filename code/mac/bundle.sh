#!/bin/sh
# CLT-only local app wrapper. Build first; never changes a library or launches the app.
# SYNCR_BUILD_CONFIG=release wraps a `swift build -c release` executable instead of the debug one.
# SYNCR_SIGN_IDENTITY defaults to an ad-hoc signature that only this Mac trusts.
set -eu
cd "$(dirname "$0")"
out=${1:-/tmp/Syncr-local.app}
config=${SYNCR_BUILD_CONFIG:-debug}
identity=${SYNCR_SIGN_IDENTITY:--}
case "$out" in *.app) ;; *) echo 'Output must end in .app' >&2; exit 1 ;; esac
case "$config" in debug|release) ;; *) echo 'SYNCR_BUILD_CONFIG must be debug or release' >&2; exit 1 ;; esac
[ ! -e "$out" ] || { echo 'Refusing to replace an existing path' >&2; exit 1; }
version=$(sh ../../scripts/version.sh version)
build=$(sh ../../scripts/version.sh build)
# The debug control file drives the app from outside, so a release bundle never carries it, nor the hitch recorder. The latency
# harness builds a release executable with the debug control (`-Xswiftc -DSYNCR_DEBUG_CONTROL`) and leaves it where this script looks.
if [ "$config" = release ]; then sh check-release-symbols.sh .build/release/SyncrMac; fi
# The companion's resources (the picture patterns). Without them where its generated accessor (`Bundle.module`) looks, the app dies the
# first time it loads them. Swift Build's accessor (the default from Swift 6.4) looks in Contents/Resources. The older native build
# system's looks only in the .app's root, where codesign allows nothing, and in the build folder: such a build is not wrapped.
resources=".build/$config/SyncrCompanion_SyncrCompanion.bundle"
[ -d "$resources" ] || { echo "Missing $resources, the companion's resources; build first" >&2; exit 1; }
if grep -aq 'could not load resource bundle: from' ".build/$config/SyncrMac"; then
  echo "SyncrMac was built by SwiftPM's native build system, which looks for resource bundles only in the app's root, where codesign rejects them. Build with Swift Build (Swift 6.4's default, or --build-system swiftbuild)." >&2
  exit 1
fi
mkdir -p "$out/Contents/MacOS" "$out/Contents/Frameworks" "$out/Contents/Resources"
cp Info.plist "$out/Contents/Info.plist"
# Stamp the one version before signing: editing the plist afterwards would break the seal.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$out/Contents/Info.plist"
cp Resources/Syncr.icns "$out/Contents/Resources/"
cp -R "$resources" "$out/Contents/Resources/"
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
