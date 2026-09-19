import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('compare', Path(__file__).with_name('compare_widget_export.py'))
assert spec is not None and spec.loader is not None
compare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compare)


class ExportProtocolTests(unittest.TestCase):
    def test_complete_rotated_grid(self):
        cases = compare.make_cases([100, 1000], 3)
        self.assertEqual(len(cases), 12)
        self.assertEqual([c['variant'] for c in cases[:6]],
                         ['baseline', 'candidate', 'candidate', 'baseline', 'baseline', 'candidate'])
        self.assertEqual(len({(c['n'], c['replicate'], c['variant']) for c in cases}), 12)

    def test_invalid_grids_rejected(self):
        for sizes, reps in [([], 3), ([0], 3), ([10, 10], 3), ([10], 1)]:
            with self.assertRaises(ValueError):
                compare.make_cases(sizes, reps)

    def test_mismatched_payload_rejected(self):
        records = [dict(n=10, replicate=1, variant=v, payload_md5=h, observed_rows=10)
                   for v, h in [('baseline', 'one'), ('candidate', 'two')]]
        with self.assertRaisesRegex(ValueError, 'payload'):
            compare.validate_pair(records)
        records[1]['payload_md5'] = 'one'
        compare.validate_pair(records)
        records[1]['observed_rows'] = 9
        with self.assertRaisesRegex(ValueError, 'rows'):
            compare.validate_pair(records)


if __name__ == '__main__':
    unittest.main()
