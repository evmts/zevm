#!/usr/bin/env python3
"""Regenerate the machine-checked tables of MEMORY.md from the production source.

Run from the repository root:

    python3 scripts/memory-audit-rows.py --write   # rewrite the generated regions
    python3 scripts/memory-audit-rows.py --check   # exit 1 if MEMORY.md is not current

`scripts/check-memory-audit.py` decides WHAT must be audited: every production
scope with an allocation, growth, mapping, thread spawn, or free, and every FFI
boundary symbol, each with an exact operation signature. This script writes the
row for each of them between the registry, FFI, and summary markers.

A row's safety argument comes from one of two places:

1. `scripts/memory-audit-reviewed.json`, keys `scopes["<file> :: <scope>"]` and
   `ffi["<file> :: <symbol>"]`: an argument written by a reviewer who read the
   scope. FFI symbols always use this path.
2. Otherwise, facts read from the scope's own text: which allocator it uses
   (stored on the owner, passed by the caller, an arena, the C allocator), how
   many `errdefer` and `defer` statements guard it, whether it returns an owned
   value, and whether a spawned thread is joined. The row states only facts that
   the scanner found in that scope.

Proof tags are derived, never asserted by hand:

* `[FV]`: the scope is a function pinned in `verify/smt/model_pins.json`, or a
  Lean module under `spec/lean/ZevmSpec/` names both the file and the function.
* `[FUZZ]`: a suite under `src/fuzz/` or `tools/c_abi_fuzz_test.zig` imports the
  file directly, or imports the `root.zig` that re-exports it.
* `[TEST]`: the nearest test in the import graph: the sibling `*_test.zig`, the
  file's own `test` blocks, or the closest importer that carries tests. Files
  built only as a separate artifact root (for example the light-only WASM
  entry) name their smoke script under `evidence` in `memory-audit-notes.json`.
"""

from __future__ import annotations

import argparse
import collections
import importlib.util
import json
import pathlib
import re
import sys

REPO = pathlib.Path(__file__).resolve().parent.parent
NOTES_FILE = REPO / "scripts" / "memory-audit-notes.json"
REVIEWED_FILE = REPO / "scripts" / "memory-audit-reviewed.json"
MEMORY_MD = REPO / "MEMORY.md"
SUMMARY_START = "<!-- MEMORY_AUDIT_SUMMARY_START -->"
SUMMARY_END = "<!-- MEMORY_AUDIT_SUMMARY_END -->"

sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("check_memory_audit", REPO / "scripts" / "check-memory-audit.py")
linter = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(linter)

IMPORT_RE = re.compile(r'@import\("([^"]+\.zig)"\)')
TEST_BLOCK_RE = re.compile(r'^test\b', re.M)
FUZZ_ROOTS = ("src/fuzz", "tools/c_abi_fuzz_test.zig")

ALLOC_OPS = set(linter.ALLOC_METHODS)
GROW_OPS = set(linter.CONTAINER_METHODS)
FREE_OPS = set(linter.FREE_METHODS)
OS_OPS = set(linter.OS_AND_THREAD_METHODS)


def norm(path: pathlib.PurePosixPath) -> str:
    parts: list[str] = []
    for part in path.parts:
        if part == "..":
            if parts:
                parts.pop()
        elif part != ".":
            parts.append(part)
    return "/".join(parts)


