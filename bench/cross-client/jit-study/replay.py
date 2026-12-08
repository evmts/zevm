"""Run off, sync and background Tier 2 with a fixed two-core affinity and fresh caches."""
import argparse
import hashlib
import json
import os
import re
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('binary', type=Path)
parser.add_argument('bundle', type=Path)
parser.add_argument('out', type=Path)
parser.add_argument('--instrumented', action='store_true')
parser.add_argument('--cores', type=int, choices=(1,2), default=2)
args = parser.parse_args()
with args.bundle.open('rb') as f:
    if hashlib.file_digest(f, 'sha256').hexdigest() != '0d5f37acd48cef2568ffa25cfcfeeb16d0c842ecd02c1531fe32e6c6876ef184':
        raise ValueError('expected pinned 100-block mainnet fixture')
args.out.mkdir()
physical = {}
for cpu in sorted(os.sched_getaffinity(0)):
    topo = Path(f'/sys/devices/system/cpu/cpu{cpu}/topology')
    key = tuple((topo / part).read_text().strip() for part in ('physical_package_id', 'core_id'))
    physical.setdefault(key, cpu)
cpus = list(physical.values())[-args.cores:]
if len(cpus) != args.cores:
    raise ValueError('requested physical cores unavailable')
configs = {'off': [], 'sync': ['--jit'], 'bg1': ['--jit', '--jit-bg-workers', '1'],
           'bg1-same-threshold': ['--jit', '--jit-bg-workers', '1', '--jit-async-mult', '30']}
names = list(configs)
results = []
with args.binary.open('rb') as f:
    binary_sha = hashlib.file_digest(f, 'sha256').hexdigest()
for round_no in range(4):
    for i in range(len(names)):
        name = names[(i+round_no) % len(names)]
        stem = f'{round_no}-{name}'
        raw = args.out / (stem + '.json')
        log = args.out / (stem + '.log')
        cmd = [args.binary.resolve(), '--bundle', args.bundle.resolve(), '--threads', '1',
               '--warmup', '1', '--iterations', '1', '--json', raw, *configs[name]]
        metrics = args.out / (stem + '.stderr')
        # A pipe preserves successive Zig File.writer streams. Regular-file writers can
        # restart at offset zero on each replay pass and overwrite preceding records.
        proc = subprocess.run(cmd, capture_output=True,
                              preexec_fn=lambda: os.sched_setaffinity(0, cpus))
        log.write_bytes(proc.stdout)
        metrics.write_bytes(proc.stderr)
        proc.check_returncode()
        detail = json.loads(raw.read_text())
        if (detail['transactions'], detail['exact_matches'], detail['actual_gas_total']) != (29560,29560,2973053521):
            raise ValueError(f'{stem}: receipt or gas divergence')
        passes = re.findall(r'^ZEVM_CPU_PASS (\d+) (\d+) (\d+) (\d+)$',metrics.read_text(),re.M)
        # JIT policies first run the independent serial interpreter for post-state validation.
        if args.instrumented and name != 'off':
            if len(passes) != 3 or tuple(map(int, passes[0][2:])) != (0, 0):
                raise ValueError(f'{stem}: missing serial reference pass')
            passes = passes[1:]
        if args.instrumented and len(passes) != 2:
            raise ValueError(f'{stem}: expected cold and repeat compiler profiles, got {len(passes)}')
        results.append(dict(round=round_no, policy=name, result=detail, passes=[dict(zip(
            ['elapsedNs','processCpuNs','codegenCpuNs','compileCalls'], map(int,p))) for p in passes]))
        print(stem, detail['cold_ms'],detail['warm_median_ms'],flush=True)
        (args.out / 'runs.json').write_text(json.dumps(dict(binarySha256=binary_sha,cpus=cpus,runs=results),indent=2)+'\n')
