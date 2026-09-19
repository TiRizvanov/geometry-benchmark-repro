#!/usr/bin/env python3
"""Rerun memory-matrix observations whose run was flagged `slept`.

The memory matrix runs each (method, size, replicate) in its own monitored
process. When macOS sleeps inside such a run the monitor marks it `slept`
(wall clock ran ahead of the monotonic clock). This tool reruns only those
observations with the identical command, keeps every slept attempt beside the
run directory as `<run>_slept<k>`, rewrites memory_raw.csv and runs.json, and
regenerates the manifest with the same benchmark sources. It lives outside
benchmarks/ on purpose: the run-set identity gate checksums benchmarks/**, and
a repair must not change what the measurements were produced with.

Usage: python3 tools/repair_slept_memory_runs.py benchmarks/memory/<tag> [--max-attempts 3]
"""
import argparse
import csv
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
os.environ['PATH'] = '/usr/sbin:/sbin:' + os.environ.get('PATH', '')
os.environ['RENV_WATCHDOG_ENABLED'] = 'FALSE'
FIELDS = ['method', 'n_points', 'replicate', 'method_order', 'ok', 'outcome', 'exit_code', 'export_method',
          'r_peak_bytes', 'browser_peak_bytes', 'group_peak_bytes', 'monitor_samples',
          'build_ms', 'save_ms', 'render_ms', 'total_ms', 'rows', 'artifact', 'artifact_bytes',
          'data_files', 'data_file_bytes', 'rss_start_bytes', 'rss_after_build_bytes',
          'rss_after_save_bytes', 'rss_end_bytes', 'db_bytes', 'elapsed_s', 'sleep_seconds',
          'load_avg_1m', 'error']
LIMIT_OUTCOMES = ('exited', 'memory_guard', 'swap_guard', 'wall_timeout')