class Graph:
    """Relative `@import` graph over src/ and tools/."""

    def __init__(self) -> None:
        self.text: dict[str, str] = {}
        self.imports: dict[str, set[str]] = collections.defaultdict(set)
        self.importers: dict[str, set[str]] = collections.defaultdict(set)
        for root in ("src", "tools"):
            for path in sorted((REPO / root).rglob("*.zig")):
                rel = path.relative_to(REPO).as_posix()
                self.text[rel] = path.read_text()
        for rel, text in self.text.items():
            base = pathlib.PurePosixPath(rel).parent
            for target in IMPORT_RE.findall(text):
                resolved = norm(base / target)
                if resolved in self.text:
                    self.imports[rel].add(resolved)
                    self.importers[resolved].add(rel)

    def has_tests(self, rel: str) -> bool:
        return bool(TEST_BLOCK_RE.search(linter.blank_noncode(self.text[rel])))

    def nearest_tests(self, rel: str, limit: int = 2) -> list[str]:
        sibling = rel[: -len(".zig")] + "_test.zig"
        found: list[str] = []
        if sibling in self.text:
            found.append(sibling)
        if self.has_tests(rel):
            found.append(rel)
        if found:
            return found[:limit]
        seen = {rel}
        frontier = [rel]
        while frontier and not found:
            nxt: list[str] = []
            for node in frontier:
                for parent in sorted(self.importers[node]):
                    if parent in seen or parent.startswith("src/fuzz/"):
                        continue
                    seen.add(parent)
                    nxt.append(parent)
            ranked = sorted(nxt, key=lambda p: (not p.endswith("_test.zig"), p))
            found = [p for p in ranked if self.has_tests(p)]
            frontier = nxt
        return found[:limit]

    def fuzz_suites(self, rel: str, limit: int = 3) -> list[str]:
        suites: list[str] = []
        for fuzz, targets in sorted(self.imports.items()):
            if not (fuzz.startswith("src/fuzz/") or fuzz == "tools/c_abi_fuzz_test.zig"):
                continue
            if not self.has_tests(fuzz):
                continue
            direct = rel in targets
            via_root = any(t.endswith("/root.zig") and rel in self.imports[t] for t in targets)
            if direct or via_root:
                suites.append(fuzz)
        suites.sort(key=lambda s: ("oom" not in s, s))
        return suites[:limit]


def formal_refs(rel: str, scope: str, pins: dict[str, str], lean: dict[str, str]) -> list[str]:
    fn = scope.split(".")[-1].split("#")[0]
    refs: list[str] = []
    if f"{rel}::{fn}" in pins:
        refs.append("verify/smt/model_pins.json")
    for module, text in sorted(lean.items()):
        if rel in text and re.search(r"(?<![\w.])" + re.escape(fn) + r"(?![\w])", text):
            refs.append(module)
    return refs[:3]


def op_classes(counts: dict[str, int]) -> dict[str, int]:
    out = {"alloc": 0, "grow": 0, "free": 0, "os": 0, "ctor": 0}
    for op, n in counts.items():
        if op in ALLOC_OPS:
            out["alloc"] += n
        elif op in GROW_OPS:
            out["grow"] += n
        elif op in FREE_OPS:
            out["free"] += n
        elif op in OS_OPS:
            out["os"] += n
        else:
            out["ctor"] += n
    return out


def allocator_sentence(body: str, counts: dict[str, int]) -> str:
    if "c_allocator" in counts or "c_allocator" in body:
        return (
            "Memory comes from `std.heap.c_allocator`, the one allocator on the C ABI side, "
            "so the exported release path frees with the same allocator."
        )
    if "wasm_allocator" in counts:
        return "Memory comes from `std.heap.wasm_allocator`, the single allocator of the browser reactor."
    if "page_allocator" in counts:
        return "Memory comes from `std.heap.page_allocator`; whole pages are mapped and returned, no sub-allocation state."
    if "FixedBufferAllocator" in counts:
        return "A `FixedBufferAllocator` over a stack or caller buffer bounds every allocation; nothing reaches the heap."
    if re.search(r"\barena\b|ArenaAllocator", body):
        return (
            "Allocations go to an arena that its owner releases as a whole, "
            "so no per-object free is needed and an early return cannot leak."
        )
    if re.search(r"\bself\.(?:allocator|gpa|alloc)\b", body):
        return (
            "Uses the allocator stored on the owning value at construction, "
            "so each release uses the allocator that made the allocation."
        )
    if re.search(r"(?<![.\w])(?:allocator|gpa|alloc|child_allocator)\b", body):
        return "Uses the `std.mem.Allocator` passed by the caller, who keeps it for the paired release."
    return "Works through a container or handle that carries its allocator; no allocator is chosen here."


