"""Render verified ZEVM policy scores and measured-window CPU attribution."""

import argparse
import hashlib
import json
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D
from matplotlib.ticker import MaxNLocator

HERE = Path(__file__).resolve().parent
INK, MUTED, GRID = "#172b40", "#506675", "#d9e2e8"
KEYS = ("zevm", "zevm-jit-conservative", "zevm-jit-aggressive", "zevm-baseline")
COLORS = ["#176e89", "#3f7658", "#b66b37", "#84919a"]


def text(fig, x, y, words, size, *, color=INK, bold=False, align="left"):
    fig.text(
        x,
        y,
        words,
        fontsize=size,
        color=color,
        fontweight="bold" if bold else "normal",
        ha=align,
        va="top",
    )


def ranged(values, places=2):
    lo, hi = values
    if lo > hi:
        raise ValueError("invalid bounds")
    if lo == hi:
        return f"{lo:,.{places}f}"
    return f"{lo:,.{places}f}–{hi:,.{places}f}"


def draw(data, dest):
    profiles = data["diagnostics"]
    prod = profiles["zevm-trace"]
    policies = [
        ("Conservative", profiles["zevm-jit-profile"]),
        ("Aggressive", profiles["zevm-jit-aggressive-profile"]),
    ]
    series = data["series"]
    plt.rcParams.update(
        {
            "font.family": "DejaVu Sans",
            "pdf.fonttype": 42,
            "text.color": INK,
            "xtick.color": MUTED,
            "ytick.color": INK,
            "axes.labelcolor": MUTED,
        }
    )
    fig = plt.figure(figsize=(13.1, 8.7), facecolor="white")
    text(
        fig, 0.06, 0.955, "ZEVM contract JIT policy on Ethereum mainnet", 23, bold=True
    )
    text(
        fig,
        0.06,
        0.894,
        f"Blocks {data['firstMeasured']:,}–{data['lastMeasured']:,}  •  {data['blocks']} measured after {data['warmup']} warmup  •  {len(data['cpuIds'])} vCPUs per run",
        12,
        color=MUTED,
    )
    text(fig, 0.06, 0.817, "Throughput on the same blocks", 15.5, bold=True)
    text(
        fig,
        0.06,
        0.777,
        "Three uninstrumented trials per executable. Each dot is one replay. The vertical mark gives the median.",
        10.8,
        color=MUTED,
    )
    ax = fig.add_axes([0.263, 0.465, 0.40, 0.235])
    ax.set_ylim(-0.5, 3.5)
    ax.set_yticks([3, 2, 1, 0], [series[k]["label"] for k in KEYS])
    ax.set_xlabel("Million gas per second", labelpad=5)
    ax.xaxis.set_major_locator(MaxNLocator(5))
    ax.grid(axis="x", color=GRID, lw=0.75)
    ax.set_axisbelow(True)
    ax.tick_params(length=0, pad=7)
    for side in ("top", "left", "right"):
        ax.spines[side].set_visible(False)
    ax.spines["bottom"].set_color(GRID)
    for col, x, w in [(0.765, "Median", True), (0.895, "vs. reviewed", False)]:
        text(fig, col, 0.734, x, 10.5, color=MUTED, bold=w, align="center")
    for i, (k, c) in enumerate(zip(KEYS, COLORS, strict=True)):
        item = series[k]
        vals = [r["iterationMGasPerSecond"] for r in item["trials"]]
        score = item["medianMGasPerSecond"]
        y = 3 - i
        ax.plot([min(vals), max(vals)], [y, y], lw=1, color=c)
        for off, v in zip([-0.12, 0, 0.12], vals, strict=True):
            ax.scatter(v, y + off, s=34, fc=c, ec="white", lw=0.7, zorder=3)
        ax.vlines(score, y - 0.25, y + 0.25, color=INK, linewidth=1.4, zorder=2)
        pos = 0.465 + 0.235 * (y + 0.5) / 4
        fig.text(
            0.765, pos, f"{score:.2f}", ha="center", va="center", size=11, weight="bold"
        )
        change = (
            "reference"
            if k == "zevm"
            else "original client"
            if k == "zevm-baseline"
            else f"{item['throughputVsReviewedPct']:+.1f}%"
        )
        fig.text(0.895, pos, change, ha="center", va="center", size=10.5, color=MUTED)
    ax.axhline(0.5, color=GRID, ls="--", lw=0.8)
    ax.margins(x=0.1)
    fig.add_artist(
        Line2D(
            [0.06, 0.94], [0.39, 0.39], transform=fig.transFigure, color=GRID, lw=0.9
        )
    )
    text(fig, 0.06, 0.366, "Measured CPU by JIT policy", 15.5, bold=True)
    text(
        fig,
        0.06,
        0.327,
        f"Total process CPU in separate diagnostics was {ranged(policies[0][1]['processCpuSeconds'])} s for conservative and {ranged(policies[1][1]['processCpuSeconds'])} s for aggressive admission.",
        10.7,
        color=MUTED,
    )
    cols = [0.061, 0.365, 0.563, 0.749, 0.891]
    for x, heading in zip(
        cols,
        ["Policy", "Codegen CPU", "Remaining process CPU", "Codegen share", "Calls"],
        strict=True,
    ):
        text(
            fig,
            x,
            0.268,
            heading,
            10,
            color=MUTED,
            bold=True,
            align="left" if x == cols[0] else "center",
        )
    for y, (name, profile) in zip([0.225, 0.172], policies, strict=True):
        compiler = profile["observedCodegenCpuSeconds"]
        remaining = profile["remainingProcessCpuSeconds"]
        share = profile["observedCodegenCpuSharePct"]
        counts = profile["observedCallCounts"]
        nr = str(counts[0]) if counts[0] == counts[1] else f"{counts[0]}–{counts[1]}"
        text(fig, cols[0], y, name, 11.5, bold=True)
        shade = "#9d5427"
        bx = fig.add_axes([0.176, y - 0.008, 0.108, 0.018])
        bx.set_xlim(0, 100)
        bx.set_ylim(0, 1)
        bx.axis("off")
        bx.barh(0.5, 100, left=0, height=1, color="#c4d4dc", lw=0)
        bx.barh(0.5, share[0], left=0, height=1, color=shade, lw=0)
        if share[1] > share[0]:
            bx.barh(
                0.5,
                share[1] - share[0],
                left=share[0],
                height=1,
                color="#dfad86",
                hatch="///",
                ec=shade,
                lw=0.25,
            )
        if compiler[1] < 1:
            cost = ranged([v * 1000 for v in compiler], 2) + " ms"
        else:
            cost = ranged(compiler, 3) + " s"
        for x, v in zip(
            cols[1:],
            [cost, ranged(remaining) + " s", ranged(share, 3) + "%", nr],
            strict=True,
        ):
            text(
                fig,
                x,
                y,
                v,
                11,
                align="center",
                color=shade if x in [cols[1], cols[3]] else INK,
            )
    text(
        fig,
        0.06,
        0.108,
        f"Reviewed production diagnostic CPU was {ranged(prod['processCpuSeconds'])} s. Codegen shares divide observed compiler CPU by total process CPU.",
        9.3,
        color=MUTED,
    )
    text(
        fig,
        0.06,
        0.080,
        "Completed calls can return null or errors. Remaining CPU includes admission, front-end, installation, unfinished compiler calls and other client work.",
        9.3,
        color=MUTED,
    )
    fig.savefig(dest.with_suffix(".png"), dpi=160, facecolor="white")
    fig.savefig(
        dest.with_suffix(".pdf"),
        facecolor="white",
        metadata={"Title": "ZEVM contract JIT policy on Ethereum mainnet"},
    )
    plt.close(fig)


