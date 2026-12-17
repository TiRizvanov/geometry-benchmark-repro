#!/usr/bin/env python3
"""Check actual isolated smoke observations, then reject altered provenance."""

import hashlib
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
import check_package_run

SOURCE = Path(sys.argv.pop(1)) if len(sys.argv) > 1 else Path('benchmarks/point_backends/outputs_isolation_smoke2_20260910')


class IsolatedPoints(unittest.TestCase):
    def test_real_smoke_grid(self):
        result = check_package_run.verify(SOURCE, publication=False)
        self.assertEqual(result['rows'], 6)

    def test_rejects_reused_process_or_changed_runtime(self):
        for mode in ('pid', 'source', 'missing'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                target = Path(tmp) / 'run'
                shutil.copytree(SOURCE, target)
                path = target / 'figures_shards.json'
                shards = json.loads(path.read_text())
                if mode == 'pid':
                    shards[1]['manifest']['r_pid'] = shards[0]['manifest']['r_pid']
                elif mode == 'source':
                    shards[1]['manifest']['source_files'] = {'changed': 'source'}
                else:
                    shards.pop()
                path.write_text(json.dumps(shards))
                manifest_path = target / 'manifest.json'
                m = json.loads(manifest_path.read_text())
                entry = next(e for e in m['files'] if e['name'] == path.name)
                entry.update(md5=hashlib.md5(path.read_bytes()).hexdigest(), bytes=path.stat().st_size)
                manifest_path.write_text(json.dumps(m))
                with self.assertRaises(AssertionError):
                    check_package_run.verify(target, publication=False)


if __name__ == '__main__':
    unittest.main()
