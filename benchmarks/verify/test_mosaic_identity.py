#!/usr/bin/env python3
"""Patch-identity regression on the published six-observation smoke fixture."""
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from check_package_run import verify

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'benchmarks/point_backends/outputs_isolation_smoke2_20260910'


class MosaicIdentity(unittest.TestCase):
    def test_archived_and_patched_runtimes(self):
        self.assertEqual(verify(SOURCE, publication=False)['rows'], 6)
        for mode in ('valid', 'missing_metadata', 'missing_source', 'wrong_checksum', 'wrong_repository'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as temp:
                target = Path(temp) / 'run'
                shutil.copytree(SOURCE, target)
                path = target / 'manifest.json'
                manifest = json.loads(path.read_text())
                shard_path = target / 'figures_shards.json'
                shards = json.loads(shard_path.read_text())
                for m in [manifest] + [s['manifest'] for s in shards]:
                    identity = m['packages']['rMosaic']
                    identity.update(Version='0.1.3.9000', Repository='Local-patched-CRAN', BenchmarkRowsPatch='a'*32)
                    m['source_files']['patches/rmosaic-row-conversion.patch'] = 'a'*32
                    if mode == 'missing_metadata':
                        del identity['BenchmarkRowsPatch']
                    elif mode == 'missing_source':
                        del m['source_files']['patches/rmosaic-row-conversion.patch']
                    elif mode == 'wrong_checksum':
                        identity['BenchmarkRowsPatch'] = 'b'*32
                    elif mode == 'wrong_repository':
                        identity['Repository'] = 'CRAN'
                shard_path.write_text(json.dumps(shards))
                for entry in manifest['files']:
                    if entry['name'] == shard_path.name:
                        entry.update(md5=hashlib.md5(shard_path.read_bytes()).hexdigest(), bytes=shard_path.stat().st_size)
                path.write_text(json.dumps(manifest))
                if mode == 'valid':
                    self.assertEqual(verify(target, publication=False)['rows'], 6)
                else:
                    with self.assertRaisesRegex(AssertionError, 'Mosaic'):
                        verify(target, publication=False)


if __name__ == '__main__':
    unittest.main()
