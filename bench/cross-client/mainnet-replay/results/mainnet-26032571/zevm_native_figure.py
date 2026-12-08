"""Plot measured CPU periods and disjoint stage wall/CPU clocks from the verified ZEVM trace."""

from pathlib import Path
import argparse
import hashlib
import json
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.ticker import MaxNLocator


def stage_label(s):
    names = {
        "ordered_transactions": "Ordered transactions",
        "compute_state_root": "Compute state root",
        "np_parent_state": "Open parent state",
        "join_planner_senders": "Join sender recovery",
        "post_execution": "Post-execution",
        "capture_indexes": "Capture indexes",
        "finish_receipts": "Finish receipts",
        "prepare_transactions": "Prepare transactions",
        "np_stage_block": "Stage block",
        "drain_helpers": "Join workers",
        "fc_persist_policy": "Apply persistence policy",
        "fc_apply_head": "Apply canonical head",
        "fc_write_durable_pointers": "Write canonical pointers",
        "validate_commitments": "Check commitments",
        "np_preflight": "Payload preflight",
    }
    return names.get(s, s.replace("_", " ").capitalize())


def make_data(folder):
    path = folder / "zevm-mainnet-native.json"
    d = json.loads(path.read_bytes())
    by = d["roleCategories"]
    cats = {}
    for k, v in d["categories"].items():
        caller = by.get("Calling thread", {}).get(k, {}).get("periodNs", 0)
        out = sum(
            by.get(n, {}).get(k, {}).get("periodNs", 0)
            for n in (
                "Outside instrumented Engine stages",
                "Between measured iterations",
            )
        )
        other = v["periodNs"] - caller - out
        if other < 0:
            raise ValueError("overlapping sample categories")
        cats[k] = dict(
            totalNs=v["periodNs"],
            callerNs=caller,
            otherThreadNs=other,
            outsideStageNs=out,
            samples=v["samples"],
        )
    return dict(
        artifactSha256=hashlib.sha256(path.read_bytes()).hexdigest(),
        blocks=d["measurement"]["measuredBlocks"],
        vCPUs=6,
        first=26032587,
        last=26032698,
        sourcePerfSha256=d["sourceDigest"]["sourcePerfSha256"],
        executableSha256=d["sourceExecutable"],
        periodNs=sum(v["periodNs"] for v in d["categories"].values()),
        categories=cats,
        stages={
            k: {f: v[f] for f in ("wallNs", "callerCpuNs")}
            for k, v in d["stages"].items()
            if k not in ("np_materialize", "fc_finalize")
        },
    )


def render(folder, rebuild=False):
    compact = folder / "zevm-mainnet-native-figure.json"
    if rebuild:
        compact.write_text(json.dumps(make_data(folder), indent=2) + "\n")
    d = json.loads(compact.read_bytes())
    b = d["blocks"]
    total = d["periodNs"]
    if (
        b != 112
        or total != sum(v["totalNs"] for v in d["categories"].values())
        or total <= 0
    ):
        raise ValueError("unexpected figure data")
    stages = sorted(d["stages"].items(), key=lambda x: -x[1]["wallNs"])[:6]
    cats = sorted(d["categories"].items(), key=lambda x: -x[1]["totalNs"])[:7]
    fig, axs = plt.subplots(
        1, 2, figsize=(12.2, 5.6), gridspec_kw={"width_ratios": [1, 1]}
    )
    fig.subplots_adjust(top=0.78, bottom=0.23, left=0.19, right=0.973, wspace=0.72)
    fig.suptitle(
        "Where ZEVM spent CPU and wall time on Ethereum mainnet",
        x=0.04,
        y=0.96,
        ha="left",
        fontsize=18,
        fontweight="bold",
        color="#152d40",
    )
    fig.text(
        0.04,
        0.87,
        f"Blocks 26,032,587–26,032,698  ·  {b} measured blocks  ·  6 vCPUs  ·  instrumented replay",
        fontsize=10.3,
        color="#426073",
    )
    a, c = axs
    for ax in axs:
        ax.grid(axis="x", alpha=0.20, zorder=0)
        ax.set_axisbelow(True)
        ax.spines[["top", "right", "left"]].set_visible(False)
        ax.tick_params(axis="y", length=0, labelsize=9)
        ax.xaxis.set_major_locator(MaxNLocator(5))
    ys = np.arange(len(cats))
    left = np.zeros(len(cats))
    for field, color, label in (
        ("callerNs", "#188273", "Engine caller"),
        ("otherThreadNs", "#2d7091", "Other threads during a stage"),
        ("outsideStageNs", "#cdd6dc", "Between stages"),
    ):
        width = np.array([100 * v[field] / total for _, v in cats])
        a.barh(ys, width, left=left, color=color, height=0.62, label=label)
        left += width
    a.legend(loc="lower right", fontsize=8, frameon=False)
    a.set_yticks(ys, [k for k, _ in cats])
    a.invert_yaxis()
    a.set_xlabel("Share of all sampled user CPU (%)", fontsize=9.5)
    a.set_title("Native CPU stacks", loc="left", fontweight="bold", fontsize=12)
    ys = np.arange(len(stages))
    wall = [v["wallNs"] / 1e9 for _, v in stages]
    cpu = [v["callerCpuNs"] / 1e9 for _, v in stages]
    c.barh(ys, wall, color="#d1dce2", label="Remaining elapsed time", height=0.62)
    c.barh(ys, cpu, color="#188273", label="Calling-thread CPU", height=0.62)
    c.set_yticks(ys, [stage_label(k) for k, _ in stages])
    c.invert_yaxis()
    c.set_xlabel("Stage seconds across measured blocks", fontsize=9.5)
    c.set_title("Engine request stages", loc="left", fontweight="bold", fontsize=12)
    handles, labels = c.get_legend_handles_labels()
    c.legend(handles[::-1], labels[::-1], frameon=False, loc="lower right", fontsize=8)
    fig.text(
        0.04,
        0.075,
        "CPU bars use the recorded user-mode sample periods across all threads. Stage clocks include worker joins, scheduling and I/O waits.",
        fontsize=9.3,
        color="#426073",
    )
    fig.text(
        0.04,
        0.035,
        "The six longest disjoint stages are shown. Their calling-thread CPU includes user and kernel time.",
        fontsize=9.3,
        color="#426073",
    )
    for ext in ["png", "pdf"]:
        fig.savefig(folder / ("zevm-mainnet-native." + ext), dpi=180, facecolor="white")
    plt.close(fig)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument(
        "--build-data",
        action="store_true",
        help="recreate the compact figure JSON from the attribution JSON",
    )
    cli.add_argument("--folder", type=Path, default=Path(__file__).resolve().parent)
    args = cli.parse_args()
    render(args.folder, args.build_data)
