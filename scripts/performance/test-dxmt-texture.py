#!/usr/bin/env python3
"""Check full D3D11 readback and Metal texture layout on macOS without a VM.

    python3 scripts/performance/test-dxmt-texture.py DXMT BASELINE CANDIDATE

Use a DXMT 1fe2e752 source tree with the native headers submodule and
two matching native dylibs (or their directories). The probe borrows its
own Metal textures using the internal C++ accessors for this revision.
"""
import argparse
import csv
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
draw = runpy.run_path(str(HERE / "test-dxmt-draw.py"))


def build(root, baseline, tmp):
    fixtures = root / "tests/native"
    for name, expected in draw["FIXTURES"].items():
        if draw["digest"](fixtures / name) != expected:
            raise ValueError(f"Unexpected DXMT fixture {name}")
    source = HERE / "dxmt-texture.cpp"
    exe = tmp / "dxmt-texture"
    env = dict(os.environ, TMPDIR=str(tmp), CLANG_MODULE_CACHE_PATH=str(tmp / "modules"))
    compiler = ["xcrun", "clang++", "-std=c++20", "-O1"]
    subprocess.run(compiler + ["-x", "objective-c++", "-c", source, "-o", "metal.o"],
                   check=True, cwd=tmp, env=env)
    includes = ["-I", fixtures]
    for folder in ("include", "libs", "include/native/windows", "include/native/directx",
                   "src/d3d11", "src/dxgi", "src/airconv", "src/dxmt", "src/winemetal",
                   "src/util", "subprojects/directx-native/include"):
        includes += ["-isystem", root / folder]
    subprocess.run(compiler + includes + [
        "-fblocks", "-DNOMINMAX", "-D_WIN32_WINNT=0xa00", "-DDXMT_PAGE_SIZE=4096",
        "-DDXMT_NATIVE=1", "-DDXMT_NO_PRIVATE_SYMBOLS=1", source, "metal.o", baseline,
        "-framework", "Metal", "-framework", "Foundation", "-o", exe,
    ], check=True, cwd=tmp, env=env)
    return exe


def run(exe, library, label):
    env = dict(os.environ, DYLD_LIBRARY_PATH=str(library.parent), DXMT_SHADER_CACHE="0",
               DXMT_LOG_LEVEL="none", DXMT_LOG_PATH="none", TMPDIR=str(exe.parent))
    result = subprocess.run([exe, label], cwd=exe.parent, env=env, timeout=45, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"{label} failed ({result.returncode})\n{result.stderr}{result.stdout}")
    loaded = [line[5:] for line in result.stderr.splitlines() if line.startswith("DXMT=")]
    if len(loaded) != 1 or not library.samefile(loaded[0]):
        raise RuntimeError(f"Unexpected DXMT library for {label}")
    rows = list(csv.reader(result.stdout.splitlines()))
    if len(rows) != 21 or any(len(row) != 8 for row in rows):
        raise ValueError("Incomplete texture run")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("dxmt", type=Path)
    parser.add_argument("baseline", type=draw["library"])
    parser.add_argument("candidate", type=draw["library"])
    args = parser.parse_args()
    libs = [args.baseline, args.candidate]
    hashes = [draw["digest"](lib) for lib in libs]
    if hashes[0] == hashes[1]:
        parser.error("Both libraries are identical")
    with tempfile.TemporaryDirectory() as temp:
        exe = build(args.dxmt.resolve(), args.baseline, Path(temp))
        before = run(exe, args.baseline, "baseline")
        after = run(exe, args.candidate, "candidate")
    if [draw["digest"](lib) for lib in libs] != hashes:
        raise RuntimeError("Library changed during the run")
    print("case,subresource,width,height,pitch,apple9-arm64,baseline-optimized,candidate-optimized,crc32")
    for a, b in zip(before, after):
        if a[:6] != b[:6] or a[-1] != b[-1]:
            raise ValueError(f"Texture mismatch {a} / {b}")
        print(",".join([*a[:7], b[6], b[7]]))
    if after[0][5] == "0":
        print("Apple9 optimization unavailable on this device. Only default layout exercised.")
    print("PASS full readback and Metal flags", *hashes)


if __name__ == "__main__":
    main()
