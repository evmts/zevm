import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import checkpoint_observer as observer

FIXTURES = Path(__file__).resolve().parent / "fixtures"


class CheckpointTests(unittest.TestCase):
    def test_flushed_account_progress_and_l0_precedence(self):
        result = observer.snapshot(FIXTURES / "accounts")
        self.assertEqual(result["manifestFlushedSequence"], 19)
        self.assertEqual(result["metaTables"], 2)
        self.assertEqual(result["accountKeyspace"]["observedShards"], 16)
        self.assertEqual(result["accountKeyspace"]["keyspacePct"], 31.25)
        self.assertEqual(result["accountKeyspace"]["shards"][0]["keyspacePct"], 50)
        self.assertTrue(result["accountKeyspace"]["shards"][15]["done"])
        self.assertIsNone(result["storageAccountScanKeyspace"]["keyspacePct"])

    def test_missing_shards_suppress_aggregate(self):
        result = observer.snapshot(FIXTURES / "partial")
        self.assertEqual(result["accountKeyspace"]["observedShards"], 15)
        self.assertIsNone(result["accountKeyspace"]["keyspacePct"])
        self.assertIsNone(result["accountKeyspace"]["shards"][-1])

    def test_phase_completion_tombstones_and_compacted_storage_scan(self):
        result = observer.snapshot(FIXTURES / "storage")
        self.assertTrue(result["globalAccountsComplete"])
        self.assertEqual(result["accountKeyspace"]["observedShards"], 0)
        self.assertEqual(result["accountKeyspace"]["keyspacePct"], 100)
        self.assertEqual(result["storageAccountScanKeyspace"]["observedShards"], 16)
        self.assertEqual(result["storageAccountScanKeyspace"]["keyspacePct"], 53.125)
        self.assertTrue(result["storageAccountScanKeyspace"]["shards"][2]["done"])

    def test_opens_only_read_only_manifest_and_metadata(self):
        kv = FIXTURES / "accounts"
        opened = set()
        original = os.open

        def capture(path, flags, **kwargs):
            opened.add(path)
            self.assertEqual(flags & os.O_ACCMODE, os.O_RDONLY)
            self.assertTrue(flags & os.O_NOFOLLOW)
            if sys.platform.startswith("linux"):
                self.assertTrue(flags & os.O_NOATIME)
            return original(path, flags, **kwargs)

        with patch.object(observer.os, "open", capture):
            observer.snapshot(kv)
        self.assertEqual(opened, {kv, "MANIFEST", "meta", "000000000001.sst", "000000000002.sst"})

    def test_crc32c_standard_vector_and_damage(self):
        self.assertEqual(observer.crc(b"123456789"), 0xE3069283)
        with tempfile.TemporaryDirectory() as directory:
            kv = Path(directory) / "kv"
            shutil.copytree(FIXTURES / "accounts", kv)
            for file in [kv / "MANIFEST", kv / "meta/000000000001.sst", kv / "meta/000000000002.sst"]:
                original = file.read_bytes()
                for index in (0, len(original) // 2, len(original) - 1):
                    with self.subTest(file=file.name, index=index):
                        broken = bytearray(original)
                        broken[index] ^= 1
                        file.write_bytes(broken)
                        with self.assertRaises(ValueError):
                            observer.snapshot(kv)
                file.write_bytes(original)

    def test_rejects_unknown_versions_even_with_valid_checksums(self):
        with tempfile.TemporaryDirectory() as directory:
            kv = Path(directory) / "kv"
            shutil.copytree(FIXTURES / "accounts", kv)
            manifest = kv / "MANIFEST"
            table = kv / "meta/000000000001.sst"
            for file, magic_at in ((manifest, 0), (table, table.stat().st_size - 12)):
                with self.subTest(file=file.name):
                    original = file.read_bytes()
                    covered_start = 0
                    if file == table:
                        footer_at = len(original) - observer.FOOTER.size - 4
                        bounds_len = observer.FOOTER.unpack_from(original, footer_at)[-2]
                        covered_start = footer_at - bounds_len
                    changed = bytearray(original)
                    changed[magic_at + 7] = ord("3")
                    changed[-4:] = struct.pack("<I", observer.crc(changed[covered_start:-4]))
                    observer.checked(changed[covered_start:])
                    file.write_bytes(changed)
                    proc = subprocess.run(
                        [sys.executable, "-IB", observer.__file__, str(kv)],
                        capture_output=True,
                        text=True,
                    )
                    self.assertEqual(proc.returncode, 2)
                    self.assertEqual(proc.stdout, "")
                    self.assertFalse(json.loads(proc.stderr)["available"])
                    file.write_bytes(original)

    def test_rejects_unknown_manifest_column_and_level_with_valid_crc(self):
        with tempfile.TemporaryDirectory() as directory:
            kv = Path(directory) / "kv"
            shutil.copytree(FIXTURES / "accounts", kv)
            manifest = kv / "MANIFEST"
            original = manifest.read_bytes()
            for index in (observer.MANIFEST.size + 8, observer.MANIFEST.size + 9):
                changed = bytearray(original)
                changed[index] = 255
                changed[-4:] = struct.pack("<I", observer.crc(changed[:-4]))
                manifest.write_bytes(changed)
                with self.assertRaisesRegex(ValueError, "manifest row"):
                    observer.snapshot(kv)

    def test_detects_same_bytes_in_replaced_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            kv = Path(directory) / "kv"
            shutil.copytree(FIXTURES / "accounts", kv)
            original = os.stat

            def rotate(path, **kwargs):
                if path == "MANIFEST" and "dir_fd" in kwargs:
                    replacement = kv / "replacement"
                    replacement.write_bytes((kv / "MANIFEST").read_bytes())
                    replacement.replace(kv / "MANIFEST")
                return original(path, **kwargs)

            with patch.object(observer.os, "stat", rotate), self.assertRaises(observer.Changed):
                observer.snapshot(kv)

    def test_rejects_missing_or_symlinked_table(self):
        with tempfile.TemporaryDirectory() as directory:
            kv = Path(directory) / "kv"
            shutil.copytree(FIXTURES / "accounts", kv)
            table = kv / "meta/000000000001.sst"
            table.unlink()
            with self.assertRaises(observer.Changed):
                observer.snapshot(kv)
            table.symlink_to(kv / "MANIFEST")
            with self.assertRaises(OSError):
                observer.snapshot(kv)

    def test_ignores_unpublished_tables(self):
        with tempfile.TemporaryDirectory() as directory:
            kv = Path(directory) / "kv"
            shutil.copytree(FIXTURES / "accounts", kv)
            (kv / "meta/999999999999.sst").write_bytes(b"unpublished partial SST")
            self.assertEqual(observer.snapshot(kv)["accountKeyspace"]["keyspacePct"], 31.25)

    def test_applies_read_ceiling(self):
        with patch.object(observer, "MAX_BYTES", 50), self.assertRaisesRegex(ValueError, "budget"):
            observer.snapshot(FIXTURES / "accounts")


if __name__ == "__main__":
    unittest.main()
