"""Plot phase gaps and rare slow Engine calls from one or more paired_trace.py block files."""

import argparse
import json
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
from matplotlib import pyplot as plt
from matplotlib.lines import Line2D


def render(paths, output, threshold):
    phases = ("newPayload", "forkchoiceUpdated")
    colors = ("#125a86", "#bc4b18")
    fig, (summary, stalls) = plt.subplots(1, 2, figsize=(10.8, 3.25), gridspec_kw={"width_ratios": [1, 1.65]})
    for i, path in enumerate(paths, 1):
        with path.open() as stream:
            blocks = list(map(json.loads, stream))
        for j, (phase, color) in enumerate(zip(phases, colors, strict=True)):
            k = phase + "Ms"
            seconds = sum(b["zevm"][k] - b["nethermind"][k] for b in blocks) / 1000
            y = i + (j - 0.5) * 0.31
            summary.barh(y, seconds, color=color, height=0.28)
            summary.annotate(
                f"{seconds:.1f}",
                (seconds, y),
                xytext=(3 if seconds >= 0 else -3, 0),
                textcoords="offset points",
                ha="left" if seconds >= 0 else "right",
                va="center",
                fontsize=8,
            )
            subset = [b["height"] for b in blocks if b["zevm"][k] > threshold]
            stalls.scatter(subset, [y] * len(subset), s=50, c=color, marker=("o", "D")[j], linewidths=0)
    summary.axvline(0, color="#9aa8ae", lw=0.8)
    summary.set_title("ZEVM minus Nethermind", loc="left", fontsize=12)
    summary.set_xlabel("Seconds across measured blocks")
    summary.margins(x=0.15)
    stalls.set_title(f"ZEVM requests over {threshold:g} ms", loc="left", fontsize=12)
    stalls.set_xlabel("Block height")
    for panel in (summary, stalls):
        panel.set_yticks(range(1, len(paths) + 1), [f"Round {i}" for i in range(1, len(paths) + 1)])
        panel.set_ylim(len(paths) + 0.5, 0.5)
        panel.grid(axis="x", color="#e0e7e9")
        panel.set_axisbelow(True)
        panel.spines[["top", "right", "left"]].set_visible(False)
        panel.spines["bottom"].set_color("#738894")
        panel.tick_params(axis="y", length=0)
    handles = [
        Line2D([], [], color=c, marker=m, lw=0, label=p)
        for p, c, m in zip(phases, colors, ("o", "D"), strict=True)
    ]
    fig.legend(handles=handles, loc="lower center", ncol=2, frameon=False)
    fig.subplots_adjust(left=0.09, right=0.98, bottom=0.28, top=0.83, wspace=0.30)
    fig.savefig(output, dpi=160, facecolor="white")
    plt.close(fig)


def render_maintenance(profile, output):
    events = json.loads(profile.read_bytes())["events"]
    fig, (wall, samples) = plt.subplots(1, 2, figsize=(10.8, 3.65), gridspec_kw={"width_ratios": [1.65, 1]})
    names = []
    for pos, event in enumerate(events):
        flush = event["flush_columns_ns"] / 1e6
        maintenance = event["wall_ns"] / 1e6
        remainder = event["zevmRpcMs"] - maintenance
        if min(flush, maintenance - flush, remainder) < 0:
            raise ValueError("expected a fully enclosed maintenance call and column flush")
        names.append(f"{event['height']}  ·  {event['method']}")
        wall.barh(pos, flush, color="#125a86", height=0.59, label="Flush columns" if pos == 0 else None)
        wall.barh(
            pos,
            maintenance - flush,
            left=flush,
            color="#76adc5",
            height=0.59,
            label="Other maintenance" if pos == 0 else None,
        )
        wall.barh(
            pos,
            remainder,
            left=maintenance,
            color="#d9e2e5",
            height=0.59,
            label="Rest of request" if pos == 0 else None,
        )
        direct = event["directMaintenanceStacks"]
        share = 100 * direct["crc32cLeafSamples"] / direct["samples"]
        samples.barh(pos, share, color="#bc4b18", height=0.59)
        samples.text(
            share + 2,
            pos,
            f"{share:.0f}%  ({direct['crc32cLeafSamples']}/{direct['samples']})",
            fontsize=8,
            va="center",
        )
    wall.set_title("ZEVM request wall time", loc="left", fontsize=12)
    wall.set_xlabel("Milliseconds")
    wall.set_yticks(range(len(names)), names)
    samples.set_title("Maintenance CPU samples in CRC32C", loc="left", fontsize=11)
    samples.set_xlabel("Percent")
    samples.set_xlim(0, 111)
    samples.set_xticks([0, 25, 50, 75, 100])
    samples.set_yticks([])
    for axis in (wall, samples):
        axis.set_ylim(len(names) - 0.5, -0.5)
        axis.grid(axis="x", color="#e0e7e9")
        axis.set_axisbelow(True)
        axis.spines[["top", "right", "left"]].set_visible(False)
        axis.spines["bottom"].set_color("#738894")
        axis.tick_params(axis="y", length=0)
    fig.legend(*wall.get_legend_handles_labels(), loc="lower center", ncol=3, frameon=False)
    fig.subplots_adjust(left=0.19, right=0.98, bottom=0.25, top=0.85, wspace=0.2)
    fig.savefig(output, dpi=160, facecolor="white")
    plt.close(fig)



