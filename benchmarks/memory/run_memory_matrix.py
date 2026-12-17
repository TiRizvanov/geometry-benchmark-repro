#!/usr/bin/env python3
"""Peak process memory of visualization workflows against a DuckDB file.

For every point count the table is prepared once (prepare_points_db.R), then
each (method, replicate) runs measure_workflow.R in a fresh R process under
memory_monitor.py. Runs that trip the footprint or wall-clock guard are kept
as failed observations with their outcome; nothing is retried or dropped.

Usage:
  python3 benchmarks/memory/run_memory_matrix.py --out benchmarks/memory/outputs_x \
      --sizes 1000000,2000000,5000000 --methods ggplot2,rdeckgl_arrow_file \
      --replicates 3 --memory-gib 11 --seconds 900 --browser true --status pilot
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

# run_manifest.R shells out to sysctl, which lives outside a minimal PATH.
os.environ['PATH'] = '/usr/sbin:/sbin:' + os.environ.get('PATH', '')
# renv's lock watchdog is a second R process; it is not part of any workflow.
os.environ['RENV_WATCHDOG_ENABLED'] = 'FALSE'

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
ALL_METHODS = ['ggplot2', 'plotly_webgl', 'rdeckgl_json', 'rdeckgl_arrow_file',
               'dbvisuals_arrow_file', 'rmosaic_native', 'rmosaic_native_copy']
# r_peak_bytes / browser_peak_bytes / group_peak_bytes are the sampled per-class
# peaks (lower bounds for short runs); r_peak_hwm_bytes is the kernel lifetime
# maximum of the R process and browser_hwm_sum_bytes the sum of the browser
# processes' lifetime maxima (an upper bound). See memory_monitor.py.
FIELDS = ['method', 'n_points', 'replicate', 'method_order', 'ok', 'outcome', 'exit_code', 'export_method',
          'r_peak_bytes', 'browser_peak_bytes', 'group_peak_bytes', 'r_peak_hwm_bytes', 'browser_hwm_sum_bytes',
          'monitor_samples', 'realised_interval_s',
          'build_ms', 'save_ms', 'render_ms', 'total_ms', 'rows', 'artifact', 'artifact_bytes',
          'data_files', 'data_file_bytes', 'rss_start_bytes', 'rss_after_build_bytes',
          'rss_after_save_bytes', 'rss_end_bytes', 'db_bytes', 'elapsed_s', 'sleep_seconds',
          'slept_retries', 'load_avg_1m', 'raster_bins', 'duckdb_base_table_bytes',
          'ggplot_device', 'webgl_renderer', 'load_mode', 'error']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('--sizes', default='1000000,2000000,5000000')
    parser.add_argument('--methods', default=','.join(ALL_METHODS))
    parser.add_argument('--replicates', type=int, default=3)
    parser.add_argument('--memory-gib', type=float, default=11)
    parser.add_argument('--seconds', type=float, default=900)
    parser.add_argument('--browser', default='true')
    parser.add_argument('--duckdb-memory-limit', default='2GB')
    parser.add_argument('--status', default='pilot')
    parser.add_argument('--db-dir', type=Path, default=None, help='where prepared DuckDB files live (default: <out>/db)')
    parser.add_argument('--slept-retries', type=int, default=3,
                        help='how often to redo an observation the system slept inside')
    parser.add_argument('--interval', type=float, default=0.05,
                        help='footprint sampling interval in seconds (pgid/ppid-tree enumeration costs well under 1 ms)')
    args = parser.parse_args()
    sizes = [int(s) for s in args.sizes.split(',')]
    methods = [m for m in args.methods.split(',') if m]
    unknown = set(methods) - set(ALL_METHODS)
    assert not unknown, f'unknown methods: {sorted(unknown)}'
    out = args.out.resolve()
    assert not out.exists(), 'Use a fresh output directory; previous observations are never overwritten'
    out.mkdir(parents=True)
    # Only flat evidence files live in `out` (the manifest checksums every entry);
    # prepared databases and per-run monitor directories sit beside it.
    db_dir = (args.db_dir or Path(str(out) + '_db')).resolve()
    db_dir.mkdir(parents=True, exist_ok=True)
    runs_root = Path(str(out) + '_runs')
    runs_root.mkdir(parents=True, exist_ok=True)
    raw_path = out / 'memory_raw.csv'
    records = []
    rscript = shutil.which('Rscript') or 'Rscript'
    plan = []
    for n in sizes:
        for rep in range(1, args.replicates + 1):
            shift = (rep - 1) % len(methods)
            ordered = methods[shift:] + methods[:shift]
            for order, method in enumerate(ordered, start=1):
                plan.append((n, rep, order, method))
    (out / 'plan.json').write_text(json.dumps([dict(n_points=n, replicate=r, method_order=o, method=m)
                                               for n, r, o, m in plan], indent=2) + '\n')
    with raw_path.open('w', newline='') as handle:
        writer = csv.DictWriter(handle, fieldnames=FIELDS)
        writer.writeheader()
        current_db = None
        for n, rep, order, method in plan:
            db = db_dir / f'points_{n}.duckdb'
            if current_db != db:
                if not db.exists():
                    subprocess.run([rscript, str(HERE / 'prepare_points_db.R'), f'--n={n}', f'--out={db}'],
                                   cwd=REPO, check=True)
                current_db = db
            run_dir = runs_root / f'n{n}_rep{rep}_{method}'
            base_command = [sys.executable, str(HERE / 'memory_monitor.py'), '--out', str(run_dir),
                            '--seconds', str(args.seconds), '--memory-gib', str(args.memory_gib),
                            '--interval', str(args.interval), '--',
                            rscript, str(HERE / 'measure_workflow.R'), f'--db={db}', f'--n={n}',
                            f'--method={method}', f'--out={run_dir}/work', f'--browser={args.browser}',
                            f'--duckdb-memory-limit={args.duckdb_memory_limit}']
            print(f'[{datetime.now(timezone.utc).isoformat()}] n={n:,} rep={rep} {method}', flush=True)
            # A run the system slept inside measures nothing useful, so it is
            # redone; the slept attempt is kept beside the run, never averaged.
            slept_attempts = []
            for attempt in range(args.slept_retries + 1):
                subprocess.run(base_command, cwd=REPO, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                monitor = json.loads((run_dir / 'monitor.json').read_text())
                if monitor['outcome'] != 'slept' or attempt == args.slept_retries:
                    break
                aside = runs_root / f'{run_dir.name}_slept{len(slept_attempts) + 1}'
                while aside.exists():
                    aside = runs_root / f'{run_dir.name}_slept{len(slept_attempts) + 1 + sum(1 for _ in runs_root.glob(run_dir.name + "_slept*"))}'
                run_dir.rename(aside)
                slept_attempts.append(aside.name)
                print(f'   -> slept {monitor.get("sleep_seconds", 0):.0f}s; retained as {aside.name} and rerunning',
                      flush=True)
            result_path = run_dir / 'work' / 'result.json'
            result = json.loads(result_path.read_text()) if result_path.exists() else {}
            ok = monitor['outcome'] == 'exited' and monitor['exit_code'] == 0 and bool(result.get('ok'))
            row = dict(method=method, n_points=n, replicate=rep, method_order=order, ok=ok,
                       outcome=monitor['outcome'], exit_code=monitor['exit_code'],
                       r_peak_bytes=monitor['peak_bytes']['r'], browser_peak_bytes=monitor['peak_bytes']['browser'],
                       group_peak_bytes=monitor['peak_bytes']['group'],
                       r_peak_hwm_bytes=monitor.get('hwm_bytes', {}).get('r_peak_hwm_bytes'),
                       browser_hwm_sum_bytes=monitor.get('hwm_bytes', {}).get('browser_hwm_sum_bytes'),
                       monitor_samples=monitor['samples'],
                       realised_interval_s=(round(monitor['realised_interval_s'], 4)
                                            if monitor.get('realised_interval_s') is not None else None),
                       elapsed_s=round(monitor['elapsed_s'], 3),
                       sleep_seconds=round(monitor.get('sleep_seconds', 0.0), 1),
                       slept_retries=len(slept_attempts),
                       load_avg_1m=monitor.get('load_avg_1m_start'),
                       error=result.get('error') if result else 'no result.json (killed or crashed)')
            for key in ('raster_bins', 'duckdb_base_table_bytes', 'export_method', 'build_ms', 'save_ms', 'render_ms', 'total_ms', 'rows', 'artifact', 'artifact_bytes',
                        'data_files', 'data_file_bytes', 'rss_start_bytes', 'rss_after_build_bytes',
                        'rss_after_save_bytes', 'rss_end_bytes', 'db_bytes', 'ggplot_device'):
                row[key] = result.get(key)
            row['webgl_renderer'] = (result.get('browser') or {}).get('webgl_renderer') if result else None
            row['load_mode'] = (result.get('browser') or {}).get('load_mode') if result else None
            writer.writerow(row)
            handle.flush()
            records.append(dict(run=run_dir.name, monitor=monitor, result=result,
                                slept_attempts_retained=slept_attempts))
            (out / 'runs.json').write_text(json.dumps(records, indent=2) + '\n')
            print(f'   -> ok={ok} outcome={monitor["outcome"]} r_peak={monitor["peak_bytes"]["r"]/1e9:.2f} GB '
                  f'(hwm {(row["r_peak_hwm_bytes"] or 0)/1e9:.2f} GB) '
                  f'browser_peak={monitor["peak_bytes"]["browser"]/1e9:.2f} GB total={row["total_ms"]}', flush=True)
            # Large work directories (HTML exports, Arrow files) are not evidence; keep the JSON records.
            work = run_dir / 'work'
            for item in work.glob('*'):
                if item.name not in ('result.json', 'browser.err'):
                    shutil.rmtree(item) if item.is_dir() else item.unlink()
    manifest_cmd = [rscript, '-e',
                    f'source("benchmarks/lib/run_manifest.R"); write_run_manifest({json.dumps(str(out))}, '
                    f'{json.dumps(args.status)}, "benchmarks/memory/run_memory_matrix.py", '
                    f'extra = list(n_points = c({",".join(str(s) for s in sizes)}), replicates = {args.replicates}, '
                    f'methods = c({",".join(json.dumps(m) for m in methods)}), memory_gib = {args.memory_gib}, '
                    f'wall_seconds = {args.seconds}, browser = {json.dumps(args.browser)}, '
                    f'duckdb_memory_limit = {json.dumps(args.duckdb_memory_limit)}, '
                    f'sample_interval_s = {args.interval}, '
                    f'ggplot_device = "ragg::agg_png", '
                    f'memory_hwm = "rusage_info_v4.ri_lifetime_max_phys_footprint per process (r_peak_hwm_bytes = max over R processes; browser_hwm_sum_bytes = sum over browser processes, upper bound)", '
                    f'metric = "peak phys_footprint per process class sampled at {args.interval} s (realised period per run in realised_interval_s) plus kernel lifetime high-water marks"))']
    subprocess.run(manifest_cmd, cwd=REPO, check=True)
    print('done:', raw_path)


if __name__ == '__main__':
    main()
