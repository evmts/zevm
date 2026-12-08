"""Render the measured mainnet CPU breakdown from the compact, verified figure input."""

import argparse
import hashlib
import json
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D
from matplotlib.patches import Patch

HERE = Path(__file__).resolve().parent
TITLE = "RocksDB background workers used half of Nethermind’s CPU"
INK, MUTED, GRID = "#172b40", "#526878", "#d9e2e8"
RUN_COLORS = ["#116697", "#ae4d2c"]
LEAF_COLORS = ["#176e89", "#77b7be", "#d18a3c", "#d9e0e6"]
RUNS = ["nethermind-trace", "nethermind-engine-stages"]
LABELS = ["Stock diagnostic", "Patched diagnostic"]


def read(path):
    return json.loads(path.read_bytes())


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_inputs(directory):
    path = directory / "nethermind-mainnet-attribution.json"
    report = read(path)
    evidence = {
        "attributionSha256": digest(path),
        "firstMeasured": 26032587,
        "lastMeasured": 26032698,
        "warmupBlocks": 16,
        "vcpus": 6,
        "runs": [],
    }
    for name, label in zip(RUNS, LABELS, strict=True):
        details = report["diagnostics"][name]
        profile_file = directory / details["userCpuProfileFile"]
        stack_file = directory / details["rocksCallerFile"]
        if details["userCpuProfileSha256"] != digest(profile_file) or details[
            "rocksCallerSha256"
        ] != digest(stack_file):
            raise ValueError("profile SHA-256 does not match attribution")
        perf, stacks = read(profile_file), read(stack_file)
        if (
            perf["timeNs"] != stacks["timeNs"]
            or perf["samples"] != stacks["totalSamples"]
            or perf["lostSamples"]
        ):
            raise ValueError("perf windows, samples or loss disagree")
        cpu = details["cpuBounds"]
        all_user = perf["observedPeriodNs"]
        rocks = perf["groups"]["native RocksDB library"]["observedPeriodNs"]
        pool = sum(
            rec["observedPeriodNs"]
            for tag, rec in stacks["rocksDbLeafByThread"].items()
            if tag in ("rocksdb:low", "rocksdb:high", "rocksdb:bottom")
        )
        evm = perf["groups"]["managed/Nethermind.Evm"]["observedPeriodNs"]
        if (
            rocks
            != sum(
                g["observedPeriodNs"] for g in stacks["rocksDbLeafByThread"].values()
            )
            or all_user != sum(g["observedPeriodNs"] for g in perf["groups"].values())
            or not 0 < pool < rocks < all_user - evm
        ):
            raise ValueError("incomplete or overlapping user CPU partitions")

        def range_pair(field):
            return [cpu[field]["minimumSeconds"], cpu[field]["maximumSeconds"]]

        evidence["runs"].append(
            {
                "label": label,
                "run": name,
                "measuredBlocks": cpu["measuredBlocks"],
                "wallSeconds": cpu["measuredWallSeconds"],
                "verifiedSha256": details["verifiedSha256"],
                "userProfileSha256": digest(profile_file),
                "callerProfileSha256": digest(stack_file),
                "linuxCpuSeconds": {
                    "process": range_pair("processCpu"),
                    "rocksdbLowWorkers": details["rocksWorkerCpu"]["rocksdb:low"][
                        "cpuSecondsBounds"
                    ],
                    "rocksdbLowWorkersCount": details["rocksWorkerCpu"]["rocksdb:low"][
                        "workers"
                    ],
                    "clrTieredJitWorker": range_pair("dedicatedClrTieredJitThreadCpu"),
                },
                "measuredUserPeriodNs": all_user,
                "measuredUserSamples": perf["samples"],
                "userPeriodNs": {
                    "rocksDbLibraryOnPool": pool,
                    "rocksDbLibraryElsewhere": rocks - pool,
                    "managedNethermindEvm": evm,
                    "otherUserCode": all_user - rocks - evm,
                },
            }
        )
    if any(
        r["measuredBlocks"] != evidence["lastMeasured"] - evidence["firstMeasured"] + 1
        for r in evidence["runs"]
    ):
        raise ValueError("unexpected measured range")
    return evidence


def label(fig, x, y, text, size, *, color=INK, weight="normal", align="left"):
    return fig.text(
        x, y, text, fontsize=size, color=color, weight=weight, ha=align, va="top"
    )