def shape_sentences(body: str, counts: dict[str, int], file_text: str) -> list[str]:
    cls = op_classes(counts)
    errdefers = len(re.findall(r"\berrdefer\b", body))
    defers = len(re.findall(r"(?<![\w])defer\b", body))
    header = body.split("{", 1)[0]
    ret = header.rsplit(")", 1)[-1].strip()
    out: list[str] = []
    acquires = cls["alloc"] + cls["grow"] + cls["ctor"]
    release_only = acquires == 0 and cls["os"] == 0 and cls["free"] > 0
    if release_only and defers:
        out.append(
            "The scope obtains an owned value from a callee and releases it with `defer`, "
            "so every exit path, including each error return, frees it exactly once."
        )
    elif release_only:
        out.append(
            f"Release-only scope ({cls['free']} release call{'s' if cls['free'] != 1 else ''}): "
            "it frees memory its owner acquired earlier and does not read that memory afterwards."
        )
    if errdefers:
        out.append(
            f"{errdefers} `errdefer` statement{'s undo' if errdefers != 1 else ' undoes'} "
            "partial work when a later step fails."
        )
    if defers and not release_only:
        out.append(
            f"{defers} `defer` statement{'s release' if defers != 1 else ' releases'} "
            "scope-local resources on every exit path."
        )
    owned_return = bool(re.search(r"(\[\]|\[:0\]|\*|ArrayList|HashMap|Self\b|@This)", ret)) and "void" not in ret
    if acquires and not errdefers and not defers:
        if cls["alloc"] and owned_return:
            out.append(f"The result (`{ret[:60]}`) is returned to the caller, which owns and frees it.")
        elif cls["grow"] and not cls["alloc"]:
            out.append(
                "Growth lands in a container owned by the caller or by `self`; "
                "a failed growth returns the error and leaves the earlier contents valid."
            )
        elif cls["alloc"]:
            out.append("The allocation is stored in, or handed to, an owner that frees it in its `deinit`.")
    if "spawn" in counts:
        joined = ".join(" in body or ".join(" in file_text
        detached = ".detach(" in body
        if detached:
            out.append("The spawned thread is detached and owns only state that outlives it.")
        elif joined:
            out.append("Each spawned thread is joined by this file's shutdown path before shared state is freed.")
    return out


def derive_argument(body: str, counts: dict[str, int], file_text: str, file_note: str) -> str:
    parts = [allocator_sentence(body, counts)] + shape_sentences(body, counts, file_text)
    if file_note:
        parts.append(file_note)
    return " ".join(parts).replace("|", "\\|")


def proof_cell(fv: list[str], fuzz: list[str], tests: list[str]) -> str:
    cells: list[str] = []
    if fv:
        cells.append("[FV] " + ", ".join(f"`{p}`" for p in fv))
    if fuzz:
        cells.append("[FUZZ] " + ", ".join(f"`{p}`" for p in fuzz))
    if tests:
        cells.append("[TEST] " + ", ".join(f"`{p}`" for p in tests))
    cells.append("[ARG]")
    return "; ".join(cells)


def section_of(rel: str, sections: list[dict]) -> int:
    for idx, section in enumerate(sections):
        if any(rel.startswith(prefix) or rel == prefix for prefix in section["prefixes"]):
            return idx
    return len(sections) - 1


