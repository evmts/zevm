import hashlib
from pathlib import Path
import tempfile
import unittest

from archive_sha256 import verify


class ArchiveDigestTest(unittest.TestCase):
    def test_manifest_matches_only_ordered_complete_data(self):
        with tempfile.TemporaryDirectory() as directory:
            data = bytes(range(251)) * 21
            path = Path(directory) / "snapshot"
            path.write_bytes(data)
            digest = hashlib.sha256(data).hexdigest()
            self.assertEqual(verify(path, len(data), digest, 111)["verifiedBytes"], len(data))
            with self.assertRaisesRegex(ValueError, "digest"):
                verify(path, len(data), hashlib.sha256(data[::-1]).hexdigest(), 111)
            with self.assertRaisesRegex(ValueError, "byte count"):
                verify(path, len(data) - 1, digest, 111)
