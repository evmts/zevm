"""Record user-mode CPU samples of the client PID for a separate diagnostic round."""

from contextlib import ExitStack, contextmanager
import os
import select
import subprocess
import scheduler_trace
import sync_trace


@contextmanager
def record_events(pid, output, name, events):
    sample = output / (name + ".data")
    control, acknowledgement = (output / (name + suffix) for suffix in (".ctl", ".ack"))
    os.mkfifo(control, 0o600)
    os.mkfifo(acknowledgement, 0o600)
    try:
        with control.open("r+b", buffering=0) as ctl, acknowledgement.open("r+b", buffering=0) as ack:
            with (output / (name + ".log")).open("wb") as log:
                # cat exits on EOF from this process. This bounds the root collector's
                # lifetime even if its benchmark runner exits unexpectedly.
                recorder = subprocess.Popen(
                    [
                        "sudo",
                        "-n",
                        "perf",
                        "record",
                        "--quiet",
                        *events,
                        "-p",
                        str(pid),
                        "-o",
                        sample,
                        "--delay=-1",
                        "--control",
                        f"fifo:{control},{acknowledgement}",
                        "--",
                        "/usr/bin/cat",
                    ],
                    stdin=subprocess.PIPE,
                    stdout=log,
                    stderr=log,
                )
                try:
                    ctl.write(b"enable\n")
                    if not select.select([ack], [], [], 30)[0] or ack.readline() != b"ack\n":
                        raise RuntimeError(f"perf did not start sampling, see {log.name}")
                    yield
                finally:
                    recorder.stdin.close()
                    recorder.wait(timeout=30)
                if recorder.returncode:
                    raise RuntimeError(f"perf exited with code {recorder.returncode}, see {log.name}")
    finally:
        control.unlink()
        acknowledgement.unlink()


@contextmanager
def sample_client(pid, output, trace_sync=False):
    with ExitStack() as stack:
        stack.enter_context(record_events(pid, output, "perf", ["--clockid", "mono", "-e", "cpu-clock:u", "-F", "499", "--call-graph", "fp"]))
        if trace_sync:
            events = ",".join(
                f"syscalls:sys_{edge}_{name}" for name in ("fsync", "fdatasync") for edge in ("enter", "exit")
            )
            stack.enter_context(record_events(pid, output, "sync", ["--clockid", "mono", "-c", "1", "-e", events]))
        stack.enter_context(scheduler_trace.record(pid, output))
        yield


def report_client(output):
    sample = output / "perf.data"
    scheduler_trace.report(output)
    if (output / "sync.data").is_file():
        sync_trace.report(output)
    # Symbolize outside the replay/drain timer while the executable is on disk.
    with (output / "perf-self.txt").open("wb") as report:
        subprocess.run(
            [
                "sudo",
                "-n",
                "perf",
                "report",
                "-i",
                sample,
                "--stdio",
                "--no-children",
                "--sort",
                "dso,symbol",
                "--percent-limit",
                "0.1",
                "--call-graph",
                "none",
            ],
            stdout=report,
            check=True,
        )
    with (output / "perf-stacks.txt").open("wb") as report:
        subprocess.run(
            [
                "sudo",
                "-n",
                "perf",
                "report",
                "-i",
                sample,
                "--stdio",
                "--no-children",
                "--percent-limit",
                "1",
                "--call-graph",
                "graph,1,caller",
            ],
            stdout=report,
            check=True,
        )
