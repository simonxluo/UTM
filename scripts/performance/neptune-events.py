"""Offline macOS test. Pass clean virglrenderer and directx-native source trees.

Use the revision from patches/sources and its subprojects/directx-native.wrap.
Compare the ring fast path with a synthetic COM callback, not the GPU driver.
"""
from pathlib import Path
import json
import shutil
import statistics
import subprocess
import sys
import tempfile

test = Path(__file__).resolve()
upstream, directx = [Path(p).resolve() for p in sys.argv[1:]]
patch = test.parents[2] / 'patches' / 'virglrenderer-dd0652b1.patch'


def function(folder, filename, name):
    source = (folder / filename).read_text()
    pos = source.index('\n' + name + '(')
    return source[source.rfind('\n', 0, pos) + 1:source.index('\n}', pos)+2] + '\n'


def build(folder, patched):
    folder.mkdir()
    npt = folder / 'src/neptune'
    shutil.copytree(upstream / 'src/neptune', npt)
    if patched:
        subprocess.run(['git', 'apply', '--whitespace=error', patch], check=True, cwd=folder)
        if 'npt_event_unpin_dispatched(ctx, dec)' not in (npt / 'npt_context.c').read_text():
            raise RuntimeError('Neptune patch did not apply to the temporary sources')
    (folder / 'config.h').write_text('''#define HAVE_PTHREAD 1
#define HAVE_SYS_UIO_H 1
#define HAVE_TIMESPEC_GET 1
#define HAVE_DLFCN_H 1
#define ENABLE_NEPTUNE 1
#define HAVE___BUILTIN_EXPECT 1
#define UTIL_ARCH_LITTLE_ENDIAN 1
#define UTIL_ARCH_BIG_ENDIAN 0
''')
    (folder / 'virgl-version.h').touch()
    (folder / 'dispatch.inc').write_text(
        function(npt, 'neptune-protocol/npt_protocol_host_dispatch.h', 'npt_dispatch_command') +
        '__attribute__((noinline))\n' +
        function(npt, 'npt_context.c', 'npt_context_dispatch_one_command'))
    (folder / 'ring.inc').write_text(
        function(npt, 'npt_context.c', 'npt_context_on_ring_seqno_update') +
        function(npt, 'npt_feedback.c', 'npt_feedback_poll') +
        ''.join(function(npt, 'npt_ring.c', name) for name in (
            'npt_ring_init_dispatch', 'npt_ring_store_head', 'npt_ring_submit_cmd')))
    (folder / 'notify.inc').write_text(
        function(npt, 'npt_ring.c', 'npt_ring_current') +
        function(npt, 'npt_ring.c', 'npt_ring_notify_feedback') +
        function(npt, 'npt_context.c', 'npt_context_wake_rings') +
        '__attribute__((noinline))\n' +
        function(npt, 'npt_context.c', 'npt_context_notify_rings_feedback'))
    inc = [folder, npt, directx / 'include'] + [
        upstream / 'src' / sub for sub in ('.', 'mesa', 'mesa/compat', 'gallium/include', 'gallium/auxiliary')]
    cc = ['xcrun', 'clang', '-std=gnu11', '-O3', '-DNDEBUG', '-fvisibility=hidden',
          '-fno-strict-aliasing', '-mmacosx-version-min=12.0',
          '-imacros', 'config.h', '-DHAVE_CONFIG_H=1'] + ['-I' + str(p) for p in inc]
    subprocess.run(cc + ['-fsyntax-only', npt/'npt_context.c', npt/'npt_ring.c'], cwd=folder, check=True)
    exe = folder / 'run'
    subprocess.run(cc + [test.with_suffix('.c'), npt/'npt_event.c', npt/'npt_cs.c',
                         '-Wl,-dead_strip', '-o', exe], cwd=folder, check=True)
    subprocess.run([exe], check=True)
    if patched:
        feedback = folder / 'feedback'
        subprocess.run(cc + [test.with_name('neptune-feedback.c'), '-Wl,-dead_strip', '-o', feedback],
                       cwd=folder, check=True)
        subprocess.run([feedback], check=True, timeout=15)
    flags = ['-DSKIP_SELF_WAKE'] if patched else []
    notify = folder / 'notify'
    subprocess.run(cc + flags + [test.with_name('neptune-notify.c'), '-Wl,-dead_strip', '-o', notify],
                   cwd=folder, check=True)
    subprocess.run([notify], check=True, timeout=10)
    return exe


with tempfile.TemporaryDirectory() as td:
    variants = [build(Path(td) / label, label == 'patched') for label in ('original', 'patched')]
    for stride in (0, 64, 1):
        timings = [[], []]
        for iteration in range(12):
            for i in ((0, 1) if iteration % 2 == 0 else (1, 0)):
                value = subprocess.check_output([variants[i], str(stride)], text=True)
                if iteration >= 2:
                    timings[i].append(float(value))
        before, after = map(statistics.median, timings)
        print(json.dumps(dict(event_stride=stride, original_ns=before, patched_ns=after,
                              reduction_percent=round((1-after/before)*100, 2), trials=timings)))

    for mode in (0, 1, 2):
        # No ring on this thread, just this ring, or this ring plus a peer.
        times = [[], []]
        for run in range(12):
            for i in ((0, 1) if run % 2 == 0 else (1, 0)):
                value = subprocess.check_output([variants[i].with_name('notify'), str(mode)],
                                                text=True, timeout=10)
                if run >= 2:
                    times[i].append(float(value))
        before, after = map(statistics.median, times)
        print(json.dumps(dict(notify_mode=mode, original_ns=before, patched_ns=after,
                              reduction_percent=round((1-after/before)*100, 2), trials=times)))
