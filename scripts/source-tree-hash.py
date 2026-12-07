#!/usr/bin/env python3
"""Deterministic SHA-256 fingerprint of ZEVM's build, source, and formal-proof tree.

Read-only (writes nothing). Excludes generated reports (`verify/v0.2.0-verification-report.json`),
benchmarks/results, docs, and build caches so both the verification report and the live Mainnet
proof bundle can record the exact tree hash without circular dependencies.
"""
from __future__ import annotations

import hashlib
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SINGLE_FILES = (
    "build.zig",
    "build.zig.zon",
    "native-dependencies.json",
    "MEMORY.md",
    "spec/lean/lakefile.toml",
    "spec/lean/lean-toolchain",
    "verify/lean/lakefile.toml",
    "verify/lean/lean-toolchain",
)

# `None` hashes every file under the directory. `src` needs that: Zig compiles
# `@embedFile` inputs (the Mainnet, Sepolia, and Hoodi genesis `.alloc.rlp`
# files) into the binary, so an extension allow-list would let consensus
# inputs change without changing the fingerprint.
SCAN_DIRS = (
    ("src", None),
    ("include", (".h",)),
    ("npm/zevm/native", (".c", ".h")),
    ("spec/lean", (".lean",)),
    ("verify/lean", (".lean",)),
    ("verify/smt", (".py", ".json", ".smt2")),
    ("verify/llvm", (".py",)),
    ("verify/zig", (".zig",)),
    ("verify/zean", (".json",)),
    ("tools", (".zig", ".sh", ".cjs", ".mjs", ".py")),
)

SKIP_PARTS = {".lake", ".zig-cache", "zig-out", "__pycache__", "node_modules"}


def collect_files() -> list[Path]:
    seen: set[str] = set()
    files: list[Path] = []
    for rel in SINGLE_FILES:
        p = ROOT / rel
        if p.is_file() and rel not in seen:
            seen.add(rel)
            files.append(p)
    for base, exts in SCAN_DIRS:
        base_path = ROOT / base
        if not base_path.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(base_path):
            dirnames[:] = sorted(d for d in dirnames if d not in SKIP_PARTS)
            for fname in sorted(filenames):
                if exts is not None and not fname.endswith(exts):
                    continue
                p = Path(dirpath) / fname
                rel = p.relative_to(ROOT).as_posix()
                if rel not in seen:
                    seen.add(rel)
                    files.append(p)
    files.sort(key=lambda p: p.relative_to(ROOT).as_posix())
    return files


def compute_tree_sha256() -> tuple[str, int]:
    h = hashlib.sha256()
    files = collect_files()
    for p in files:
        rel = p.relative_to(ROOT).as_posix()
        file_digest = hashlib.sha256(p.read_bytes()).hexdigest()
        h.update(f"{rel}\0{file_digest}\n".encode("utf-8"))
    return h.hexdigest(), len(files)


def embedded_inputs_outside_fingerprint() -> list[str]:
    """Returns `@embedFile` targets in `src` that the fingerprint does not cover."""
    import re

    covered = {p.resolve() for p in collect_files()}
    missing: list[str] = []
    for p in sorted((ROOT / "src").rglob("*.zig")):
        for target in re.findall(r'@embedFile\("([^"]+)"\)', p.read_text(encoding="utf-8")):
            resolved = (p.parent / target).resolve()
            if resolved not in covered:
                missing.append(f"{p.relative_to(ROOT).as_posix()} -> {target}")
    return missing


def main() -> int:
    if "--check-embeds" in sys.argv:
        missing = embedded_inputs_outside_fingerprint()
        for entry in missing:
            print(f"embedded input not fingerprinted: {entry}", file=sys.stderr)
        return 1 if missing else 0
    digest, count = compute_tree_sha256()
    if "--json" in sys.argv:
        print(f'{{"srcTreeSha256":"{digest}","fileCount":{count}}}')
    else:
        print(digest)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
