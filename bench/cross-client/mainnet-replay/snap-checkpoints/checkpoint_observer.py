"""Read checksummed metadata from one published immutable ZEVM LSM file set."""

import argparse
import hashlib
import json
import os
import stat
import struct
import sys
import time
from contextlib import ExitStack
from datetime import datetime, timezone

MAX_BYTES = 2 * 1024 * 1024
MANIFEST_MAX = 512 * 1024
TABLES_MAX = 256
FOOTER = struct.Struct("<QIQIQQI8s")
ENTRY = struct.Struct("<HI")
HANDLE = struct.Struct("<QI")
U32 = struct.Struct("<I")
ROW = struct.Struct("<QBB")
MANIFEST = struct.Struct("<8sQQ")
SHARDS = 16
WANTED = {b"snap_cursor", b"snap_storage_done"} | {
    p + format(i, "x").encode() for p in (b"snap_shard_", b"snap_stor_") for i in range(SHARDS)
}
CRCS = []
for i in range(256):
    for _ in range(8):
        i = (i >> 1) ^ (0x82F63B78 if i & 1 else 0)
    CRCS.append(i)


class Changed(Exception):
    pass


def require(ok, msg):
    if not ok:
        raise ValueError(msg)


def crc(data):
    c = 0xFFFFFFFF
    for b in data:
        c = CRCS[(c ^ b) & 255] ^ (c >> 8)
    return c ^ 0xFFFFFFFF


def checked(data):
    require(
        len(data) >= 4 and U32.unpack_from(data, len(data) - 4)[0] == crc(data[:-4]), "CRC32C mismatch"
    )
    return data[:-4]


def entries(data):
    pos = 0
    while pos < len(data):
        require(pos + ENTRY.size <= len(data), "short entry header")
        offset = pos
        k, v = ENTRY.unpack_from(data, pos)
        pos += ENTRY.size
        length = 0 if v == 0xFFFFFFFF else v
        require(pos + k + length <= len(data), "short entry")
        key = bytes(data[pos : pos + k])
        pos += k
        yield offset, key, None if v == 0xFFFFFFFF else data[pos : pos + length]
        pos += length


def block_entries(data):
    require(len(data) >= 4, "missing restart count")
    count = U32.unpack_from(data, len(data) - 4)[0]
    edge = len(data) - 4 * (1 + count)
    require(edge >= 0, "restart offset outside block")
    records = list(entries(data[:edge]))
    require(
        count == (len(records) + 15) // 16
        and [r[0] for r in records[::16]] == [n[0] for n in U32.iter_unpack(data[edge:-4])],
        "invalid restart indexes",
    )
    require(all(a[1] < b[1] for a, b in zip(records, records[1:])), "keys out of order")
    return [(k, v) for _, k, v in records]


def decode_table(raw):
    buf = memoryview(raw)
    require(len(buf) >= FOOTER.size + 4, "short SST")
    at = len(buf) - FOOTER.size - 4
    top_off, top_len, filt_off, filt_len, n, deleted, bounds_size, magic = FOOTER.unpack_from(buf, at)
    edge = at - bounds_size
    require(magic == b"ZEVMSST2" and edge >= 0, "invalid SST footer")
    checked(buf[edge:])
    bounds = list(entries(buf[edge:at]))
    require(len(bounds) == 1 and bounds[0][2] is not None, "invalid SST bounds")
    segments = []

    def block(offset, length):
        end = offset + length + 4
        require(end <= edge, "block handle outside SST body")
        segments.append((offset, end))
        return checked(buf[offset:end])

    def follow(v):
        require(v is not None and len(v) == HANDLE.size, "invalid block handle")
        return block_entries(block(*HANDLE.unpack(v)))

    block(filt_off, filt_len)
    top = block_entries(block(top_off, top_len))
    selected = {}
    first = last = None
    total = tombs = 0
    for index_last, handle in top:
        idx = follow(handle)
        require(idx and idx[-1][0] == index_last, "index separator mismatch")
        for data_last, child in idx:
            rows = follow(child)
            require(
                rows and rows[-1][0] == data_last and (last is None or last < rows[0][0]),
                "data separator mismatch",
            )
            if first is None:
                first = rows[0][0]
            last = rows[-1][0]
            for k, v in rows:
                total += 1
                tombs += v is None
                if k in WANTED:
                    selected[k] = None if v is None else bytes(v)
    ordered = sorted(segments)
    require(
        ordered
        and ordered[0][0] == 0
        and ordered[-1][1] == edge
        and all(a[1] == b[0] for a, b in zip(ordered, ordered[1:])),
        "SST block coverage mismatch",
    )
    require(
        total == n and tombs == deleted and first == bounds[0][1] and last == bytes(bounds[0][2]),
        "SST summary mismatch",
    )
    return first, last, selected


