"""Render measured WETH replay latency and process CPU from the qualified trial receipts."""
import json
from pathlib import Path
from statistics import median

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

HERE = Path(__file__).resolve().parent
REPLAY = HERE.parents[2] / "docs/public/diagrams/replay"
POLICIES = [
    ("off", "JIT off", "#4b6478"),
    ("ordered", "Conservative · canonical EVM only", "#137a61"),
    ("con", "Conservative · all EVMs", "#4668a5"),
    ("aggr", "Aggressive · all EVMs", "#87548b"),
]


def render():
    data = json.loads((HERE / "weth-qualification.json").read_bytes())
    groups = {}
    for build in data["byClientExecutableSha256"].values():
        trials = build["trials"]
        policy, = {trial["trial"].split("-")[0] for trial in trials}
        groups[policy] = trials
    fig, axes = plt.subplots(1, 2, figsize=(10.5, 3.65), sharey=True)
    fig.subplots_adjust(left=0.28, right=0.97, top=0.72, bottom=0.23, wspace=0.22)
    fig.suptitle("What changes when only the canonical EVM compiles WETH?", x=0.015,
                 y=0.98, ha="left", fontsize=16, fontweight="bold")
    fig.text(0.015, 0.86, "1,536 transactions across 32 synthetic blocks  ·  six client CPUs  ·  3–4 trials per policy",
             fontsize=10, color="#455663")
    for ax, (key, title, factor) in zip(axes, [
        ("newPayloadMs", "Total newPayload time · 28 measured blocks", 1),
        ("processCpuSecondsIncludingWarmup", "Process CPU time · all 32 blocks", 1000),
    ], strict=True):
        for y, (policy, _, color) in enumerate(POLICIES):
            samples = [r[key] * factor for r in groups[policy]]
            mid = median(samples)
            ax.hlines(y, min(samples), max(samples), color=color, linewidth=2.4)
            ax.scatter(samples, [y]*len(samples), color=color, alpha=0.6, s=18)
            ax.scatter([mid], [y], color=color, marker="D", s=44, zorder=3)
            ax.text(max(samples) + (max(samples)*0.055), y, f"{mid:.0f} ms",
                    va="center", fontsize=9, color="#203744")
        ax.set_xlim(left=0, right=max(r[key]*factor for rows in groups.values() for r in rows)*1.38)
        ax.set_title(title, fontsize=9.5, loc="left", fontweight="bold")
        ax.set_xlabel("Milliseconds", fontsize=9)
        ax.grid(axis="x", alpha=0.2)
        ax.set_axisbelow(True)
        ax.spines[["top", "right", "left"]].set_visible(False)
        ax.tick_params(axis="both", length=0, labelsize=9)
        ax.set_ylim(len(POLICIES)-0.5, -0.5)
    axes[0].set_yticks(range(len(POLICIES)), labels=[p[1] for p in POLICIES])
    fig.text(0.015, 0.035, "Dots show individual trials. Diamonds and labels show medians. Process CPU includes execution, compilation and storage.",
             color="#455663", fontsize=9)
    fig.savefig(REPLAY / "jit-weth-worker-policy.png", dpi=155)
    plt.close(fig)


if __name__ == "__main__":
    render()
