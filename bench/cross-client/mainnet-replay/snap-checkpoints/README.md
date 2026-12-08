# Read flushed SNAP shard checkpoints

Inspect a native ZEVM seed's account-keyspace progress. Pass its `kv` directory to this one-shot Python 3 reader. The JSON contains percentages for each of the 16 high-nibble shards, the aggregate, the global checkpoint pivot, the manifest checksum and the amount of metadata read.

From the repository root, run the offline tests and try a native fixture.

```sh
tool=bench/cross-client/mainnet-replay/snap-checkpoints
python3 -B -m unittest discover -s "$tool" -p 'test_checkpoint_observer.py'
python3 -IB "$tool/checkpoint_observer.py" "$tool/fixtures/accounts"
```

For a Linux seed, set `ZEVM_DATADIR` to the node's data directory and run as its file owner. Sample between scored runs. One invocation performs at most two attempts.

```sh
ionice -c3 nice -n19 python3 -IB "$tool/checkpoint_observer.py" "${ZEVM_DATADIR:?}/kv"
```

| Output | Meaning |
| --- | --- |
| `accountKeyspace.keyspacePct` | Fraction of the 256-bit account-hash space covered by persisted account-download cursors. A shard marked done contributes its full width. |
| `storageAccountScanKeyspace.keyspacePct` | Fraction of **account-hash space** scanned for storage/code work. Each cursor advances after the client finishes the window's storage and code tasks. The remaining number of slots and time depend on which contracts lie ahead. |
| `observedShards` and `completeMarker` | All 16 shard cursors are required to compute a numeric aggregate. A global completion marker independently proves 100% after the client clears individual cursors. An incomplete set otherwise yields `null`. |
| `manifestSha256` and `manifestFlushedSequence` | Identity and published sequence watermark of the immutable table set. The live memtable and WAL may contain newer progress. |
| `globalCheckpointPivot…` | Pivot from the global metadata record. Individual shard records contain no pivot field. Use the seed's health or progress telemetry to identify repivots. |

The reader opens the manifest and only its listed metadata-column SSTs. It validates CRC32C trailers, format magic, key ordering, block offsets, table coverage and cursor encoding. A pinned manifest inode and a final identity check detect publication races. Caps per attempt are 512 KiB of manifest, 256 metadata tables and 2 MiB of total file data. Each immutable SST is closed immediately after reading, so the reader holds at most four descriptors even for a 256-table generation. The output includes the table count and its limit. Linux opens use `O_RDONLY`, `O_NOATIME` and `O_NOFOLLOW`. The tool emits an unavailable result on stderr and exits with status 2 for an unsupported format, corrupt input, exceeded cap or unresolved race. Successful partial coverage is distinguishable by its `null` aggregate.

### Rebuild the test fixtures

The fixtures contain 3,792 bytes of synthetic manifest and metadata table data. The account fixture tests L0 overwrite precedence. The partial fixture omits one shard. The storage fixture clears the account cursors, starts a storage scan and forces native compaction. Independently regenerate all three using the repository's native Zig toolchain and compare the bytes.

```sh
tool=bench/cross-client/mainnet-replay/snap-checkpoints
scratch=$(mktemp -d)
cp "$tool/make_fixture.zig" "$scratch/"
ln -s "$PWD/src" "$scratch/src"
zig build-exe "$scratch/make_fixture.zig" -lc -O ReleaseFast -femit-bin="$scratch/make-fixture"
for mode in accounts partial storage; do
  "$scratch/make-fixture" "$scratch/$mode" "$mode" &&
    cmp "$tool/fixtures/$mode/MANIFEST" "$scratch/$mode/kv/MANIFEST" &&
    diff -r "$tool/fixtures/$mode/meta" "$scratch/$mode/kv/meta" || exit 1
done
```

The generator creates its output directory and refuses an existing path. Fixture generation and byte verification were tested with Zig 0.15.2. Native formats and cursor writes are defined in [manifest.zig](../../../../src/lsm/manifest.zig), [sstable.zig](../../../../src/lsm/sstable.zig) and [flat_sink.zig](../../../../src/snapsync/flat_sink.zig).
