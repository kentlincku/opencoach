"""Compare signed workers on the same two public Tiny.en test fixtures.

Run each mode as a separate process so peak RSS does not include previous
workers. First call includes launch, each subsequent call includes pipe I/O.
No user recordings, model download, UI activation or microphone permissions.
"""
import argparse
import array
import json
import math
import pathlib
import re
import resource
import statistics
import struct
import subprocess
import time
import wave


def clip(path):
    with wave.open(str(path), 'rb') as source:
        assert (source.getframerate(), source.getnchannels(), source.getsampwidth()) == (16000, 1, 2)
        samples = array.array('h', source.readframes(source.getnframes()))
    return array.array('f', (v / 32768 for v in samples)).tobytes()


def words(text):
    return re.findall("[a-z0-9']+", text.lower())


def edits(reference, actual):
    prev = list(range(len(actual)+1))
    for i, token in enumerate(reference, 1):
        row = [i]
        for j, other in enumerate(actual, 1):
            row.append(min(prev[j]+1, row[-1]+1, prev[j-1]+(other != token)))
        prev = row
    return prev[-1]


def run():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=pathlib.Path)
    parser.add_argument("fixtures", type=pathlib.Path)
    parser.add_argument("mode", choices=["cpu", "metal", "coreml", "both", "int8"])
    parser.add_argument("--int8-dir", type=pathlib.Path)
    parser.add_argument("--rounds", type=int, default=100)
    args = parser.parse_args()
    assert args.rounds >= 2
    refs = dict(line.split(maxsplit=1) for line in (args.fixtures/'trans.txt').read_text().splitlines() if line)
    cases = [(clip(args.fixtures / f), words(refs[f])) for f in ('0.wav', '1.wav')]
    contents = args.app.resolve() / 'Contents'
    if args.mode == 'int8':
        assert args.int8_dir
        cmd = [contents/'MacOS/VoiceWorker', 'whisper']
    else:
        cmd = [contents/'Helpers/WhisperAccelerator.app/Contents/MacOS/WhisperAccelerator', args.mode]
    start = time.perf_counter()
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          cwd=args.int8_dir if args.mode == 'int8' else '/', env={'LANG':'en_US.UTF-8'}) as p:
        times = []
        errors = []
        seen = set()
        for i in range(args.rounds + 1):
            index = max(0, i-1) % len(cases)
            data, reference = cases[index]
            if i:
                start = time.perf_counter()
            p.stdin.write(struct.pack('<III', len(data), 0, 100) + data)
            p.stdin.flush()
            header = p.stdout.read(4)
            if len(header) != 4:
                raise RuntimeError(f"worker ended: {p.stderr.read(1024)!r}")
            size, = struct.unpack('<I', header)
            assert 0 < size <= 16384
            result = p.stdout.read(size).decode()
            times.append(round((time.perf_counter()-start)*1000, 2))
            if i:
                seen.add((index, result))
                errors.append(edits(reference, words(result)))
        p.stdin.close()
        assert p.wait(timeout=5) == 0
        detail = p.stderr.read().decode().strip()
    used = resource.getrusage(resource.RUSAGE_CHILDREN)
    warm = times[1:]
    print(json.dumps(dict(mode=args.mode, backend=detail, first_ms=times[0],
                          p50_ms=statistics.median(warm), p95_ms=sorted(warm)[math.ceil(.95*len(warm))-1],
                          peak_MiB=round(used.ru_maxrss/1048576,1),
                          cpu_s=round(used.ru_utime+used.ru_stime,3),
                          ref_words=[len(c[1]) for c in cases], errors=errors,
                          transcripts=sorted(seen), warm_ms=warm)))


if __name__ == "__main__":
    run()
