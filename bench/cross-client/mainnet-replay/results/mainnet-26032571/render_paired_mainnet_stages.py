"""Render the paired mainnet diagnostic chart from its compact verified JSON."""

import argparse
import json
import re
from pathlib import Path

import matplotlib

matplotlib.use("Agg")

INK, MUTED, GRID = "#172b40", "#465d70", "#dce4eb"


def style(ax, ygrid=True):
    for spine in ("top", "right", "left"):
        ax.spines[spine].set_visible(False)
    ax.spines["bottom"].set_color(GRID)
    ax.tick_params(length=0, colors=MUTED, labelsize=10.5, pad=6)
    if ygrid:
        ax.set_axisbelow(True)
        ax.grid(axis="y", color=GRID, linewidth=0.7)


def plot(by, dest):
    import matplotlib.pyplot as plt

    fig = plt.figure(figsize=(13.4, 6.5))
    fig.text(
        0.10,
        0.95,
        "Where ZEVM spent time during mainnet import",
        fontsize=23,
        weight="bold",
        color=INK,
    )
    fig.text(
        0.10,
        0.889,
        "One source-instrumented replay   ·   112 measured mainnet blocks   ·   calling-thread wall intervals",
        fontsize=12,
        color=MUTED,
    )
    grid = fig.add_gridspec(
        1,
        2,
        left=0.145,
        right=0.965,
        bottom=0.29,
        top=0.72,
        wspace=0.43,
        width_ratios=[1, 1.20],
    )
    phases = fig.add_subplot(grid[0])
    stalls = fig.add_subplot(grid[1])
    names = ["ordered_transactions", "compute_state_root", "np_stage_block"]
    measured = by["zevmDisjointStages"]
    wall = [measured[n]["wallNs"] / 1e9 for n in names]
    cpu = [measured[n]["callingThreadCpuNs"] / 1e9 for n in names]
    labels = ["Ordered\ntransactions", "Compute\nstate root", "Stage block"]
    phases.barh(
        [0, 1, 2], wall, height=0.51, color="#c2d3da", label="Other elapsed time"
    )
    phases.barh(
        [0, 1, 2], cpu, height=0.51, color="#23667a", label="Calling-thread CPU"
    )
    for i, x in enumerate(wall):
        phases.text(x + 0.28, i, f"{x:.2f} s", va="center", color=INK, fontsize=11)
    phases.set_yticks([0, 1, 2], labels)
    phases.set_ylim(2.65, -0.65)
    phases.set_xlim(0, max(wall) * 1.24)
    phases.set_xlabel("Elapsed seconds across 112 blocks", labelpad=7)
    phases.set_title(
        "Three largest Engine stages", loc="left", fontsize=14, pad=12, weight="bold"
    )
    style(phases, False)
    h, l = phases.get_legend_handles_labels()
    phases.legend(
        h[::-1],
        l[::-1],
        ncol=2,
        loc="upper center",
        bbox_to_anchor=(0.45, -0.24),
        frameon=False,
        fontsize=9,
    )
    maint = by["fullyEnclosedMaintenance"]
    keys = ["flush_columns_ns", "l0_backpressure_ns", "other"]
    cols = ["#276a80", "#a84e32", "#d7c6ad"]
    for i, e in enumerate(maint):
        ns = e["componentsNs"]
        start = 0
        parts = [
            ns[keys[0]] / 1e6,
            ns[keys[1]] / 1e6,
            (e["wallNs"] - ns[keys[0]] - ns[keys[1]]) / 1e6,
        ]
        for value, col, label in zip(
            parts, cols, ["Flush columns", "L0 backpressure", "Other"]
        ):
            stalls.barh(
                i,
                value,
                left=start,
                color=col,
                height=0.51,
                label=label if i == 0 else None,
            )
            if value > 200:
                stalls.text(
                    start + value / 2,
                    i,
                    f"{value:,.0f}",
                    ha="center",
                    va="center",
                    fontsize=10,
                    color="white",
                    weight="bold",
                )
            start += value
    stalls.set_yticks(range(len(maint)), [f"#{e['height']:,}" for e in maint])
    stalls.set_ylim(len(maint) - 0.35, -0.65)
    stalls.set_xlim(0, 1600)
    stalls.set_xlabel("Same-thread maintenance (ms per block)", labelpad=7)
    stalls.set_title(
        "Inside the three longest storage stalls",
        loc="left",
        fontsize=14,
        pad=12,
        weight="bold",
    )
    style(stalls, False)
    stalls.legend(
        ncol=3,
        loc="upper center",
        bbox_to_anchor=(0.43, -0.24),
        frameon=False,
        fontsize=9,
    )
    fig.text(
        0.10,
        0.08,
        "Other elapsed time includes intervals when the Engine thread was off CPU; worker CPU can overlap these stages.",
        color=MUTED,
        fontsize=10,
    )
    fig.text(
        0.10,
        0.045,
        "Each storage stall ran inside stage block. The same three hashes had the largest latency gaps in the uninstrumented comparison.",
        color=MUTED,
        fontsize=10,
    )
    for ext in (".png", ".pdf"):
        fig.savefig(dest.with_suffix(ext), dpi=175)
    plt.close(fig)


def validate(data):
    if (
        data["schema"] != 1
        or data["warmupBlocks"] != 16
        or data["measuredBlocks"] != 112
    ):
        raise ValueError("unexpected diagnostic scope")
    h0, h1 = data["firstMeasured"], data["lastMeasured"]
    if h1 - h0 + 1 != data["measuredBlocks"]:
        raise ValueError("inconsistent height range")
    sources = data["sourceReceipts"]
    if set(sources) != {"zevm-trace", "nethermind-engine-stages"}:
        raise ValueError("missing paired diagnostic source")
    for hashes in sources.values():
        if any(re.fullmatch(r"[0-9a-f]{64}", sha) is None for sha in hashes.values()):
            raise ValueError("invalid source digest")
    for k in ("ordered_transactions", "compute_state_root", "np_stage_block"):
        stage = data["zevmDisjointStages"][k]
        if (
            stage["blocks"] != data["measuredBlocks"]
            or not 0 <= stage["callingThreadCpuNs"] <= stage["wallNs"]
        ):
            raise ValueError("unexpected native stage coverage or time")
    events = data["fullyEnclosedMaintenance"]
    if len(events) != 3 or {e["height"] for e in events} != set(
        data["largestStockGapHeights"]
    ):
        raise ValueError("maintenance events differ from the stock tail heights")
    for e in events:
        parts = e["componentsNs"]
        if (
            not h0 <= e["height"] <= h1
            or re.fullmatch(r"0x[0-9a-f]{64}", e["hash"]) is None
            or e["leaf"] != "np_stage_block"
            or not all(v >= 0 for v in parts.values())
            or sum(parts.values()) > e["wallNs"]
        ):
            raise ValueError("invalid same-thread maintenance interval")


if __name__ == "__main__":
    here = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--data", type=Path, default=here / "paired-mainnet-stages.json"
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=here / "paired-mainnet-stages",
        help="Destination stem for PNG and PDF",
    )
    args = parser.parse_args()
    data = json.loads(args.data.read_bytes())
    validate(data)
    plot(data, args.output)