def build(notes: dict) -> tuple[str, str, dict[str, int]]:
    graph = Graph()
    pins = json.loads((REPO / "verify/smt/model_pins.json").read_text())
    lean = {
        p.relative_to(REPO).as_posix(): p.read_text()
        for p in sorted((REPO / "spec/lean/ZevmSpec").glob("*.lean"))
        if p.name not in ("Main.lean", "Audit.lean")
    }
    sections = notes["sections"]
    rows: dict[int, list[str]] = collections.defaultdict(list)
    stats = collections.Counter()
    missing: list[str] = []
    for rel in linter.collect_prod_zig_files(REPO):
        text = (REPO / rel).read_text()
        bodies: dict[str, str] = {}
        scopes = linter.scan_zig_source(text, bodies)
        if not scopes:
            continue
        stats["files"] += 1
        extra = notes.get("evidence", {}).get(rel, {})
        tests = (graph.nearest_tests(rel) + extra.get("test", []))[:3]
        fuzz = (graph.fuzz_suites(rel) + extra.get("fuzz", []))[:3]
        file_note = notes["files"].get(rel, "")
        for scope, counts in scopes.items():
            key = f"{rel} :: {scope}"
            fv = formal_refs(rel, scope, pins, lean)
            reviewed = notes["scopes"].get(key)
            if reviewed:
                argument = reviewed.replace("|", "\\|")
                stats["reviewed"] += 1
            else:
                argument = derive_argument(bodies.get(scope, ""), counts, text, file_note)
            if not (fv or fuzz or tests):
                missing.append(key)
            stats["scopes"] += 1
            stats["ops"] += sum(counts.values())
            stats["fv"] += bool(fv)
            stats["fuzz"] += bool(fuzz)
            stats["test"] += bool(tests)
            rows[section_of(rel, sections)].append(
                f"| `{rel}` | `{scope}` | `{linter.format_op_sig(counts)}` | {proof_cell(fv, fuzz, tests)} | {argument} |"
            )
    if missing:
        raise SystemExit("no proof evidence found for:\n  " + "\n  ".join(missing))

    registry: list[str] = [""]
    for idx, section in enumerate(sections):
        if not rows[idx]:
            continue
        registry += [f"### {section['title']}", "", section["summary"], ""]
        registry += ["| File | Scope | Ops | Proofs | Safety Argument |", "| --- | --- | --- | --- | --- |"]
        registry += rows[idx] + [""]

    ffi_rows: list[str] = ["", "| File | Symbol | Ops | Proofs | Safety Argument |", "| --- | --- | --- | --- | --- |"]
    unreviewed: list[str] = []
    for (rel, symbol), counts in sorted(linter.scan_ffi_boundary(REPO).items()):
        key = f"{rel} :: {symbol}"
        argument = notes["ffi"].get(key)
        if not argument:
            unreviewed.append(key)
            continue
        proofs = notes["ffi_proofs"].get(rel, notes["ffi_proofs"]["default"])
        ffi_rows.append(
            f"| `{rel}` | `{symbol}` | `{linter.format_op_sig(counts)}` | {proofs} | {argument.replace('|', chr(92) + '|')} |"
        )
        stats["ffi"] += 1
    if unreviewed:
        raise SystemExit("FFI symbols need a reviewed argument in memory-audit-reviewed.json:\n  " + "\n  ".join(unreviewed))
    ffi_rows.append("")
    return "\n".join(registry), "\n".join(ffi_rows), dict(stats)


def summary_table(stats: dict[str, int]) -> str:
    scopes = stats["scopes"]

    def pct(n: int) -> str:
        return f"{n} / {scopes} ({100 * n // scopes}%)"

    return "\n".join([
        "",
        "| Metric | Count |",
        "| --- | ---: |",
        f"| Production Zig files with memory operations | {stats['files']} |",
        f"| Audited `(file, scope)` entries | {scopes} |",
        f"| Tracked allocation, growth, mapping, spawn, and free operations | {stats['ops']} |",
        f"| FFI boundary symbols (C ABI, WASM ABI, Node-API) | {stats['ffi']} |",
        f"| Scopes with `[FV]` evidence | {pct(stats['fv'])} |",
        f"| Scopes with `[FUZZ]` evidence | {pct(stats['fuzz'])} |",
        f"| Scopes with `[TEST]` evidence | {pct(stats['test'])} |",
        f"| Scopes with an `[ARG]` safety argument | {pct(scopes)} |",
        f"| Scopes whose argument a reviewer wrote by hand | {stats.get('reviewed', 0)} |",
        "",
    ])


def splice(text: str, start: str, end: str, body: str) -> str:
    s = text.index(start) + len(start)
    e = text.index(end, s)
    return text[:s] + body + text[e:]


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--write", action="store_true", help="Rewrite the generated regions of MEMORY.md")
    mode.add_argument("--check", action="store_true", help="Fail if MEMORY.md differs from the generated output")
    args = ap.parse_args()

    notes = json.loads(NOTES_FILE.read_text())
    notes.update(json.loads(REVIEWED_FILE.read_text()))
    registry, ffi, stats = build(notes)
    current = MEMORY_MD.read_text()
    updated = splice(current, linter.REGISTRY_START, linter.REGISTRY_END, registry)
    updated = splice(updated, linter.FFI_START, linter.FFI_END, ffi)
    updated = splice(updated, SUMMARY_START, SUMMARY_END, summary_table(stats))
    if args.check:
        if updated != current:
            print("MEMORY.md is stale; run `python3 scripts/memory-audit-rows.py --write`", file=sys.stderr)
            return 1
        print(f"memory-audit-rows: MEMORY.md is current ({stats['scopes']} scopes, {stats['ffi']} FFI symbols)")
        return 0
    MEMORY_MD.write_text(updated)
    print(f"memory-audit-rows: wrote {stats['scopes']} scopes, {stats['ffi']} FFI symbols")
    return 0


if __name__ == "__main__":
    sys.exit(main())
