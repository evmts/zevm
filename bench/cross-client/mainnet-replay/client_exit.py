"""Verify that systemd observed a deliberate, completed client shutdown."""

import re
import subprocess


def stop_properties(client):
    result = ["-p", "ExecStopPost=/usr/bin/echo EXPB_UNIT_EXIT ${SERVICE_RESULT} ${EXIT_CODE} ${EXIT_STATUS}"]
    if client == "nethermind":
        result += ["-p", "SuccessExitStatus=130"]
    return result


def stop(unit, log, client):
    offset = log.stat().st_size
    subprocess.run(["sudo", "-n", "systemctl", "stop", unit], check=True)
    shutdown_message = False
    exit_record = None
    with log.open("rb") as stream:
        stream.seek(offset)
        for line in stream:
            if line.startswith(b"EXPB_UNIT_EXIT "):
                exit_record = line.decode().strip()
            if client == "nethermind":
                plain = re.sub(rb"\x1b\[[0-9;]*m", b"", line)
                shutdown_message |= b"Nethermind is shut down" in plain
    clean = exit_record == "EXPB_UNIT_EXIT success exited 0"
    if client == "nethermind":
        # This version handles SIGINT, disposes its DBs, then returns 128+SIGINT.
        clean = shutdown_message and (clean or exit_record == "EXPB_UNIT_EXIT success exited 130")
    if not clean:
        raise RuntimeError(f"{client} did not record a clean exit: {exit_record}, see {log}")
    return exit_record
