#!/usr/bin/env python3
"""Run a benchmark under a sampled macOS memory/deadline guard.

This is an external safety monitor, not an OS-enforced memory quota. The child
can overshoot between samples. Its monitor time is not benchmark phase timing.
"""
import argparse
import ctypes
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


class Usage(ctypes.Structure):
    _fields_ = [('uuid', ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in
        ('user_time', 'system_time', 'idle_wakeups', 'interrupt_wakeups', 'pageins',
         'wired_size', 'resident_size', 'phys_footprint', 'start_time', 'exit_time')]


# Membership comes from the memory stage's libproc enumeration: the child's
# process group plus every descendant through the parent-pid tree. Playwright
# starts Chromium in its own session, so a process-group-only view (the former
# `ps -axo pid=,pgid=` scan) never saw the browser and the recorded
# peak_group_footprint_bytes of the timing stages excluded it. No helper
# process is spawned per sample.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'memory'))
from memory_monitor import members as tree_members  # noqa: E402


def members(group):
    return sorted(tree_members(group))


def stop(child):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            break
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass
        if not members(child.pid):
            break
    child.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('--seconds', type=float, default=1800)
    parser.add_argument('--memory-gib', type=float, default=12)
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ['--'] else args.command
    assert command and args.seconds > 0 and args.memory_gib > 0
    assert sys.platform == 'darwin', 'This footprint monitor requires macOS/libproc'
    args.out.mkdir(parents=True, exist_ok=True)
    record_path = args.out / 'guard.json'
    assert not record_path.exists(), 'Never overwrite a previous guarded run'
    lib = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
    lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    lib.proc_pid_rusage.restype = ctypes.c_int

    def usage(pid):
        value = Usage()
        if lib.proc_pid_rusage(pid, 0, ctypes.byref(value)) != 0:
            return None
        return dict(pid=pid, footprint_bytes=value.phys_footprint, rss_bytes=value.resident_size)

    own = usage(os.getpid())
    assert own and own['footprint_bytes'] > 0, 'Memory monitor unavailable'
    record = dict(command=command, cwd=str(Path.cwd()),
        started_utc=datetime.now(timezone.utc).isoformat(),
        r_gc_mem_grow=os.getenv('R_GC_MEM_GROW', 'default'),
        wall_limit_seconds=args.seconds, footprint_limit_bytes=int(args.memory_gib*1024**3),
        enumeration='pgid+ppid-tree (memory_monitor.members)',
        monitor_sha256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest())
    record_path.write_text(json.dumps(record, indent=2)+'\n')
    start = time.monotonic()
    peak = 0
    outcome = 'exited'
    with (args.out/'command.log').open('w') as log, (args.out/'memory.jsonl').open('w') as memory:
        child = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        record['pid'] = child.pid
        try:
            while child.poll() is None:
                samples = [u for pid in members(child.pid) if (u := usage(pid)) is not None]
                footprint = sum(u['footprint_bytes'] for u in samples)
                peak = max(peak, footprint)
                elapsed = time.monotonic()-start
                memory.write(json.dumps(dict(elapsed_s=elapsed, group_footprint_bytes=footprint,
                                              processes=samples))+'\n')
                memory.flush()
                if footprint > record['footprint_limit_bytes'] or elapsed > args.seconds:
                    outcome = 'memory_guard' if footprint > record['footprint_limit_bytes'] else 'wall_timeout'
                    try:
                        subprocess.run(['/usr/bin/sample', str(child.pid), '1', '10', '-file', str(args.out/'stack_sample.txt')],
                                       stdout=log, stderr=subprocess.STDOUT, timeout=15)
                    finally:
                        stop(child)
                    break
                time.sleep(2)
        finally:
            if child.poll() is None or members(child.pid):
                stop(child)
            finished = datetime.now(timezone.utc)
            wall = (finished - datetime.fromisoformat(record['started_utc'])).total_seconds()
            # time.monotonic() does not advance while macOS sleeps, so a wall clock that
            # ran ahead of it means the machine slept inside the measurement window.
            record.update(exit_code=child.returncode, outcome=outcome,
                elapsed_s=time.monotonic()-start, wall_seconds=wall,
                sleep_seconds=max(0.0, wall-(time.monotonic()-start)),
                peak_group_footprint_bytes=peak,
                remaining_group_pids=members(child.pid), finished_utc=finished.isoformat())
            if record['sleep_seconds'] > 30:
                outcome = record['outcome'] = 'slept'
            record_path.write_text(json.dumps(record, indent=2)+'\n')
    print(json.dumps(record, indent=2))
    return 0 if child.returncode == 0 and outcome == 'exited' and not record['remaining_group_pids'] else 1


if __name__ == '__main__':
    sys.exit(main())
