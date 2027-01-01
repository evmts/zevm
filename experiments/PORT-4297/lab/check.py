"""Acceptance run: original vs bound win32-arm64 addon on identical input.

  python check.py --original zevm.node --bound out/zevm.node --bridge out/bridge.dll \
      --node node.exe --bun bun.exe --workload requests.jsonl --reference responses.json
"""
import argparse
import json
import pathlib
import random
import struct
import sys

from unicorn import UcError

from winarm64 import IMAGE, JsError, LoadError, Pe, Process, napi_exports

parser = argparse.ArgumentParser()
for name in ("original", "bound", "bridge", "node", "bun", "workload", "reference"):
    parser.add_argument(f"--{name}", required=True, type=pathlib.Path)
opt = parser.parse_args()
original, bound, bridge = (p.read_bytes() for p in (opt.original, opt.bound, opt.bridge))
node_exports, bun_exports = napi_exports(opt.node), napi_exports(opt.bun)
requests = opt.workload.read_text().splitlines()
reference = json.loads(opt.reference.read_text())
failures = 0


def check(label, ok, detail=""):
    global failures
    failures += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {label}{'  ' + detail if detail else ''}")


def run(data, **machine):
    process = Process(**machine).load(data)
    node = process.js("nodeCreate", '{"chain_id":31337}')
    return [process.js("nodeRpc", node, line) for line in requests]


def outcome(data, **machine):
    try:
        got = run(data, **machine)
    except LoadError as error:
        return f"error {error.code}"
    except (RuntimeError, UcError) as error:
        return f"crash ({str(error)[:60]})"
    same = sum(a == b for a, b in zip(got, reference, strict=True))
    return "works" if same == len(reference) else f"wrong answers ({same}/{len(reference)})"


# 1. Machines x hosts. node.exe and bun.exe export lists come from the shipped binaries.
renamed = {"host": "my-app.exe", "host_exports": node_exports}
machines = [
    ("node.exe, VC++ runtime installed", {"host_exports": node_exports, "redist": True}, "works", "works"),
    ("node.exe, clean Windows", {"host_exports": node_exports}, "error 126", "works"),
    ("renamed node / single-exe app, VC++ installed", {**renamed, "redist": True}, "error 126", "works"),
    ("renamed node / single-exe app, clean Windows", renamed, "error 126", "works"),
    ("bun.exe, VC++ installed", {"host": "bun.exe", "host_exports": bun_exports, "redist": True, "answers_node_exe": True}, "works", "works"),
    ("bun.exe, clean Windows", {"host": "bun.exe", "host_exports": bun_exports, "answers_node_exe": True}, "error 126", "works"),
]
print(f"workload: {len(requests)} requests, compared byte for byte with the linux-x64 addon")
for label, machine, want_original, want_bound in machines:
    a, b = outcome(original, **machine), outcome(bound, **machine)
    check(f"{label:48}", (a, b) == (want_original, want_bound), f"original: {a:10} bound: {b}")

# 2. The rest of the addon surface through the bridge.
p = Process(host_exports=node_exports).load(bound)
node = p.js("nodeCreate", "{}")
request = '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}'
check("nodeRpcAsync resolves", p.js("nodeRpcAsync", node, request) == p.js("nodeRpc", node, request))
light = p.js("lightInit", 0, "http://127.0.0.1:1", "http://127.0.0.1:1")


def throws(name, *args):
    try:
        p.js(name, *args)
    except JsError as error:
        return error
    return None


check("light-client handle rejected as a node (type tag)", throws("nodeRpc", light, request) is not None)
check("non-string request rejected", throws("nodeRpc", node, 42) is not None)
check("invalid node config rejected", throws("nodeCreate", '{"nope":1}') is not None)
p.js("nodeDestroy", node)
check("closed node rejected", throws("nodeRpc", node, request) is not None)
p.js("lightShutdown", light)