def render_timeline(path, height, output):
    with path.open() as stream:
        matches = [row for row in map(json.loads, stream) if row["height"] == height]
    if len(matches) != 1:
        raise ValueError(f"expected one matched block at height {height}")
    row = matches[0]
    groups = [
        ("Nethermind", "nativeSpans", [
            ("sender_recovery_parallel", "Recover senders"),
            ("prepare_block_and_tx_root", "Prepare block and tx root"),
            ("suggest_and_await_verdict", "Submit block and await result"),
            ("wait_for_validation_verdict", "Wait for validation verdict"),
        ]),
        ("ZEVM", "nativeStages", [
            ("join_planner_senders", "Join sender recovery"),
            ("ordered_transactions", "Execute transactions in order"),
            ("compute_state_root", "Compute state root"),
            ("np_stage_block", "Stage block"),
        ]),
    ]
    fig, axes = plt.subplots(2, figsize=(10, 5.4), sharex=True)
    for ax, (client, field, stages), color in zip(axes, groups, ("#125a86", "#994314"), strict=True):
        spans = {v["stage"]: v for v in row[client.lower()][field] if v["method"] == "newPayload"}
        origin = min(v["start_monotonic_ns"] for v in spans.values())
        for i, (stage, _) in enumerate(stages):
            span = spans[stage]
            start = (span["start_monotonic_ns"] - origin) / 1e6
            duration = span["wall_ns"] / 1e6
            ax.barh(i, duration, left=start, height=0.55, color=color)
            ax.text(start + duration + 0.18, i, f"{duration:.2f} ms", va="center", fontsize=9)
        elapsed = row[client.lower()]["newPayloadMs"]
        ax.set_title(f"{client}   ·   newPayload RPC {elapsed:.2f} ms", loc="left", fontsize=12)
        ax.set_yticks(range(len(stages)), [label for _, label in stages], fontsize=9)
        limit = max(row[c.lower()]["newPayloadMs"] for c, _, _ in groups) * 1.12
        ax.set_xlim(0, limit)
        ax.set_ylim(len(stages) - 0.45, -0.55)
        ax.set_axisbelow(True)
        ax.grid(axis="x", color="#e0e7e9")
        ax.spines[["top", "right", "left"]].set_visible(False)
        ax.tick_params(axis="y", length=0)
    axes[-1].set_xlabel("Milliseconds from each client’s first traced stage")
    fig.suptitle(f"Selected intervals in block {height:,}   ·   {row['transactions']:,} transactions", fontsize=15)
    fig.subplots_adjust(left=0.24, right=0.97, bottom=0.13, top=0.86, hspace=0.50)
    fig.savefig(output, dpi=150, facecolor="white")
    plt.close(fig)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rounds", nargs="*", type=Path)
    parser.add_argument("--maintenance", type=Path, help="ranked maintenance_profile.py JSON")
    parser.add_argument("--timeline-height", type=int, help="show native intervals for one block in one paired file")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--threshold-ms", type=float, default=200)
    args = parser.parse_args()
    if bool(args.maintenance) == bool(args.rounds):
        parser.error("supply paired block files or --maintenance")
    if args.timeline_height is not None:
        if len(args.rounds) != 1 or args.maintenance:
            parser.error("--timeline-height requires one paired block file")
        render_timeline(args.rounds[0], args.timeline_height, args.output)
    elif args.maintenance:
        render_maintenance(args.maintenance, args.output)
    else:
        render(args.rounds, args.output, args.threshold_ms)
