#!/bin/sh
# macOS with Xcode. Pass a CocoaSpice git checkout containing the pinned revision.
set -eu
checkout=${1:?Usage: test-metal-renderer.sh /path/to/CocoaSpice [previous-patch]}
here=$(cd "$(dirname "$0")" && pwd)
patch="$here/../../patches/cocoaspice-e239fab0.patch"
revision=e239fab0828ebafc3a5a973fa84039400d7ac703
work=$(mktemp -d "${TMPDIR:-/tmp}/utm-renderer.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"

git -C "$checkout" archive "$revision" Sources/CocoaSpiceRenderer Sources/CocoaSpice > "$work/source.tar"
for variant in baseline patched; do
    folder="$work/$variant"
    mkdir "$folder"
    tar xf "$work/source.tar" -C "$folder"
    if [ "$variant" = patched ]; then
        git -C "$folder" apply --whitespace=error "$patch"
        git -C "$folder" apply --check --reverse "$patch"
    elif [ -n "${2:-}" ]; then
        git -C "$folder" apply < "$2"
    fi
    printf '%s\n' "$variant"
    xcrun clang -O2 -fobjc-arc -fmodules -fmodules-cache-path="$work/modules" \
        -I"$folder/Sources/CocoaSpiceRenderer" -I"$folder/Sources/CocoaSpiceRenderer/include" \
        -I"$folder/Sources/CocoaSpice/include" "$here/MetalRendererProbe.m" \
        -framework MetalKit -framework Metal -framework CoreFoundation -framework Foundation \
        -o "$folder/render"
    "$folder/render" "$variant"
done

# Test the patched Objective-C methods without requiring a SPICE server or libglib.
cursor="$work/patched/Sources/CocoaSpice"
grep ' BOOL hostCursorEnabled;' "$cursor/include/CSCursor.h" > "$work/host-properties.inc"
sed -n '/NSObject \*hostSession;/,/NSCursor \*hostCursor;/p' "$cursor/CSCursor.m" >> "$work/host-properties.inc"
sed -n '/^- (BOOL)hostCursorEnabled {/,/^#endif/{ /^#endif/!p; }' "$cursor/CSCursor.m" > "$work/host-methods.inc"
xcrun clang -O2 -fobjc-arc -I"$work" "$here/HostCursorProbe.m" -framework AppKit -o "$work/cursor"
"$work/cursor"
