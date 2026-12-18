#!/usr/bin/env python3
"""Compare two macOS libdxmt-native.dylib builds without starting a VM.

    python3 scripts/performance/test-dxmt-draw.py DXMT BASELINE CANDIDATE [--benchmark]

DXMT is the pinned source checkout with its DirectX headers submodule.
BASELINE and CANDIDATE are native dylibs or their containing directories.
The default run just checks images. --benchmark runs ten alternating A/B
pairs, with 7 warmups and 32 batches of 2048 draws per case in each process.
"""
import argparse
import csv
import hashlib
import math
import os
from pathlib import Path
from statistics import median
import subprocess
import tempfile

# Fixture files at utmapp/dxmt 1fe2e752c98207518a99c9322482f63ebb9f0232.
FIXTURES = {
    "d3d11_test.cpp": "d0aa730484314243cdb9e66dde30b3a700d2c8133e1c151ce972ecf3fb9a53a5",
    "shaders_dxbc.h": "e26555e2fbab788082252e1f8051bd9108752d9d4361e6ef041805b74e81a8ad",
}
CASES = ("draw", "indexed", "constant-buffer", "viewport", "same-layout",
         "no-resources", "switch-shaders", "switch-cb-srv", "unbind-rebind", "switch-srv")
# New cases from left to right, in equal stripes, with opaque RGBA8 texels.
# White, white/red, red/blue/green/yellow (twice), blue/yellow.
IMAGES = ["ef5e4c4b", "ef5e4c4b", "b4d786e5", "ef5e4c4b", "ef5e4c4b",
          "b83afff4", "d0eea368", "b039fe32", "b039fe32", "425ba486"]


def library(value):
    path = Path(value)
    if path.is_dir():
        path = path / "libdxmt-native.dylib"
    if path.name != "libdxmt-native.dylib" or not path.is_file():
        raise argparse.ArgumentTypeError("Expected libdxmt-native.dylib or its directory")
    return path.absolute()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build(root, baseline, temp):
    fixtures = root / "tests/native"
    for name, expected in FIXTURES.items():
        if digest(fixtures / name) != expected:
            raise ValueError(f"Unexpected {name}, use the pinned DXMT fixtures")
    headers = root / "include/native"
    source = Path(__file__).resolve().with_name("dxmt-draw.cpp")
    exe = temp / "dxmt-draw"
    subprocess.run([
        "xcrun", "clang++", "-std=c++20", "-O2", "-I", fixtures,
        "-isystem", headers / "windows", "-isystem", headers / "directx",
        source, baseline, "-o", exe,
    ], cwd=temp, check=True, env=dict(os.environ, TMPDIR=str(temp), CLANG_MODULE_CACHE_PATH=str(temp / "modules")))
    return exe


def run(exe, lib, benchmark):
    env = dict(os.environ, DYLD_LIBRARY_PATH=str(lib.parent), DXMT_SHADER_CACHE="0",
               DXMT_LOG_LEVEL="none", DXMT_LOG_PATH="none", TMPDIR=str(exe.parent))
    cmd = [exe, "--benchmark"] if benchmark else [exe]
    result = subprocess.run(cmd, env=env, cwd=exe.parent, timeout=60, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"{lib} failed ({result.returncode})\n{result.stderr}{result.stdout}")
    loaded = [s[5:] for s in result.stderr.splitlines() if s.startswith("DXMT=")]
    if len(loaded) != 1 or not lib.samefile(loaded[0]):
        raise RuntimeError(f"Wrong DXMT library for {lib}")
    rows = list(csv.reader(result.stdout.splitlines()))
    checks = [r for r in rows if r[0] != "time"]
    expected = [["bindings", "9eff8e10"], ["depth", "e96ed0bc"]]
    expected += [["image", str(i), crc] for i, crc in enumerate(IMAGES)]
    if checks != expected:
        raise ValueError(f"{lib} image regression: {checks}")
    samples = [[] for _ in CASES]
    for row in rows:
        if row[0] == "time":
            _, mode, submit, complete, cpu = row
            numbers = tuple(map(float, (submit, complete, cpu)))
            if not all(math.isfinite(n) and n > 0 for n in numbers) or numbers[0] > numbers[1]:
                raise ValueError(f"Invalid timing {row}")
            samples[int(mode)].append(numbers)
    if any(len(case) != (32 if benchmark else 0) for case in samples):
        raise ValueError("Incomplete timing results")
    return samples


def report(data):
    # Positive change here means less time. Completion includes submission,
    # a GPU event and the host waiting loop. CPU covers the calling thread only.
    for i, case in enumerate(CASES):
        for col, metric in enumerate(("submit", "complete", "thread-cpu")):
            before, after = [
                [[row[col] for row in block[i]] for block in variant] for variant in data
            ]
            a, b = [median(x for batch in variant for x in batch) for variant in (before, after)]
            pairs = [round(100 * (1 - median(y) / median(x)), 1) for x, y in zip(before, after)]
            print(f"{case} {metric} ns/draw {a:.3f} -> {b:.3f} reduction {100*(1-b/a):.2f}% pairs {pairs}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("dxmt", type=Path)
    parser.add_argument("baseline", type=library)
    parser.add_argument("candidate", type=library)
    parser.add_argument("--benchmark", action="store_true", help="Run the paired timing comparison")
    args = parser.parse_args()
    libs = (args.baseline, args.candidate)
    hashes = [digest(p) for p in libs]
    if hashes[0] == hashes[1]:
        parser.error("Both libraries are identical")
    data = ([], [])
    with tempfile.TemporaryDirectory() as temp:
        exe = build(args.dxmt.resolve(), args.baseline, Path(temp))
        for pair in range(10 if args.benchmark else 1):
            for i in ((1, 0) if pair % 2 else (0, 1)):
                data[i].append(run(exe, libs[i], args.benchmark))
    if hashes != [digest(p) for p in libs]:
        raise RuntimeError("DXMT libraries changed during the run")
    print(f"PASS bindings, depth and all {len(CASES)} draw CRCs", *hashes)
    if args.benchmark:
        report(data)


if __name__ == "__main__":
    main()