def row_from(run_dir, method, n, rep, order):
    monitor = json.loads((run_dir / 'monitor.json').read_text())
    result_path = run_dir / 'work' / 'result.json'
    result = json.loads(result_path.read_text()) if result_path.exists() else {}
    ok = monitor['outcome'] == 'exited' and monitor['exit_code'] == 0 and bool(result.get('ok'))
    row = dict(method=method, n_points=n, replicate=rep, method_order=order, ok=ok,
               outcome=monitor['outcome'], exit_code=monitor['exit_code'],
               r_peak_bytes=monitor['peak_bytes']['r'], browser_peak_bytes=monitor['peak_bytes']['browser'],
               group_peak_bytes=monitor['peak_bytes']['group'], monitor_samples=monitor['samples'],
               elapsed_s=round(monitor['elapsed_s'], 3),
               sleep_seconds=round(monitor.get('sleep_seconds', 0.0), 1),
               load_avg_1m=monitor.get('load_avg_1m_start'),
               error=result.get('error') if result else 'no result.json (killed or crashed)')
    for key in ('export_method', 'build_ms', 'save_ms', 'render_ms', 'total_ms', 'rows', 'artifact', 'artifact_bytes',
                'data_files', 'data_file_bytes', 'rss_start_bytes', 'rss_after_build_bytes',
                'rss_after_save_bytes', 'rss_end_bytes', 'db_bytes'):
        row[key] = result.get(key)
    return row, monitor, result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--max-attempts', type=int, default=3)
    args = parser.parse_args()
    out = args.out.resolve()
    runs_root = Path(str(out) + '_runs')
    manifest = json.loads((out / 'manifest.json').read_text())
    rows = list(csv.DictReader((out / 'memory_raw.csv').open()))
    records = json.loads((out / 'runs.json').read_text())
    by_run = {r['run']: r for r in records}
    slept = [r for r in rows if r['outcome'] not in LIMIT_OUTCOMES]
    print(f'{len(slept)} slept observation(s) to rerun')
    repairs = []
    for r in slept:
        n, rep, method, order = int(float(r['n_points'])), int(r['replicate']), r['method'], int(r['method_order'])
        name = f'n{n}_rep{rep}_{method}'
        run_dir = runs_root / name
        record = by_run[name]
        command = record['monitor']['command']
        attempts = []
        for attempt in range(1, args.max_attempts + 1):
            aside = runs_root / f'{name}_slept{attempt}'
            k = attempt
            while aside.exists():
                k += 1
                aside = runs_root / f'{name}_slept{k}'
            run_dir.rename(aside)
            attempts.append(str(aside.name))
            print(f'[{name}] attempt {attempt}: slept run kept as {aside.name}; rerunning', flush=True)
            monitor_cmd = [sys.executable, str(REPO / 'benchmarks/memory/memory_monitor.py'), '--out', str(run_dir),
                           '--seconds', str(record['monitor']['wall_limit_seconds']),
                           '--memory-gib', str(record['monitor']['footprint_limit_bytes'] / 1024 ** 3),
                           '--interval', str(record['monitor'].get('sample_interval_s', 0.25)), '--'] + command
            subprocess.run(monitor_cmd, cwd=REPO, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            new_row, monitor, result = row_from(run_dir, method, n, rep, order)
            work = run_dir / 'work'
            for item in work.glob('*'):
                if item.name not in ('result.json', 'browser.err'):
                    shutil.rmtree(item) if item.is_dir() else item.unlink()
            print(f'   -> outcome={monitor["outcome"]} ok={new_row["ok"]} r_peak={monitor["peak_bytes"]["r"]/1e9:.2f} GB '
                  f'sleep={monitor.get("sleep_seconds", 0):.0f}s', flush=True)
            if monitor['outcome'] in LIMIT_OUTCOMES:
                break
        else:
            print(f'[{name}] still slept after {args.max_attempts} attempts; leaving the last attempt in place')
        for key in FIELDS:
            r[key] = new_row.get(key)
        record['monitor'] = monitor
        record['result'] = result
        record['slept_attempts_retained'] = attempts
        repairs.append(dict(run=name, slept_attempts_retained=attempts, final_outcome=monitor['outcome']))
    with (out / 'memory_raw.csv').open('w', newline='') as handle:
        writer = csv.DictWriter(handle, fieldnames=FIELDS)
        writer.writeheader()
        for r in rows:
            writer.writerow({k: r.get(k) for k in FIELDS})
    (out / 'runs.json').write_text(json.dumps(records, indent=2) + '\n')
    (out / 'repairs.json').write_text(json.dumps(repairs, indent=2) + '\n')
    extra = {k: manifest[k] for k in ('n_points', 'replicates', 'methods', 'memory_gib', 'wall_seconds', 'browser',
                                       'duckdb_memory_limit', 'metric', 'sample_interval_s') if k in manifest}
    extra_r = ', '.join(f'{k} = {json.dumps(v)}' for k, v in extra.items())
    previously = manifest.get('repaired_runs', '')
    repaired_runs = ','.join(x for x in [previously] + [x['run'] for x in repairs] if x)
    extra_r += f', repaired_runs = {json.dumps(repaired_runs)}'
    extra_r += f', repaired_utc = {json.dumps(datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))}'
    # The manifest's started_utc must stay the matrix's own start, not the repair time.
    started = manifest.get('matrix_started_utc') or manifest['started_utc']
    extra_r += f', matrix_started_utc = {json.dumps(started)}'
    (out / 'manifest.json').unlink()
    subprocess.run(['Rscript', '-e',
                    f'source("benchmarks/lib/run_manifest.R"); RUN_STARTED_UTC <- {json.dumps(started)}; '
                    f'write_run_manifest({json.dumps(str(out))}, '
                    f'{json.dumps(manifest["status"])}, "benchmarks/memory/run_memory_matrix.py", extra = list({extra_r}))'],
                   cwd=REPO, check=True)
    print('repaired', [x['run'] for x in repairs])


if __name__ == '__main__':
    main()
