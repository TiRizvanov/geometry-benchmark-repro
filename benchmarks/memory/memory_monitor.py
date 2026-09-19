#!/usr/bin/env python3
"""Run one workflow child under a fast physical-footprint sampler.

Like verify/run_guarded.py this is an external safety monitor on macOS
(proc_pid_rusage phys_footprint over the child's process group and its
descendants), not an OS-enforced quota. It samples every 0.25 s through libproc
without spawning helper processes, records the executable name of every
process so peaks can be attributed to the R process versus the browser, and
kills the tree when the footprint, swap growth or wall-clock limit is exceeded.
"""
import argparse
import ctypes
import json
import os
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path


class Usage(ctypes.Structure):
    _fields_ = [('uuid', ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in
        ('user_time', 'system_time', 'idle_wakeups', 'interrupt_wakeups', 'pageins',
         'wired_size', 'resident_size', 'phys_footprint', 'start_time', 'exit_time')]


# libproc structures for proc_pidinfo(PROC_PIDTBSDINFO): no process is spawned
# to enumerate the tree, so sampling keeps working while the machine swaps.
PROC_PIDTBSDINFO = 3
PROC_ALL_PIDS = 1


class BSDInfo(ctypes.Structure):
    _fields_ = [('pbi_flags', ctypes.c_uint32), ('pbi_status', ctypes.c_uint32), ('pbi_xstatus', ctypes.c_uint32),
                ('pbi_pid', ctypes.c_uint32), ('pbi_ppid', ctypes.c_uint32), ('pbi_uid', ctypes.c_uint32),
                ('pbi_gid', ctypes.c_uint32), ('pbi_ruid', ctypes.c_uint32), ('pbi_rgid', ctypes.c_uint32),
                ('pbi_svuid', ctypes.c_uint32), ('pbi_svgid', ctypes.c_uint32), ('rfu_1', ctypes.c_uint32),
                ('pbi_comm', ctypes.c_char * 16), ('pbi_name', ctypes.c_char * 32), ('pbi_nfiles', ctypes.c_uint32),
                ('pbi_pgid', ctypes.c_uint32), ('pbi_pjobc', ctypes.c_uint32), ('e_tdev', ctypes.c_uint32),
                ('e_tpgid', ctypes.c_uint32), ('pbi_nice', ctypes.c_int32), ('pbi_start_tvsec', ctypes.c_uint64),
                ('pbi_start_tvusec', ctypes.c_uint64)]


LIBPROC = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
LIBPROC.proc_listallpids.argtypes = [ctypes.c_void_p, ctypes.c_int]
LIBPROC.proc_listallpids.restype = ctypes.c_int
LIBPROC.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
LIBPROC.proc_pidinfo.restype = ctypes.c_int
LIBPROC.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
LIBPROC.proc_pid_rusage.restype = ctypes.c_int


def process_table():
    """pid -> (ppid, pgid, name) for every process visible to libproc."""
    count = LIBPROC.proc_listallpids(None, 0)
    buffer = (ctypes.c_int * (count + 64))()
    count = LIBPROC.proc_listallpids(buffer, ctypes.sizeof(buffer))
    table = {}
    info = BSDInfo()
    for pid in buffer[:count]:
        if pid <= 0:
            continue
        if LIBPROC.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ctypes.byref(info), ctypes.sizeof(info)) <= 0:
            continue
        name = info.pbi_name.decode(errors='replace') or info.pbi_comm.decode(errors='replace')
        table[pid] = (int(info.pbi_ppid), int(info.pbi_pgid), name)
    return table


def members(group):
    """Processes in the child's process group plus every descendant of the
    group leader. Playwright starts Chromium in its own session, so the
    browser and its helpers are only reachable through the parent-pid tree."""
    table = process_table()
    out = {pid: name for pid, (_, pgid, name) in table.items() if pgid == group}
    children = {}
    for pid, (ppid, _, _) in table.items():
        children.setdefault(ppid, []).append(pid)
    queue = [group]
    visited = set()
    while queue:
        pid = queue.pop()
        if pid in visited:
            continue
        visited.add(pid)
        for child in children.get(pid, []):
            out.setdefault(child, table[child][2])
            queue.append(child)
    return out


class SwapUsage(ctypes.Structure):
    _fields_ = [('xsu_total', ctypes.c_uint64), ('xsu_avail', ctypes.c_uint64), ('xsu_used', ctypes.c_uint64),
                ('xsu_pagesize', ctypes.c_uint32), ('xsu_encrypted', ctypes.c_bool)]


LIBC = ctypes.CDLL('/usr/lib/libSystem.dylib', use_errno=True)


def swap_used_bytes():
    value = SwapUsage()
    size = ctypes.c_size_t(ctypes.sizeof(value))
    if LIBC.sysctlbyname(b'vm.swapusage', ctypes.byref(value), ctypes.byref(size), None, 0) != 0:
        return None
    return int(value.xsu_used)


def classify(name):
    """Class of a sampled process from its executable name: the workflow's R
    process, the browser (node driver plus Chromium), or anything else. The
    driver disables renv's lock watchdog so no unrelated R process is counted."""
    base = os.path.basename(name)
    if base in ('R', 'Rscript'):
        return 'r'
    if 'Chrom' in name or 'chrome' in name.lower() or 'headless_shell' in name or base == 'node':
        return 'browser'
    return 'other'


