#!/bin/sh
# Patch only the dedicated SwiftPM checkout selected by the macOS build.
set -eu
cd "$(dirname "$0")/.."
packages=${UTM_MACOS_SPICE_PACKAGES:?Set an absolute path to a dedicated package directory}
case "$packages" in
    /*) ;;
    *) echo "UTM_MACOS_SPICE_PACKAGES must be an absolute path." >&2; exit 1 ;;
esac
checkout="$packages/checkouts/CocoaSpice"
patch="$PWD/patches/cocoaspice-e239fab0.patch"
check_paths() {
    if [ -L "$packages" ] || [ -L "$packages/checkouts" ] || [ -L "$checkout" ]; then
        echo "Refusing to patch a linked package directory." >&2
        exit 1
    fi
}
check_paths
if [ ! -d "$checkout" ]; then
    xcodebuild -resolvePackageDependencies -project UTM.xcodeproj -scheme macOS \
        -clonedSourcePackagesDirPath "$packages" -onlyUsePackageVersionsFromResolvedFile
    check_paths
fi
if [ ! -d "$checkout/.git" ] || [ -L "$checkout/.git" ]; then
    echo "Expected an isolated CocoaSpice checkout at $checkout." >&2
    exit 1
fi
cd "$checkout"
if [ -n "$(git ls-files --others -- Sources Package.swift)" ] || ! git diff --cached --quiet HEAD --; then
    echo "Untracked sources or staged changes in CocoaSpice. Use a fresh package directory." >&2
    exit 1
fi
if [ "$(git rev-parse HEAD)" != e239fab0828ebafc3a5a973fa84039400d7ac703 ]; then
    echo "Incompatible CocoaSpice revision. Check Package.resolved and the patch version." >&2
    exit 1
fi

# Compare with a patched index without staging files or resetting local edits.
scratch=$(mktemp -d)
trap 'rm -f "$scratch/index" "$scratch/index.lock"; rmdir "$scratch"' EXIT
export GIT_INDEX_FILE="$scratch/index"
git read-tree HEAD
git apply --cached --whitespace=error "$patch"
if ! git diff --quiet --; then
    if ! git diff --quiet HEAD --; then
        echo "Modified CocoaSpice checkout. Use a fresh package directory." >&2
        exit 1
    fi
    git apply --whitespace=error "$patch"
    git diff --exit-code --quiet --
fi
git diff --check HEAD --
