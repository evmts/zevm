"""Plot hash-matched block timings, gas and client throughput from the verified EXPB series."""
import argparse
import json
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.ticker import FuncFormatter, MaxNLocator
from render_mainnet_reference import INK, MUTED, style

CLIENTS = ("nethermind", "zevm")
NAMES = ("Nethermind", "ZEVM")
COLORS = ("#12758b", "#a54a32")
PHASES = ("iteration", "newPayload", "forkchoiceUpdated", "driverRemainder")


def draw(data, path):
    plt.rcParams.update(
        {
            "font.family": "DejaVu Sans",
            "font.size": 10,
            "text.color": INK,
            "axes.labelcolor": MUTED,
            "pdf.fonttype": 42,
            "savefig.facecolor": "white",
        }
    )
    fig = plt.figure(figsize=(13.6, 8.7), layout=None)
    heights = np.array([b["height"] for b in data["blocks"]])
    values = {c: np.array([b[c + "Ms"] for b in data["blocks"]]) for c in CLIENTS}
    fig.text(
        0.08, 0.963, "Ethereum mainnet replay", weight="bold", fontsize=25, va="top"
    )
    fig.text(
        0.08,
        0.906,
        "Three stock trials per client   ·   6 vCPUs and 48 GiB each   ·   16 warmup blocks, then 112 measured",
        color=MUTED,
        fontsize=12,
    )
    grids = fig.add_gridspec(
        2,
        2,
        left=0.08,
        right=0.97,
        top=0.82,
        bottom=0.14,
        hspace=0.53,
        wspace=0.31,
        height_ratios=[1.3, 1],
    )
    lat = fig.add_subplot(grids[0, :])
    thr = fig.add_subplot(grids[1, 0])
    phase = fig.add_subplot(grids[1, 1])
    for c, name, col in zip(CLIENTS, NAMES, COLORS):
        v = values[c][:, :, 0]
        lat.fill_between(
            heights, v.min(axis=1), v.max(axis=1), color=col, alpha=0.15, lw=0
        )
        lat.plot(heights, np.median(v, axis=1), color=col, lw=1.5, label=name)
    lat.set_title(
        "Latency of each measured block", loc="left", weight="bold", fontsize=14, pad=12
    )
    lat.set_ylabel("Iteration (ms)")
    lat.set_xlabel("Ethereum block height")
    lat.xaxis.set_major_locator(MaxNLocator(7, integer=True))
    lat.xaxis.set_major_formatter(FuncFormatter(lambda v, _: f"{int(v):,}"))
    lat.set_xlim(heights[0], heights[-1])
    lat.legend(frameon=False, ncol=2, loc="upper right")
    style(lat)
    for y, (c, name, col) in enumerate(zip(CLIENTS, NAMES, COLORS)):
        t = data["summary"][c]["throughputMGasPerSec"]
        med = np.median(t)
        thr.barh(y, med, height=0.45, color=col, alpha=0.8)
        thr.scatter(
            t, [y - 0.1, y, y + 0.1], s=28, c="white", edgecolors=INK, lw=0.8, zorder=4
        )
        thr.text(
            max(t)
            + max(max(data["summary"][c]["throughputMGasPerSec"]) for c in CLIENTS)
            * 0.035,
            y,
            f"{med:.1f}",
            va="center",
            weight="bold",
            color=col,
        )
    thr.set_yticks([0, 1], NAMES)
    thr.set_ylim(1.6, -0.6)
    thr.set_xlim(
        0, max(max(data["summary"][c]["throughputMGasPerSec"]) for c in CLIENTS) * 1.25
    )
    thr.set_title(
        "Median throughput and individual trials",
        loc="left",
        weight="bold",
        fontsize=13,
        pad=12,
    )
    thr.set_xlabel("Million gas / second")
    style(thr, False)
    # The displayed phase partition uses actual totals from each client's median-throughput trial.
    cols = ["#264864", "#5388a1", "#d39a58"]
    labels = ["newPayload", "Forkchoice", "Driver remainder"]
    for y, c in enumerate(CLIENTS):
        trial = int(np.argsort(data["summary"][c]["throughputMGasPerSec"])[1])
        times = data["summary"][c]["phaseTotalsSeconds"][trial]
        start = 0
        for value, col, label in zip(times[1:], cols, labels):
            phase.barh(
                y,
                value,
                left=start,
                color=col,
                height=0.45,
                label=label if y == 0 else None,
            )
            start += value
        phase.text(start, y, f"  {start:.2f} s", va="center", weight="bold")
    phase.set_yticks([0, 1], NAMES)
    phase.set_ylim(1.6, -0.6)
    phase.set_xlim(
        0,
        max(
            max(v[0] for v in data["summary"][c]["phaseTotalsSeconds"]) for c in CLIENTS
        )
        * 1.27,
    )
    phase.set_title(
        "Elapsed time in the median-throughput trial",
        loc="left",
        weight="bold",
        fontsize=13,
        pad=12,
    )
    phase.set_xlabel("Sum across 112 blocks (seconds)")
    style(phase, False)
    phase.legend(
        loc="upper center",
        bbox_to_anchor=(0.45, -0.30),
        ncol=3,
        fontsize=9,
        frameon=False,
    )
    fig.text(
        0.08,
        0.027,
        "Lines show per-block medians; shading spans all three trials. Iteration includes both Engine RPCs and replay-driver overhead.",
        fontsize=10,
        color=MUTED,
    )
    for suffix in (".png", ".pdf"):
        fig.savefig(path.with_suffix(suffix), dpi=180)
    plt.close(fig)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("input", type=Path, help="verified paired per-block JSON")
    cli.add_argument("output", type=Path, help="output stem for PNG and PDF")
    args = cli.parse_args()
    draw(json.loads(args.input.read_text()), args.output)
