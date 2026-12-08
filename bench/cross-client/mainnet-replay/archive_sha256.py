"""Verify a large regular archive using bounded read-ahead and one ordered SHA-256 stream."""

import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import stat
import time


def verify(path, expected_size, expected_hash, chunk_size=8 << 20):
    def identity(info):
        return info.st_dev, info.st_ino, info.st_size, info.st_ctime_ns, info.st_mtime_ns

    started = time.monotonic()
    next_log = started + 60
    digest = hashlib.sha256()
    hashed = 0
    with path.open("rb", buffering=0) as stream:
        source = os.fstat(stream.fileno())
        if not stat.S_ISREG(source.st_mode) or source.st_size != expected_size:
            raise ValueError("archive type or byte count differs from the manifest")
        if chunk_size <= 0:
            raise ValueError("read-ahead chunk size must be positive")

        def read(offset):
            size = min(expected_size - offset, chunk_size)
            data = os.pread(stream.fileno(), size, offset)
            if len(data) != size:
                raise OSError("short archive read")
            return data

        offsets = iter(range(0, expected_size, chunk_size))
        with ThreadPoolExecutor(max_workers=6) as pool:
            queue = deque()
            for _ in range(12):
                offset = next(offsets, None)
                if offset is None:
                    break
                queue.append(pool.submit(read, offset))
            while queue:
                data = queue.popleft().result()
                offset = next(offsets, None)
                if offset is not None:
                    queue.append(pool.submit(read, offset))
                digest.update(data)
                hashed += len(data)
                now = time.monotonic()
                if now >= next_log:
                    print(json.dumps({"hashedBytes": hashed, "seconds": now - started}), flush=True)
                    next_log = now + 60
        if identity(source) != identity(path.stat()):
            raise RuntimeError("archive changed during verification")
    if hashed != expected_size or digest.hexdigest() != expected_hash:
        raise ValueError("archive digest or byte count differs from the manifest")
    return {"verifiedBytes": hashed, "sha256": digest.hexdigest(), "seconds": time.monotonic() - started}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("bytes", type=int)
    parser.add_argument("sha256")
    args = parser.parse_args()
    print(json.dumps(verify(args.archive, args.bytes, args.sha256)), flush=True)
