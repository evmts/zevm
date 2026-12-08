"""Build cumulative mainnet compiler/process CPU measurements or animate the saved table."""

import argparse
import hashlib
import json
from io import BytesIO
from pathlib import Path

POLICIES = ("conservative", "aggressive")
COLORS = ("#16658a", "#ad5434")


def extract(index_path, folders):
    import measured_cpu
    import paired_trace

    index = paired_trace.read(index_path)
    if paired_trace.projection_digest(index["blocks"]) != index["blocksSha256"]:
        raise ValueError("incorrect canonical block index digest")
    series = {}
    for policy, folder in zip(POLICIES, folders, strict=True):
        settings, verified, rows = paired_trace.round_data(folder, "zevm", index)
        if not settings["diagnostics"]["nativeCodegen"]:
            raise ValueError(f"missing {policy} native compiler recording")
        compilation = verified["completedNativeCodegen"]
        with (folder / "scheduler.jsonl").open() as stream:
            tick = json.loads(next(stream))["clockTicksPerSecond"]
            snapshots = [json.loads(line) for line in stream]
        warmup = verified["warmup"]
        if (
            warmup != 16
            or len(rows) != 112
            or settings["allowedCpus"] != list(range(6))
        ):
            raise ValueError("unexpected workload or CPU allocation")
        start = rows[0]["iterationEndUnixNs"] - round(rows[0]["iterationMs"] * 1e6)
        points = []
        for count in range(8, len(rows) + 1, 8):
            end = rows[count - 1]["iterationEndUnixNs"]
            window = measured_cpu.analyze(snapshots, start, end, tick, compilation)
            points.append(
                {
                    "blocks": count,
                    "lastHeight": index["blocks"][warmup + count - 1]["height"],
                    "processSeconds": window["processCpu"],
                    "compilerSeconds": window["observedCompletedEvmCodegenCpu"],
                }
            )
        series[policy] = {
            "executableSha256": settings["clientExecutableSha256"],
            "verifiedSha256": paired_trace.read(folder / "round-complete.json")[
                "verifiedSha256"
            ],
            "schedulerSha256": hashlib.sha256(
                (folder / "scheduler.jsonl").read_bytes()
            ).hexdigest(),
            "points": points,
        }
    if (
        series["conservative"]["executableSha256"]
        == series["aggressive"]["executableSha256"]
    ):
        raise ValueError("expected distinct diagnostic policy executables")
    return {"canonicalBlockIndexSha256": index["blocksSha256"], "policies": series}


def render(data, output):
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    from PIL import Image

    series = data["policies"]
    blocks = [point["blocks"] for point in series["conservative"]["points"]]
    if blocks != list(range(8, 113, 8)) or blocks != [
        p["blocks"] for p in series["aggressive"]["points"]
    ]:
        raise ValueError("incomplete eight-block checkpoints")
    heights = [p["lastHeight"] for p in series["conservative"]["points"]]
    if heights != [p["lastHeight"] for p in series["aggressive"]["points"]]:
        raise ValueError("policy heights differ")
    frames = []
    for i, height in enumerate(heights):
        fig, axes = plt.subplots(1, 2, figsize=(10.4, 4.3), dpi=100)
        fig.subplots_adjust(top=0.72, bottom=0.24, left=0.09, right=0.97, wspace=0.28)
        fig.text(
            0.06,
            0.91,
            "Where ZEVM spends CPU during mainnet replay",
            fontsize=19,
            weight="bold",
            color="#172b40",
        )
        fig.text(
            0.06,
            0.82,
            f"Through block {height:,}   ·   {blocks[i]} of 112 measured blocks   ·   6 cores per replay",
            fontsize=10.5,
            color="#465d70",
        )
        for ax, key, scale, title in zip(
            axes,
            ("processSeconds", "compilerSeconds"),
            (1, 1000),
            ("Whole client (CPU-seconds)", "Inside x86-64 code generation (CPU-ms)"),
        ):
            ax.set_title(title, loc="left", fontsize=11.5, weight="bold")
            ymax = max(
                p[key]["maximumSeconds"] * scale
                for v in series.values()
                for p in v["points"]
            )
            ax.set(
                xlim=(0, 112),
                ylim=(0, max(ymax * 1.08, 0.1)),
                xticks=(0, 32, 64, 96, 112),
            )
            ax.tick_params(length=0, labelsize=8)
            ax.grid(axis="y", lw=0.6, color="#dce4eb")
            ax.set_axisbelow(True)
            for edge in ("left", "right", "top"):
                ax.spines[edge].set_visible(False)
            ax.set_xlabel("Measured blocks", fontsize=9)
            for policy, color in zip(POLICIES, COLORS):
                points = series[policy]["points"][: i + 1]
                xs = [0, *blocks[: i + 1]]
                low = [0] + [p[key]["minimumSeconds"] * scale for p in points]
                high = [0] + [p[key]["maximumSeconds"] * scale for p in points]
                if any(a > b or a < 0 for a, b in zip(low, high)):
                    raise ValueError("invalid counter bounds")
                mid = [(a + b) / 2 for a, b in zip(low, high)]
                ax.fill_between(xs, low, high, alpha=0.19, color=color)
                ax.plot(
                    xs,
                    mid,
                    color=color,
                    lw=2.5,
                    label=policy.capitalize(),
                    marker="o",
                    markevery=[-1],
                    ms=4,
                )
        axes[0].legend(loc="upper left", frameon=False, fontsize=8)
        fig.text(
            0.06,
            0.065,
            "Cumulative CPU across threads. Shading shows measurement bounds. Each policy ran separately on the same blocks.",
            fontsize=9,
            color="#465d70",
        )
        buf = BytesIO()
        fig.savefig(buf, format="png", facecolor="white")
        plt.close(fig)
        buf.seek(0)
        with Image.open(buf) as pic:
            frames.append(pic.convert("RGB"))
    frames[-1].save(output.with_suffix(".png"))
    frames[0].save(
        output.with_suffix(".gif"),
        save_all=True,
        append_images=frames[1:],
        loop=0,
        duration=[600] * (len(frames) - 1) + [3200],
        optimize=True,
    )


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest="action", required=True)
    gather = sub.add_parser("extract")
    gather.add_argument("index", type=Path)
    gather.add_argument("conservative", type=Path)
    gather.add_argument("aggressive", type=Path)
    gather.add_argument("output", type=Path)
    plot = sub.add_parser("render")
    plot.add_argument("data", type=Path)
    plot.add_argument(
        "output", type=Path, help="destination stem for GIF and static PNG"
    )
    args = cli.parse_args()
    if args.action == "extract":
        result = extract(args.index, (args.conservative, args.aggressive))
        args.output.write_text(json.dumps(result, indent=2) + "\n")
    else:
        render(json.loads(args.data.read_bytes()), args.output)
