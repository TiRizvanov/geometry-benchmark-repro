"""Asset setup rejects changed bytes rather than blessing new evidence hashes."""
import hashlib
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))
import fetch_browser_assets as assets


class BrowserAssets(unittest.TestCase):
    def test_download_cache_and_corruption(self):
        digest = hashlib.sha256(b"pinned bytes").hexdigest()
        with tempfile.TemporaryDirectory() as directory, patch.object(assets, "ROOT", Path(directory)):
            target = Path(directory) / "nested/asset.js"
            with patch.object(assets.urllib.request, "urlopen", return_value=io.BytesIO(b"wrong bytes")):
                with self.assertRaisesRegex(ValueError, "Checksum mismatch"):
                    assets.fetch(target, "https://example.invalid/asset", digest)
            self.assertFalse(target.exists())
            with patch.object(assets.urllib.request, "urlopen", return_value=io.BytesIO(b"pinned bytes")):
                assets.fetch(target, "https://example.invalid/asset", digest)
            with patch.object(assets.urllib.request, "urlopen", side_effect=AssertionError("cache went online")):
                assets.fetch(target, "https://example.invalid/asset", digest)
                target.write_bytes(b"changed cache")
                with self.assertRaisesRegex(ValueError, "Checksum mismatch"):
                    assets.fetch(target, "https://example.invalid/asset", digest)
            self.assertEqual(target.read_bytes(), b"changed cache")


if __name__ == "__main__":
    unittest.main()
