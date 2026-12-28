"""Summarize paired --metal runs, excluding the two warmup pairs."""
import csv
import statistics
import sys
from collections import defaultdict


def summarize(stream):
    groups = defaultdict(list)
    for row in csv.DictReader(stream):
        key = row["backend"], row["workload"], int(row["transactions"])
        trial = int(row["trial"])
        cpu, metal = int(row["cpu_ns"]), int(row["metal_ns"])
        expected = "metal" if trial % 2 else "cpu"
        if (trial != len(groups[key]) or row["first"] != expected or
                int(row["executed"]) != key[2] or int(row["fallbacks"]) or
                min(cpu, metal, int(row["gas"])) <= 0):
            raise ValueError(f"invalid comparison for {key} at trial {trial}")
        groups[key].append((cpu / 1e6, metal / 1e6))
    if len(groups) != 12 or any(len(rows) != 12 for rows in groups.values()):
        raise ValueError("expected twelve workloads and twelve pairs per workload")

    print("backend workload txs CPU_ms Metal_ms CPU_p95_ms Metal_p95_ms paired_speedup Q1 Q3")
    for key, rows in groups.items():
        cpu, metal = zip(*rows[2:])
        ratios = [c / m for c, m in rows[2:]]
        q1, median, q3 = statistics.quantiles(ratios, n=4, method="inclusive")
        # Nearest-rank p95 for ten samples is the maximum.
        values = statistics.median(cpu), statistics.median(metal), max(cpu), max(metal), median, q1, q3
        print(*key, *(f"{value:.2f}" for value in values))


if __name__ == "__main__":
    summarize(sys.stdin)
