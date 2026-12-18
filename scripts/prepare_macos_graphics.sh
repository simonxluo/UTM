#!/bin/sh
# Use a temporary index to accept either pristine or exactly patched sources.
set -eu
patches=$(cd "$(dirname "$0")/../patches" && pwd -P)
scratch=$(mktemp -d)
trap 'rm -f "$scratch/index" "$scratch/index.lock"; rmdir "$scratch"' EXIT

prepare() (
    cd "$1"
    if [ ! -d .git ] || [ "$(git rev-parse HEAD)" != "$2" ] || ! git diff --cached --quiet HEAD --; then
        echo "Expected a checkout at $2 without staged changes in $PWD" >&2
        exit 1
    fi
    export GIT_INDEX_FILE="$scratch/index"
    git read-tree HEAD
    git apply --cached --whitespace=error "$patches/$3"
    if ! git diff --quiet --; then
        if ! git diff --quiet HEAD --; then
            echo "Modified graphics sources in $PWD. Use a clean dependency checkout." >&2
            exit 1
        fi
        git apply --whitespace=error "$patches/$3"
        git diff --exit-code --quiet --
    fi
    git diff --check HEAD --
)

prepare "$1" dd0652b13e589c4c124ea79123a3adcd85173f4f virglrenderer-dd0652b1.patch
prepare "$2" 1fe2e752c98207518a99c9322482f63ebb9f0232 dxmt-1fe2e752.patch