# 3. Memory routines, executed as ARM64 code against Python's answers.
m = Process()
symbols = m.map_image(bridge).exports()
fn = {n: IMAGE + symbols[n] for n in ("memcpy", "memmove", "memset", "memcmp", "memchr")}
rng, cases = random.Random(4297), 0
at = m.alloc(4096)
for n in [*range(0, 200), 255, 256, 257, 1000, 1024]:
    noise = bytes(rng.randrange(256) for _ in range(2048))
    for shift in (0, 1, 7, 16, 33, 64, 65, -1, -7, -16, -33, -64, -65, 700):
        want = bytearray(noise)
        want[300 + shift:300 + shift + n] = noise[300:300 + n]
        m.write(at, noise)
        ret = m.call(fn["memmove" if abs(shift) < max(n, 1) else "memcpy"], at + 300 + shift, at + 300, n)
        assert ret == at + 300 + shift and m.read(at, 2048) == bytes(want), ("move", n, shift)
        cases += 1
    want = bytearray(noise)
    want[301:301 + n] = b"\xa5" * n
    m.write(at, noise)
    assert m.call(fn["memset"], at + 301, 0x7A5, n) == at + 301 and m.read(at, 2048) == bytes(want), ("set", n)
    for flip in {None, 0, n // 2, n - 1} if n else {None}:
        other = bytearray(noise[:n])
        if flip is not None: other[flip] ^= 0x80
        m.write(at, noise[:n]); m.write(at + 2049, other)
        got = struct.unpack("<i", struct.pack("<I", m.call(fn["memcmp"], at, at + 2049, n) & 0xFFFFFFFF))[0]
        want_sign = (noise[:n] > bytes(other)) - (noise[:n] < bytes(other))
        assert (got > 0) - (got < 0) == want_sign, ("cmp", n, flip)
        text = bytearray(b"\1" * n)
        if flip is not None: text[flip:] = b"\2" * (n - flip)
        m.write(at + 5, bytes(text) + b"\2" * 32)
        assert m.call(fn["memchr"], at + 5, 0x102, n) == (0 if flip is None else at + 5 + flip), ("chr", n, flip)
        cases += 2
    cases += 1
check("memcpy/memmove/memset/memcmp/memchr", True, f"{cases} cases")
edge = 0x30000000
m.uc.mem_map(edge, 0x1000)
m.write(edge, b"\1" * 0x1000)
for n in range(0, 140):  # buffers touching an unmapped page: any over-read faults
    end = edge + 0x1000 - n
    m.call(fn["memcpy"], at, end, n); m.call(fn["memcpy"], end, at, n); m.call(fn["memset"], end, 1, n)
    m.call(fn["memcmp"], end, end, n); m.call(fn["memchr"], end, 9, n)
check("no access past the end of a buffer", True, "700 page-edge calls")

# 4. The graft itself.
a, b = Pe(original), Pe(bound)
slots = {s for dll, syms in a.imports() if dll.lower() in ("node.exe", "vcruntime140.dll") for _, s in syms}
first_section = min(raw for *_, raw in a.sections if raw)
changed = {i for i in range(first_section, len(original)) if original[i] != bound[i]}
allowed = {a.off(s) + i for s in slots for i in range(8)}
check("original code and data unchanged outside replaced import slots", changed <= allowed, f"{len(changed)} bytes in {len(slots)} slots")
check("relocations preserved", sorted([*a.relocations(), *slots]) == sorted(b.relocations()), f"{len(list(a.relocations()))} + {len(slots)}")
starts = [b.u32(b.off(b.dir(3)[0]) + i) for i in range(0, b.dir(3)[1], 8)]
check("unwind table sorted and extended", starts == sorted(starts) and b.dir(3)[1] > a.dir(3)[1], f"{a.dir(3)[1] // 8} -> {len(starts)}")
check("exports unchanged", a.exports() == b.exports())

# 5. Negative controls: each must be caught.
crippled = [n for n in node_exports if n != "napi_type_tag_object"]
check("control: host without a needed Node-API symbol", outcome(bound, host_exports=crippled) == "error 1114")
swapped = bytearray(bound)
names = {name: b.off(slot) for dll, syms in a.imports() for name, slot in syms if slot in slots}
x, y = names["memcpy"], names["memset"]
swapped[x:x + 8], swapped[y:y + 8] = bound[y:y + 8], bound[x:x + 8]
result = outcome(bytes(swapped), host_exports=node_exports)
check("control: memcpy and memset slots swapped", result != "works", result)
unrelocated = bytearray(bound)
struct.pack_into("<II", unrelocated, b.opt + 112 + 5 * 8, 0, 0)
result = outcome(bytes(unrelocated), host_exports=node_exports)
check("control: relocations dropped", result != "works", result)
print("PASS" if not failures else f"{failures} FAILED")
sys.exit(bool(failures))