def compact(path):
    source = json.loads(path.read_bytes())
    result = {
        k: source[k]
        for k in (
            "firstMeasured",
            "lastMeasured",
            "blocks",
            "warmup",
            "cpuIds",
            "canonicalBlocksSha256",
        )
    }
    result["attributionSha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
    scores = {}
    for key, item in source["series"].items():
        s = {k: item[k] for k in ("label", "medianMGasPerSecond", "executableSha256")}
        if "throughputVsReviewedPct" in item:
            s["throughputVsReviewedPct"] = item["throughputVsReviewedPct"]
        s["trials"] = [
            {"iterationMGasPerSecond": r["iterationMGasPerSecond"]}
            for r in item["trials"]
        ]
        scores[key] = s
    result["series"] = scores
    fields = (
        "processCpuSeconds",
        "measuredWallSeconds",
        "observedCodegenCpuSeconds",
        "remainingProcessCpuSeconds",
        "observedCodegenCpuSharePct",
        "observedCallCounts",
        "verifiedSha256",
    )
    result["diagnostics"] = {
        name: {k: v[k] for k in fields if k in v}
        for name, v in source["diagnostics"].items()
    }
    return result


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--input", type=Path, default=HERE / "zevm-mainnet-jit-figure.json")
    ap.add_argument("--output", type=Path, default=HERE / "zevm-mainnet-jit-cpu")
    ap.add_argument(
        "--from-attribution",
        type=Path,
        help="Regenerate the compact input JSON from verified attribution",
    )
    args = ap.parse_args()
    if args.from_attribution:
        args.input.write_text(
            json.dumps(compact(args.from_attribution), indent=2) + "\n"
        )
    draw(json.loads(args.input.read_bytes()), args.output)
