#!/bin/sh
set -eu
cd "$(dirname "$0")"
core=../core/generated
# The app links an optimised core by default (the generated host library is a debug build and makes
# tessellation several times slower). Same source, same API: the bindings' UniFFI checksums still match.
# SYNCR_CORE_PROFILE=debug copies the generated host library instead. Only writes to the core's target/.
# SYNCR_SKIP_CARGO=1 skips invoking cargo when you know only Swift changed.
profile=${SYNCR_CORE_PROFILE:-release}
if [ "$profile" = release ]; then
    if [ "${SYNCR_SKIP_CARGO:-0}" != 1 ]; then
        # ld-prime pads nothing after an odd indirect symbol table and the dylib is rejected; a 14.0 target makes it use chained fixups.
        # Only the core's own link takes it: as MACOSX_DEPLOYMENT_TARGET it reaches the proc-macro crates too, and a clean build then fails on them.
        (cd ../core && cargo rustc --release --locked --lib -- -C link-arg=-mmacosx-version-min=14.0)
    fi
    lib=../core/target/release/libsyncr_core.dylib
else
    lib="$core/host/libsyncr_core.dylib"
fi
for file in "$core/swift/syncr_core.swift" "$core/swift/syncr_coreFFI.h" "$core/swift/syncr_coreFFI.modulemap" "$lib"; do
    test -f "$file" || { echo "Missing $file; generate core Swift host bindings first" >&2; exit 1; }
done
# Both folders hold only ignored copies, so a fresh clone has neither.
mkdir -p Sources/SyncrCore Native/include
# Copy only when bytes differ so unchanged files keep their mtime and SwiftPM does not
# recompile SyncrCore (21k+ lines) and every target that imports it.
copy_if_changed() {
    if [ ! -f "$2" ] || ! cmp -s "$1" "$2"; then
        cp "$1" "$2"
    fi
}
copy_if_changed "$core/swift/syncr_core.swift" Sources/SyncrCore/syncr_core.swift
copy_if_changed "$core/swift/syncr_coreFFI.h" Native/include/syncr_coreFFI.h
# SwiftPM reads a C target's module map only under this name.
copy_if_changed "$core/swift/syncr_coreFFI.modulemap" Native/include/module.modulemap
# install_name_tool modifies the copy in place, so compare the source library's digest against the
# stamp of the copy we already prepared.
stamp=Native/.libsyncr_core.dylib.sha256
digest=$(shasum -a 256 "$lib" | awk '{print $1}')
prev=$(cat "$stamp" 2>/dev/null || true)
if [ ! -f Native/libsyncr_core.dylib ] || [ "$digest" != "$prev" ]; then
    # Remove first: overwriting a signed library in place keeps its inode, and macOS then kills
    # install_name_tool (and anything loading the copy) on the stale signature.
    rm -f Native/libsyncr_core.dylib "$stamp"
    cp "$lib" Native/
    # The core's host artifact carries its Rust build-directory install name. Rewrite only
    # this private copy so the executable resolves it from the package-local rpath.
    install_name_tool -id @rpath/libsyncr_core.dylib Native/libsyncr_core.dylib
    stroff=$(otool -l Native/libsyncr_core.dylib | awk '/LC_SYMTAB/ {f=1} f && $1=="stroff" {print $2; exit}')
    if [ $((stroff % 8)) -ne 0 ]; then
        rm -f Native/libsyncr_core.dylib
        echo "prepare.sh: Native/libsyncr_core.dylib has a mis-aligned string pool (LC_SYMTAB stroff $stroff is not 8-aligned): the ld-prime legacy LC_DYLD_INFO bug. Link the core with -mmacosx-version-min=14.0 (see above)." >&2
        exit 1
    fi
    printf '%s\n' "$digest" > "$stamp"
fi
