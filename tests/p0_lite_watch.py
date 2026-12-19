"""One temporary macOS exit observer per new-sim device, no global sweeper."""
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time
import uuid


def process(pid):
    # Compare command lines locally only. Bash may fork a short-lived copy for
    # $(...), which must not become the owner of a full test run.
    raw = subprocess.check_output(
        ["/bin/ps", "-ww", "-o", "ppid=,command=", "-p", str(pid)]
    ).strip()
    parent, command = raw.split(None, 1)
    return int(parent), command


def owner(pid, lookup=process):
    while pid > 1:
        parent, cmd = lookup(pid)
        if parent <= 1 or cmd != lookup(parent)[1]:
            return pid
        pid = parent
    raise RuntimeError("Missing P0 Lite test runner")


def start(pid, udid, name, log):
    # No inherited stdout/stderr: otherwise $(new-sim) would wait for its own exit.
    with log.open("xb") as errors:
        child = subprocess.Popen(
            [sys.executable, "-I", "-B", str(Path(__file__).resolve()), str(pid)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors,
            start_new_session=True, cwd="/", close_fds=True,
        )
        with child.stdin:
            child.stdin.write(json.dumps([udid, name]).encode())
        with child.stdout:
            if child.stdout.readline() != b"ready\n":
                raise RuntimeError(f"Could not arm simulator cleanup: {log}")


def simctl(*args):
    return subprocess.check_output(["/usr/bin/xcrun", "simctl", *args], timeout=60)


def release(udid, name):
    inventory = json.loads(simctl("list", "devices", "-j"))["devices"]
    device = next((d for group in inventory.values() for d in group if d["udid"] == udid), None)
    if device is None:
        return
    if device["name"] != name or not re.fullmatch(r"Shengjian P0 Lite [a-f0-9]{12}", name):
        raise RuntimeError("Simulator identity changed; refusing cleanup")
    if device["state"] != "Shutdown":
        simctl("shutdown", udid)
    simctl("delete", udid)


def in_use(udid):
    commands = subprocess.check_output(["/bin/ps", "-axww", "-o", "command="])
    return any(udid.encode() in line and b"xcodebuild" in line
               for line in commands.splitlines())


def watch(pid):
    udid, name = json.load(sys.stdin)
    if pid <= 1 or str(uuid.UUID(udid)).upper() != udid:
        raise ValueError("Invalid lease")
    if not re.fullmatch(r"Shengjian P0 Lite [a-f0-9]{12}", name):
        raise ValueError("Invalid test device")

    queue = select.kqueue()
    try:
        event = select.kevent(pid, filter=select.KQ_FILTER_PROC,
                              flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                              fflags=select.KQ_NOTE_EXIT)
        queue.control([event], 0, 0)
        print("ready", flush=True)
        os.close(1)
        events = queue.control(None, 1, None)
        if not events or events[0].ident != pid or not events[0].fflags & select.KQ_NOTE_EXIT:
            raise RuntimeError("Runner exit not confirmed; kept simulator")
    finally:
        queue.close()
    # An interrupted runner can leave an xcodebuild child completing its result.
    for delay in (0, 2, 5, 10):
        time.sleep(delay)
        try:
            for _ in range(360):
                if not in_use(udid):
                    break
                time.sleep(5)
            else:
                raise RuntimeError("Simulator still in use by xcodebuild; kept")
            release(udid, name)
            return
        except (subprocess.SubprocessError, OSError, ValueError):
            if delay == 10:
                raise


if __name__ == "__main__":
    watch(int(sys.argv[1]))
