"""Run a single local validation command under the Web refactor's Linux limits."""
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

MIB = 1024 ** 2
GIB = 1024 * MIB


def available():
    with open('/proc/meminfo') as info:
        for line in info:
            if line.startswith('MemAvailable:'):
                return int(line.split()[1]) * 1024
    raise RuntimeError('MemAvailable unavailable')


def group_rss(groups):
    # Track descendants that create their own process group (e.g. Git workers).
    processes = {}
    for stat in Path('/proc').glob('[0-9]*/stat'):
        try:
            fields = stat.read_bytes().rsplit(b')', 1)[1].split()
            processes[int(stat.parent.name)] = (int(fields[1]), int(fields[2]), int(fields[21]))
        except (FileNotFoundError, ProcessLookupError):
            continue
    while True:
        members = {pid for pid, (_, group, _) in processes.items() if group in groups}
        children = {group for parent, group, _ in processes.values() if parent in members}
        if children <= groups:
            break
        groups.update(children)
    return sum(processes[pid][2] for pid in members) * os.sysconf('SC_PAGE_SIZE')


def limit_child():
    os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
    os.nice(15)


def main(args):
    if not args:
        sys.exit('usage: python3 scripts/guard-web-test.py COMMAND [ARG...]')
    command = args[1:2] if args[0] == 'moon' else []
    if command == ['-C']:
        command = args[3:4]
    if command in (['test'], ['check'], ['build']):
        args.extend(['-j', '1'])
    timeout = 300 if command == ['test'] and '--build-only' not in args else 120
    if available() < 12 * GIB:
        sys.exit('Less than 12 GiB available, skipping')
    start = time.monotonic()
    peak = 0
    proc = subprocess.Popen(args, start_new_session=True, preexec_fn=limit_child)
    groups = {proc.pid}
    try:
        while proc.poll() is None:
            sampled = time.monotonic()
            peak = max(peak, group_rss(groups))
            if peak >= 3 * GIB:
                sys.exit('Process group reached 3 GiB RSS')
            if available() <= 11 * GIB:
                sys.exit('Available memory reached 11 GiB')
            if time.monotonic() - start >= timeout:
                sys.exit(f'Timeout after {timeout}s')
            time.sleep(max(0, sampled + 0.04 - time.monotonic()))
        return proc.returncode
    finally:
        for group in groups:
            try:
                os.killpg(group, signal.SIGKILL)
            except ProcessLookupError:
                pass
        proc.wait()
        while group_rss(groups):
            time.sleep(0.04)
        print(f'Peak RSS {peak / MIB:.1f} MiB, {time.monotonic() - start:.2f}s', file=sys.stderr)


if __name__ == '__main__':
    with open(__file__) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        signal.signal(signal.SIGTERM, lambda *_: sys.exit('Terminated'))
        sys.exit(main(sys.argv[1:]))