def stop(child):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        remaining = members(child.pid)
        if not remaining:
            break
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            pass
        for pid in remaining:
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass
    child.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('--seconds', type=float, default=900)
    parser.add_argument('--memory-gib', type=float, default=11)
    parser.add_argument('--interval', type=float, default=0.25)
    parser.add_argument('--swap-growth-gib', type=float, default=2,
                        help='stop when swap in use grows by more than this since the run started')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ['--'] else args.command
    assert command and args.seconds > 0 and args.memory_gib > 0
    assert sys.platform == 'darwin', 'This footprint monitor requires macOS/libproc'
    args.out.mkdir(parents=True, exist_ok=True)
    record_path = args.out / 'monitor.json'
    assert not record_path.exists(), 'Never overwrite a previous monitored run'
    def usage(pid):
        value = Usage()
        if LIBPROC.proc_pid_rusage(pid, 0, ctypes.byref(value)) != 0:
            return None
        return dict(pid=pid, footprint_bytes=value.phys_footprint, rss_bytes=value.resident_size)

    own = usage(os.getpid())
    assert own and own['footprint_bytes'] > 0, 'Memory monitor unavailable'
    swap_start = swap_used_bytes()
    record = dict(command=command, cwd=str(Path.cwd()), started_utc=datetime.now(timezone.utc).isoformat(),
                  load_avg_1m_start=os.getloadavg()[0],
                  wall_limit_seconds=args.seconds, footprint_limit_bytes=int(args.memory_gib * 1024 ** 3),
                  swap_growth_limit_bytes=int(args.swap_growth_gib * 1024 ** 3), swap_used_start_bytes=swap_start,
                  sample_interval_s=args.interval)
    record_path.write_text(json.dumps(record, indent=2) + '\n')
    start = time.monotonic()
    peak = {'group': 0, 'r': 0, 'browser': 0, 'other': 0}
    peak_pid = {}
    peak_swap_growth = 0
    outcome = 'exited'
    samples = 0
    with (args.out / 'command.log').open('w') as log, (args.out / 'memory.jsonl').open('w') as memory:
        child = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        record['pid'] = child.pid
        try:
            while child.poll() is None:
                group = members(child.pid)
                sampled = []
                by_class = {'r': 0, 'browser': 0, 'other': 0}
                for pid, comm in group.items():
                    u = usage(pid)
                    if u is None:
                        continue
                    kind = classify(comm)
                    u['comm'] = comm
                    u['class'] = kind
                    sampled.append(u)
                    by_class[kind] += u['footprint_bytes']
                    peak_pid[pid] = max(peak_pid.get(pid, 0), u['footprint_bytes'])
                footprint = sum(by_class.values())
                peak['group'] = max(peak['group'], footprint)
                for kind in by_class:
                    peak[kind] = max(peak[kind], by_class[kind])
                elapsed = time.monotonic() - start
                samples += 1
                swap_used = swap_used_bytes()
                swap_growth = (swap_used - swap_start) if (swap_used is not None and swap_start is not None) else 0
                peak_swap_growth = max(peak_swap_growth, swap_growth)
                memory.write(json.dumps(dict(elapsed_s=elapsed, group_footprint_bytes=footprint, by_class=by_class,
                                             swap_used_bytes=swap_used, processes=sampled)) + '\n')
                if footprint > record['footprint_limit_bytes']:
                    outcome = 'memory_guard'
                elif swap_growth > record['swap_growth_limit_bytes']:
                    outcome = 'swap_guard'
                elif elapsed > args.seconds:
                    outcome = 'wall_timeout'
                if outcome != 'exited':
                    stop(child)
                    break
                time.sleep(args.interval)
        finally:
            if child.poll() is None or members(child.pid):
                stop(child)
            finished = datetime.now(timezone.utc)
            wall = (finished - datetime.fromisoformat(record['started_utc'])).total_seconds()
            elapsed = time.monotonic() - start
            # The monotonic clock stops while macOS sleeps; a gap marks a slept run,
            # whatever the guard decided, so the repair tool reruns it.
            if wall - elapsed > 30:
                record['outcome_before_sleep_flag'] = outcome
                outcome = 'slept'
            record.update(exit_code=child.returncode, outcome=outcome, elapsed_s=elapsed,
                          load_avg_1m_end=os.getloadavg()[0],
                          wall_seconds=wall, sleep_seconds=max(0.0, wall - elapsed),
                          samples=samples, peak_bytes=peak, peak_swap_growth_bytes=peak_swap_growth,
                          peak_pid_bytes={str(k): v for k, v in peak_pid.items()},
                          remaining_group_pids=list(members(child.pid)),
                          finished_utc=finished.isoformat())
            record_path.write_text(json.dumps(record, indent=2) + '\n')
    print(json.dumps(record, indent=2))
    return 0 if child.returncode == 0 and outcome == 'exited' and not record['remaining_group_pids'] else 1


if __name__ == '__main__':
    sys.exit(main())
