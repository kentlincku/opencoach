"""Run silent two-turn E2E using an already running local Splash. macOS only."""
import ctypes as c
import json
import pathlib
import subprocess
import sys
import time

lib = c.CDLL('/usr/lib/libproc.dylib')
mach = c.CDLL(None)
mach.mach_absolute_time.restype = c.c_uint64
scale = (c.c_uint32 * 2)()
mach.mach_timebase_info(scale)


def uptime():
    return mach.mach_absolute_time() * scale[0] / scale[1] / 1e9


def tree(pid, label):
    # Darwin rusage_info_v2 includes UUID, then 64-bit counters.
    usage = (c.c_uint64 * 32)()
    if lib.proc_pid_rusage(pid, 2, c.byref(usage)):
        return {}
    if not label:
        buf = c.create_string_buffer(256)
        lib.proc_name(pid, buf, len(buf))
        label = buf.value.decode()
    result = {str(pid): [label, usage[8], usage[9]]}
    children = (c.c_int * 64)()
    count = lib.proc_listchildpids(pid, children, c.sizeof(children))
    for child in children[:max(0, count)]:
        if child:
            result.update(tree(child, ''))
    return result


def run(exe, archive, root, server, name, mode):
    out = root / name
    cmd = [exe, '--e2e-qwen', archive, out, '--whisper', mode]
    if name != 'fixtures':
        cmd.append(root / 'fixtures')
    log = root / (name + '.log')
    samples = []
    with log.open('x') as stream:
        with subprocess.Popen(cmd, stdout=stream, stderr=subprocess.STDOUT) as p:
            while p.poll() is None:
                samples.append([uptime(), tree(p.pid, 'App'), tree(server, 'Splash')])
                time.sleep(0.02)
    (root / (name + '.json')).write_text(json.dumps(samples))
    if p.returncode:
        raise RuntimeError(log.read_text())
    report = json.loads((out / 'report.json').read_text())
    expected = 'Whisper ready CoreML=%d Metal=%d' % (mode in ('coreml','both'), mode in ('metal','both'))
    ready = [s for s in log.read_text().splitlines() if s.startswith('Whisper ready')]
    if ready != [expected] or report['backend'] != mode:
        raise ValueError((name, ready))
    for i in (1, 2):
        wav = 'student-%d.wav' % i
        if (out / wav).read_bytes() != (root / 'fixtures' / wav).read_bytes():
            raise ValueError(wav)
    start = report['uptimeOrigin'] + report['turns'][0]['events']['listen']
    end = report['uptimeOrigin'] + report['turns'][1]['events']['reopened']
    live = [(a, b) for t, a, b in samples if start <= t <= end]
    names = {v[0] for a, b in live for v in a.values()}
    expected_names = {'App', 'VoiceWorker', 'WhisperAccelerator'}
    if len(live) < 10 or not expected_names <= names or not all(a and len(b) >= 2 for a, b in live):
        raise ValueError((names, len(live)))
    print(name, ready, len(live), names, flush=True)


if __name__ == '__main__':
    exe, archive, directory, pid = sys.argv[1:]
    root = pathlib.Path(directory)
    if not any(v[0] == 'splash' for v in tree(int(pid), 'Splash').values()):
        raise ValueError('Expected the local Splash listener PID with its inference process')
    root.mkdir()
    for n, order in enumerate(['c', 'cgbm', 'gmcb', 'mbgc', 'bcmg']):
        for key in order:
            mode = dict(c='cpu', g='coreml', m='metal', b='both')[key]
            name = str(n) + '-' + mode if n else 'fixtures'
            run(exe, archive, root, int(pid), name, mode)
