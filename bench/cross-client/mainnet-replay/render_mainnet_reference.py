"""Plot verified, uninstrumented mainnet replay samples by canonical block and trial."""

import argparse
import json
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from matplotlib import ticker


INK, MUTED, GRID = "#172b40", "#465d70", "#dce4eb"
COLORS = ["#116697", "#b44c26", "#558361"]
MARKERS = ["o", "s", "^"]


def style(ax, ygrid=True):
    for spine in ("top", "right", "left"):
        ax.spines[spine].set_visible(False)
    ax.spines["bottom"].set_color(GRID)
    ax.tick_params(length=0, colors=MUTED, labelsize=10.5, pad=6)
    if ygrid:
        ax.set_axisbelow(True)
        ax.grid(axis="y", color=GRID, linewidth=0.7)


def draw(data, dest, label, latency_max_ms=None):
    plt.rcParams.update(
        {
            "font.family": "DejaVu Sans",
            "font.size": 11,
            "text.color": INK,
            "axes.labelcolor": MUTED,
            "axes.titlecolor": INK,
            "pdf.fonttype": 42,
            "savefig.facecolor": "white",
        }
    )
    fig = plt.figure(figsize=(13.4, 9.2), layout=None)
    fig.text(0.075, 0.962, f"{label} on Ethereum mainnet blocks", fontsize=24, weight="bold", va="top")
    fig.text(
        0.075,
        0.912,
        f"Three stock replays  ·  {data['warmupBlocks']} warmup blocks  ·  {len(data['blocks'])} measured blocks  ·  {sum(b['gas'] for b in data['blocks']) / 1e9:.3f} billion gas measured",
        fontsize=12.5,
        color=MUTED,
    )
    gs = fig.add_gridspec(
        3,
        2,
        left=0.075,
        right=0.977,
        top=0.83,
        bottom=0.12,
        width_ratios=[1, 1.02],
        height_ratios=[2.1, 0.83, 1.32],
        wspace=0.27,
        hspace=0.61,
    )
    lat = fig.add_subplot(gs[0, :])
    gas = fig.add_subplot(gs[1, :], sharex=lat)
    tail = fig.add_subplot(gs[2, 0])
    table = fig.add_subplot(gs[2, 1])
    height = np.asarray([b["height"] for b in data["blocks"]])
    vals = np.asarray([run["measuredMs"] for run in data["runs"]])[:, :, 0]
    med = np.median(vals, axis=0)
    ranked = np.argsort(-med, kind="stable")[:5]
    slow = ranked[0]
    lat.fill_between(
        height,
        vals.min(axis=0),
        vals.max(axis=0),
        color="#cfdae2",
        alpha=0.6,
        label="Range across runs",
        linewidth=0,
    )
    lat.plot(height, med, lw=1.65, color=INK, label="Median by block", zorder=4)
    for t, (color, m) in enumerate(zip(COLORS, MARKERS)):
        lat.scatter(
            height,
            vals[t],
            s=11,
            marker=m,
            color=color,
            alpha=0.75,
            linewidths=0,
            zorder=3,
            label=f"Run {t + 1}",
        )
    lat.legend(
        loc="lower right",
        bbox_to_anchor=(1, 1.037),
        ncol=5,
        frameon=False,
        handlelength=1.35,
        columnspacing=1.15,
        fontsize=9.5,
        borderaxespad=0,
    )
    lat.set_title("Replay iteration per block", loc="left", fontsize=15, weight="bold", pad=9)
    lat.set_ylabel("Milliseconds")
    if latency_max_ms is not None and (
        not np.isfinite(latency_max_ms) or latency_max_ms < np.max(vals)
    ):
        raise ValueError("shared latency limit clips observed data")
    lat.set_ylim(bottom=0, top=latency_max_ms if latency_max_ms is not None else np.max(vals) * 1.11)
    lat.set_xlim(height[0] - 0.9, height[-1] + 0.9)
    lat.tick_params(labelbottom=False)
    style(lat)
    lat.annotate(
        f"{height[slow]:,}",
        xy=(height[slow], vals[:, slow].max()),
        xytext=(7, 6),
        textcoords="offset points",
        fontsize=9,
        weight="bold",
    )
    gas.bar(height, [b["gas"] / 1e6 for b in data["blocks"]], width=0.77, color="#52888b", linewidth=0)
    gas.set_title("Gas used by the same blocks", loc="left", fontsize=14, weight="bold", pad=5)
    gas.set_ylabel("Million gas")
    gas.yaxis.set_major_locator(ticker.MaxNLocator(3, integer=True))
    ticks = [height[0], *range(((height[0] // 20) + 1) * 20, height[-1], 20), height[-1]]
    if len(ticks) > 2 and ticks[-1] - ticks[-2] < 9:
        ticks.pop(-2)
    gas.set_xticks(ticks, labels=[f"{h:,}" for h in ticks])
    gas.get_xticklabels()[-1].set_ha("right")
    gas.set_xlabel("Ethereum block height", fontsize=10, labelpad=2)
    style(gas)
    tail.set_title(
        "Slowest blocks by median iteration", loc="left", fontsize=13.5, weight="bold", pad=9
    )
    for j, k in enumerate(ranked):
        tail.hlines(j, vals[:, k].min(), vals[:, k].max(), linewidth=1.5, color="#b8c7d4", zorder=1)
        for t, (color, m) in enumerate(zip(COLORS, MARKERS)):
            tail.plot(
                vals[t, k],
                j + (t - 1) * 0.12,
                marker=m,
                markersize=5,
                color=color,
                linestyle="none",
                zorder=2,
            )
    tail.set_yticks(range(len(ranked)), labels=[f"{height[k]:,}" for k in ranked])
    tail.set_ylim(len(ranked) - 0.5, -0.5)
    tail.set_xlabel("Iteration latency (ms)", fontsize=10)
    style(tail, False)
    tail.set_axisbelow(True)
    tail.grid(axis="x", color=GRID, linewidth=0.7)
    table.set_axis_off()
    table.set_title("Variation across complete runs", loc="left", fontsize=13.5, weight="bold", pad=9)
    cols = [(0.00, "Run"), (0.35, "P50 (ms)"), (0.66, "P99 (ms)"), (1.0, "MGas/s")]
    for pos, title in cols:
        table.text(
            pos,
            0.84,
            title,
            transform=table.transAxes,
            ha="left" if pos == 0 else "right",
            weight="bold",
            color=MUTED,
            fontsize=10,
        )
    for t, run in enumerate(data["runs"]):
        met = run["metrics"]
        y = 0.61 - t * 0.235
        table.plot(
            0.02,
            y + 0.017,
            marker=MARKERS[t],
            color=COLORS[t],
            transform=table.transAxes,
            clip_on=False,
            markersize=6,
        )
        table.text(0.06, y, str(t + 1), transform=table.transAxes, fontsize=11)
        for (pos, _), v in zip(
            cols[1:],
            [met["iteration"]["p50Ms"], met["iteration"]["p99Ms"], met["iterationMGasPerSecond"]],
        ):
            table.text(pos, y, f"{v:.1f}", transform=table.transAxes, ha="right", fontsize=11)
    table.plot([0, 1], [0.755, 0.755], transform=table.transAxes, color=GRID, linewidth=1)
    fig.text(
        0.075,
        0.046,
        "Iteration covers payload import, forkchoice and replay-driver overhead. Throughput divides measured gas by summed iteration time.",
        color=MUTED,
        fontsize=10,
    )
    for ext in ("png", "pdf"):
        fig.savefig(
            dest.with_suffix("." + ext), dpi=175, metadata={"Creator": "Verified EXPB reference replay"}
        )
    plt.close(fig)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("input", type=Path, help="verified compact block and timing data")
    cli.add_argument("output", type=Path, help="output stem for PNG and vector PDF")
    cli.add_argument("--label", default="Nethermind", help="client name displayed in the title")
    cli.add_argument("--latency-max-ms", type=float, help="shared latency axis across clients")
    args = cli.parse_args()
    draw(json.loads(args.input.read_text()), args.output, args.label, args.latency_max_ms)