def aggregate(values, prefix, complete):
    fractions = []
    total = 0
    observed = 0
    width = 1 << 252
    for i in range(SHARDS):
        value = values.get(prefix + format(i, "x").encode())
        if value is None:
            fractions.append(None)
            continue
        require(len(value) == 33 and value[-1] in (0, 1), "invalid shard cursor")
        start = i * width
        origin = int.from_bytes(value[:32], "big")
        require(start <= origin < start + width, "cursor outside its shard")
        done = bool(value[-1])
        require(not done or origin == start + width - 1, "malformed completed-shard origin")
        amount = width if done else origin - start
        total += amount
        observed += 1
        fractions.append({"id": i, "done": done, "keyspacePct": round(amount * 100 / width, 6)})
    return {
        "observedShards": observed,
        "completeMarker": complete,
        "keyspacePct": 100.0
        if complete
        else round(100 * total / (SHARDS * width), 6)
        if observed == SHARDS
        else None,
        "shards": fractions,
    }


def snapshot(kv):
    # Each path is relative to a fixed directory FD, with no symlinks followed.
    # File IDs are immutable, and the writer publishes each manifest via rename.
    flags = os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | getattr(os, "O_NOATIME", 0)
    before = time.monotonic_ns()
    bytes_read = 0
    with ExitStack() as close:

        def fd(path, flags, at=None):
            f = os.open(path, flags, dir_fd=at)
            close.callback(os.close, f)
            return f

        base = fd(kv, flags | os.O_DIRECTORY)
        meta = fd("meta", flags | os.O_DIRECTORY, base)

        def readfile(f, cap):
            nonlocal bytes_read
            st = os.fstat(f)
            require(
                stat.S_ISREG(st.st_mode)
                and 0 < st.st_size <= cap
                and bytes_read + st.st_size <= MAX_BYTES,
                "metadata read exceeds budget or invalid file",
            )
            data = os.pread(f, st.st_size, 0)
            require(len(data) == st.st_size, "short metadata file")
            bytes_read += len(data)
            return data, st

        man = fd("MANIFEST", flags, base)
        raw, st = readfile(man, MANIFEST_MAX)
        body = checked(memoryview(raw))
        require(len(body) >= MANIFEST.size, "short manifest")
        magic, next_id, seq = MANIFEST.unpack_from(body, 0)
        require(
            magic == b"ZEVMMAN2" and (len(body) - MANIFEST.size) % ROW.size == 0, "bad manifest format"
        )
        rows = list(ROW.iter_unpack(body[MANIFEST.size :]))
        ids = set()
        for id_, col, level in rows:
            require(
                0 < id_ < next_id and col < 12 and level < 5 and id_ not in ids, "invalid manifest row"
            )
            ids.add(id_)
        tables = [(level, i) for i, c, level in rows if c == 11]
        require(len(tables) <= TABLES_MAX, "metadata SST count exceeds budget")
        values = {}
        levels = {}
        for level, i in sorted(tables, key=lambda t: (t[0], -t[1])):
            try:
                f = os.open(f"{i:012d}.sst", flags, dir_fd=meta)
            except FileNotFoundError:
                raise Changed("metadata table retired") from None
            try:
                data, _ = readfile(f, MAX_BYTES)
            finally:
                os.close(f)
            low, high, cursors = decode_table(data)
            levels.setdefault(level, []).append((low, high))
            for k, v in cursors.items():
                if k not in values:
                    values[k] = v
        for level, ranges in levels.items():
            if level:
                ordered = sorted(ranges)
                require(
                    all(a[1] < b[0] for a, b in zip(ordered, ordered[1:])),
                    "overlapping sorted-level ranges",
                )
        end = os.stat("MANIFEST", dir_fd=base, follow_symlinks=False)
        if (st.st_dev, st.st_ino, st.st_size, st.st_ctime_ns, st.st_mtime_ns) != (
            end.st_dev,
            end.st_ino,
            end.st_size,
            end.st_ctime_ns,
            end.st_mtime_ns,
        ):
            raise Changed("manifest replaced during observation")
    v = values.get(b"snap_cursor")
    require(
        v is not None and len(v) == 105 and v[-1] in (0, 1), "global SNAP checkpoint missing or invalid"
    )
    storage_done = values.get(b"snap_storage_done")
    require(
        storage_done in (None, b"1") and (v[-1] or storage_done is None),
        "inconsistent phase-complete markers",
    )
    return {
        "sampleUtc": datetime.now(timezone.utc).isoformat(),
        "manifestSha256": hashlib.sha256(raw).hexdigest(),
        "manifestFlushedSequence": seq,
        "globalCheckpointPivotNumber": int.from_bytes(v[:8], "big"),
        "globalCheckpointPivotHash": "0x" + v[8:40].hex(),
        "globalCheckpointStateRoot": "0x" + v[40:72].hex(),
        "globalAccountsComplete": bool(v[-1]),
        "accountKeyspace": aggregate(values, b"snap_shard_", bool(v[-1])),
        "storageAccountScanKeyspace": aggregate(values, b"snap_stor_", storage_done == b"1"),
        "bytesRead": bytes_read,
        "metaTables": len(tables),
        "metaTableLimit": TABLES_MAX,
        "elapsedMs": (time.monotonic_ns() - before) / 1e6,
    }


if __name__ == "__main__":
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("kv")
    p = args.parse_args()
    try:
        for attempt in range(2):
            try:
                result = snapshot(p.kv)
                result["attempts"] = attempt + 1
                print(json.dumps(result, separators=(",", ":")))
                break
            except Changed:
                if attempt:
                    raise
    except (OSError, ValueError, Changed) as exc:
        print(json.dumps({"available": False, "reason": str(exc)}), file=sys.stderr)
        sys.exit(2)