def draw(evidence, output):
    plt.rcParams.update(
        {
            "font.family": "DejaVu Sans",
            "pdf.fonttype": 42,
            "font.size": 10,
            "text.color": INK,
            "axes.labelcolor": MUTED,
            "xtick.color": MUTED,
            "ytick.color": INK,
        }
    )
    runs = evidence["runs"]
    fig = plt.figure(figsize=(13.2, 8.1), facecolor="white")
    label(fig, 0.07, 0.955, TITLE, 22, weight="bold")
    subtitle = f"Ethereum mainnet blocks {evidence['firstMeasured']:,}–{evidence['lastMeasured']:,}  •  {runs[0]['measuredBlocks']} measured after {evidence['warmupBlocks']} warmup  •  {evidence['vcpus']} vCPUs"
    label(fig, 0.07, 0.894, subtitle, 12, color=MUTED)
    label(fig, 0.07, 0.814, "CPU time by thread", 15, weight="bold")
    label(
        fig,
        0.07,
        0.777,
        "Linux user and kernel time across the same 18.74 seconds of replay in each run.",
        10.7,
        color=MUTED,
    )
    ax = fig.add_axes([0.268, 0.515, 0.389, 0.19])
    ax.set_xlim(0, 120)
    ax.set_ylim(-0.5, 2.5)
    ax.set_yticks(
        [2, 1, 0],
        ["Whole process", "Six RocksDB low-priority workers", "CLR tiered JIT worker"],
    )
    ax.set_xticks(range(0, 121, 30))
    ax.set_xlabel("CPU-seconds", labelpad=5)
    ax.grid(axis="x", color=GRID, linewidth=0.7)
    ax.set_axisbelow(True)
    ax.tick_params(axis="both", length=0, pad=6)
    for side in ("left", "top", "right"):
        ax.spines[side].set_visible(False)
    ax.spines["bottom"].set_color(GRID)
    for run_id, run in enumerate(runs):
        yoff = 0.11 if run_id == 0 else -0.11
        col = RUN_COLORS[run_id]
        marker = ["o", "D"][run_id]
        for y, k in zip(
            [2, 1, 0],
            ["process", "rocksdbLowWorkers", "clrTieredJitWorker"],
            strict=True,
        ):
            low, high = run["linuxCpuSeconds"][k]
            mid = (low + high) / 2
            ax.errorbar(
                mid,
                y + yoff,
                xerr=(high - low) / 2,
                color=col,
                fmt=marker,
                markersize=5,
                elinewidth=2,
                capsize=3,
                markeredgecolor="white",
                markeredgewidth=0.5,
            )
    for x, run, col in zip([0.72, 0.865], runs, RUN_COLORS, strict=True):
        label(fig, x, 0.755, run["label"], 10, color=col, weight="bold", align="center")
        for y, k in zip(
            [2, 1, 0],
            ["process", "rocksdbLowWorkers", "clrTieredJitWorker"],
            strict=True,
        ):
            lo, hi = run["linuxCpuSeconds"][k]
            fig.text(
                x,
                0.515 + 0.19 * (y + 0.5) / 3,
                f"{lo:.2f}–{hi:.2f} s",
                ha="center",
                va="center",
                size=11,
            )
    label(fig, 0.07, 0.430, "Where user-mode CPU was sampled", 15, weight="bold")
    label(
        fig,
        0.07,
        0.393,
        "Each bar divides 100% of that run’s sampled user-mode CPU periods by the code executing at the sample.",
        10.7,
        color=MUTED,
    )
    bx = fig.add_axes([0.230, 0.202, 0.68, 0.135])
    bx.set_xlim(0, 100)
    bx.set_ylim(-0.5, 1.5)
    bx.set_yticks([1, 0], LABELS)
    bx.tick_params(axis="both", length=0, pad=9)
    bx.set_xticks([])
    [sp.set_visible(False) for sp in bx.spines.values()]
    for i, run in enumerate(runs):
        base = 0
        values = run["userPeriodNs"]
        total = run["measuredUserPeriodNs"]
        for key, color, txt in zip(
            (
                "rocksDbLibraryOnPool",
                "rocksDbLibraryElsewhere",
                "managedNethermindEvm",
                "otherUserCode",
            ),
            LEAF_COLORS,
            ["white", INK, INK, INK],
            strict=True,
        ):
            frac = 100 * values[key] / total
            bx.barh(
                1 - i,
                frac,
                left=base,
                height=0.56,
                color=color,
                edgecolor="white",
                linewidth=1.3,
            )
            bx.text(
                base + frac / 2,
                1 - i,
                f"{frac:.1f}%",
                fontsize=9.5,
                ha="center",
                va="center",
                color=txt,
                weight="bold",
            )
            base += frac
    labels = [
        "RocksDB on its background pool",
        "RocksDB on other threads",
        "Managed Nethermind.Evm",
        "Other user code",
    ]
    fig.legend(
        [Patch(facecolor=c) for c in LEAF_COLORS],
        labels,
        loc="center",
        bbox_to_anchor=(0.505, 0.176),
        ncol=4,
        frameon=False,
        handlelength=1,
        handletextpad=0.45,
        columnspacing=1.55,
        fontsize=9.35,
    )
    fig.add_artist(
        Line2D(
            [0.07, 0.93], [0.138, 0.138], transform=fig.transFigure, color=GRID, lw=0.9
        )
    )
    label(
        fig,
        0.07,
        0.117,
        "Thread totals include time in libraries and in the kernel. Linux ranges bracket the measured interval with scheduler snapshots.",
        9.5,
        color=MUTED,
    )
    a, b = runs
    label(
        fig,
        0.07,
        0.086,
        f"User-mode profiles contain {a['measuredUserSamples']:,} and {b['measuredUserSamples']:,} samples at 499 Hz. CLR JIT worker time is a separate thread measurement.",
        9.5,
        color=MUTED,
    )
    fig.savefig(output.with_suffix(".png"), dpi=160, facecolor="white")
    fig.savefig(
        output.with_suffix(".pdf"),
        facecolor="white",
        metadata={"Title": TITLE, "Creator": "Matplotlib"},
    )
    plt.close(fig)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--input", type=Path, default=HERE / "nethermind-mainnet-cpu-figure.json"
    )
    parser.add_argument(
        "--evidence",
        type=Path,
        help="Refresh the compact input from the two full attribution dossiers",
    )
    parser.add_argument("--output", type=Path, default=HERE / "nethermind-mainnet-cpu")
    args = parser.parse_args()
    if args.evidence:
        args.input.write_text(json.dumps(build_inputs(args.evidence), indent=2) + "\n")
    draw(read(args.input), args.output)
