#!/usr/bin/env python3
"""Matched installed-package export comparison; never publication evidence.

Run under benchmarks/verify/run_guarded.py. Each observation uses a fresh R
process with the same small warmup. R/process/library startup is excluded.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import subprocess
from typing import Any


def make_cases(sizes, replicates):
    if not sizes or len(set(sizes)) != len(sizes) or min(sizes) <= 0 or replicates < 3:
        raise ValueError('Use unique positive sizes and at least three replicates')
    return [dict(n=n, replicate=rep, variant=variant)
            for n in sizes for rep in range(1, replicates + 1)
            for variant in (['baseline', 'candidate'] if rep % 2 else ['candidate', 'baseline'])]


def validate_pair(records):
    if len(records) != 2 or {r['variant'] for r in records} != {'baseline', 'candidate'}:
        raise ValueError('Incomplete pair')
    if len({(r['n'], r['replicate']) for r in records}) != 1:
        raise ValueError('Unmatched pair')
    if any(r['observed_rows'] != r['n'] for r in records):
        raise ValueError('Wrong rendered-payload rows')
    if len({r['payload_md5'] for r in records}) != 1:
        raise ValueError('Different exported data payload')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline-library', type=Path, required=True)
    parser.add_argument('--candidate-library', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--sizes', default='100000,1000000')
    parser.add_argument('--replicates', type=int, default=5)
    args = parser.parse_args()
    cases = make_cases([int(n) for n in args.sizes.split(',')], args.replicates)
    if args.baseline_library.resolve() == args.candidate_library.resolve():
        parser.error('Baseline and candidate libraries must differ')
    if args.out.exists():
        parser.error('Output exists; preserve prior observations')
    args.out.mkdir(parents=True)
    child = Path(__file__).with_name('measure_widget_export.R')
    manifest: dict[str, Any] = dict(status='development_comparison', started_utc=datetime.now(timezone.utc).isoformat(),
                    protocol=cases, child_sha256=hashlib.sha256(child.read_bytes()).hexdigest(),
                    controller_sha256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                    libraries={'baseline': str(args.baseline_library.resolve()),
                               'candidate': str(args.candidate_library.resolve())},
                    completed=False, warmup_rows=1000, isolated_observations=True)
    manifest_path = args.out / 'manifest.json'
    manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')
    observations = []
    try:
        with (args.out / 'raw.jsonl').open('w') as raw:
            for case in cases:
                directory = args.out / f"n{case['n']}-r{case['replicate']}-{case['variant']}"
                directory.mkdir()
                command = ['Rscript', '--vanilla', str(child), manifest['libraries'][case['variant']],
                           str(case['n']), str(directory.resolve())]
                with (directory / 'command.log').open('w') as log:
                    subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=240)
                observation = {**case, **json.loads((directory / 'result.json').read_text())}
                observations.append(observation)
                raw.write(json.dumps(observation) + '\n')
                raw.flush()
                if len(observations) % 2 == 0:
                    validate_pair(observations[-2:])
                print(json.dumps(observation), flush=True)
        assert len(observations) == len(cases)
        manifest['completed'] = True
    finally:
        manifest['observations'] = len(observations)
        manifest['finished_utc'] = datetime.now(timezone.utc).isoformat()
        manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')


if __name__ == '__main__':
    main()
