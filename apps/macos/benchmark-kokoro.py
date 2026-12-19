"""Measure sandboxed workers with a verified, extracted Kokoro pack on macOS."""
import array
import hashlib
import json
import math
import os
import struct
import subprocess
import sys
import time
from pathlib import Path

PHRASES = [
    b"Ready to practice?",
    b"Let's practice ordering a cup of coffee.",
    b"Good morning!",
    b"Could you tell me where to find the nearest train station, please?",
    b"What kind of coffee would you like?",
]


def measure(worker, model, phrases=PHRASES):
    start = time.monotonic()
    p = subprocess.Popen([str(Path(worker).resolve()), "kokoro"], cwd=model,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    times, frames, hashes = [], [], []
    try:
        for text in phrases:
            p.stdin.write(struct.pack("<III", len(text), 3, 98) + text)
            p.stdin.flush()
            size, = struct.unpack("<I", p.stdout.read(4))
            if not 0 < size <= 24000 * 120 * 4 or size % 4:
                raise ValueError("invalid PCM size")
            data = p.stdout.read(size)
            times.append(round(time.monotonic() - start, 4))
            samples = array.array("f", data)
            if len(data) != size or not all(map(math.isfinite, samples)) or max(samples) < 0.001:
                raise ValueError("invalid PCM")
            frames.append(len(samples))
            hashes.append(hashlib.sha256(data).hexdigest()[:16])
            start = time.monotonic()
        p.stdin.close()
        _, status, usage = os.wait4(p.pid, 0)
        p.returncode = os.waitstatus_to_exitcode(status)
        if p.returncode:
            raise RuntimeError(p.returncode)
    finally:
        if p.returncode is None:
            p.kill()
            p.wait()
        p.stdout.close()
    return dict(cold=times[0], warm=times[1:], totalWarm=round(sum(times[1:]), 4),
                cpu=round(usage.ru_utime + usage.ru_stime, 3),
                peakMiB=round(usage.ru_maxrss / 2**20, 2), frames=frames, hashes=hashes)


if __name__ == "__main__":
    if sys.argv[1:2] == ['--compare-first']:
        previous, current, directory = sys.argv[2:]
        texts = [b"That's great, Alex!", b"Great question!", b"Where are you from?"]
        for i in range(6):
            for name, path in ([('base', previous), ('new', current)][::1 if i % 2 == 0 else -1]):
                r = measure(path, directory, texts)
                print(json.dumps(dict(r, mode=name, trial=i)), flush=True)
    else:
        print(json.dumps(measure(*sys.argv[1:])), flush=True)
