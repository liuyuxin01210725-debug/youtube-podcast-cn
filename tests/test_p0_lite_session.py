"""Lifecycle regression tests. No process here may touch a real simulator."""
import json
import subprocess
import uuid

import pytest

from tests import p0_lite_fixtures as fixture


def test_cleanup_scoped_to_runner_and_root(tmp_path, monkeypatch):
    session = str(uuid.uuid4()).upper()
    run = uuid.uuid4().hex
    root = tmp_path.resolve()
    fixture.z.write(root / ".p0-lite-isolated", dict(root=str(root), run_id=run))
    devices = []
    actions = []

    def add(state, **overrides):
        udid = str(uuid.uuid4()).upper()
        name = "Shengjian P0 Lite " + uuid.uuid4().hex[:12]
        devices.append(dict(udid=udid, name=name, state=state))
        record = dict(name=name, run_id=run, session=session)
        record.update(overrides)
        fixture.z.write(root / "evidence" / (udid + ".json"), record)
        return udid

    def fake_tool(*args):
        if args == ("xcrun", "simctl", "list", "devices", "-j"):
            return json.dumps({"devices": {"iOS": devices}}).encode()
        actions.append(args[2:])

    monkeypatch.setattr(fixture.z, "tool", fake_tool)
    add("Booted", session=str(uuid.uuid4()).upper())
    add("Shutdown", session=None)
    add("Booted", run_id=uuid.uuid4().hex)
    add("Shutdown", name="renamed")
    booted = add("Booted")
    stopped = add("Shutdown")
    devices.append(dict(name="iPhone 17", state="Booted", udid=str(uuid.uuid4()).upper()))
    with pytest.raises(ValueError, match="未清理"):
        fixture.cleanup_sims(root, session)
    assert actions == [("shutdown", booted), ("delete", booted), ("delete", stopped)]


@pytest.mark.parametrize("finish,expected", [("true", 0), ("false", 1), ("kill -TERM $$", 143)])
def test_exit_hook_preserves_status(tmp_path, finish, expected):
    # Use a stand-in executable rather than invoking simctl from a unit test.
    stub = tmp_path / "python"
    stub.write_text('#!/bin/bash\necho "$3 $P0_LITE_SESSION" > "$5/cleanup"\n')
    stub.chmod(0o700)
    script = fixture.ROOT / "tests/p0_lite_session.sh"
    result = subprocess.run(["/bin/bash", "-c",
                             'set -eu; PY="$1"; R="$2"; source "$3"; ' + finish,
                             "runner", stub, tmp_path, script],
                            env={"PATH": "/usr/bin:/bin"})
    assert result.returncode == expected
    command, session = (tmp_path / "cleanup").read_text().split()
    assert command == "cleanup-sims"
    assert uuid.UUID(session).version == 4


def test_exit_observer_tracks_outer_bash():
    from tests import p0_lite_watch as watch
    table = {43: (42, b"bash run.sh"), 42: (40, b"bash run.sh"), 40: (1, b"zsh")}
    assert watch.owner(43, table.__getitem__) == 42
    assert watch.owner(42, table.__getitem__) == 42
    with pytest.raises(RuntimeError):
        watch.owner(1, table.__getitem__)


def test_observer_only_releases_its_own_device(monkeypatch):
    from tests import p0_lite_watch as watch
    udid = str(uuid.uuid4()).upper()
    name = "Shengjian P0 Lite 123456789abc"
    mine = dict(udid=udid, name=name, state="Booted")
    other = dict(mine, udid=str(uuid.uuid4()).upper())
    devices = [other]
    calls = []

    def fake(*args):
        if args == ("list", "devices", "-j"):
            return json.dumps({"devices": {"iOS": devices}})
        calls.append(args)

    monkeypatch.setattr(watch, "simctl", fake)
    watch.release(udid, name)
    devices.append(mine)
    with pytest.raises(RuntimeError):
        watch.release(udid, "Shengjian P0 Lite abcdef123456")
    assert not calls
    watch.release(udid, name)
    assert calls == [("shutdown", udid), ("delete", udid)]


def test_no_unmanaged_simulator_creation():
    """Catch direct shell and argv forms of simctl creation in future runners."""
    import re
    pattern = re.compile(r"""\bsimctl\b[\s'",\\]+create\b""")
    bad = []
    for folder in ("tests", "scripts", "bin"):
        for path in (fixture.ROOT / folder).rglob("*"):
            if path.is_symlink() or not path.is_file() or path.suffix not in {
                ".py", ".sh", ".bash", ".zsh", ".js", ".ts", ".swift", ""
            }:
                continue
            if path == fixture.ROOT / "tests/p0_lite_fixtures.py":
                continue
            if pattern.search(path.read_text(errors="replace")):
                bad.append(str(path.relative_to(fixture.ROOT)))
    assert not bad, f"Use p0_lite_fixtures.py new-sim for automatic cleanup: {bad}"


@pytest.mark.parametrize("keep", [False, True])
def test_bare_new_sim_default(tmp_path, monkeypatch, keep):
    import runpy
    import sys
    root = tmp_path.resolve()
    fixture.z.write(root / ".p0-lite-isolated", dict(root=str(root), run_id=uuid.uuid4().hex))
    ref, created = (str(uuid.uuid4()).upper() for _ in range(2))
    calls = []

    def fake_tool(*args):
        if args[2] == "create":
            return created.encode()
        assert args[2] == "list"
        return json.dumps({"devices": {"iOS-27-2": [
            {"udid": ref, "deviceTypeIdentifier": "iPhone"}
        ]}}).encode()

    monkeypatch.delenv("P0_LITE_SESSION", raising=False)
    monkeypatch.delenv("P0_LITE_KEEP_SIMULATORS", raising=False)
    if keep:
        monkeypatch.setenv("P0_LITE_KEEP_SIMULATORS", "1")
    monkeypatch.setattr(fixture.z, "tool", fake_tool)
    monkeypatch.setattr(fixture.p0_lite_watch, "owner", lambda pid: 42)
    monkeypatch.setattr(fixture.p0_lite_watch, "start", lambda *args: calls.append(args))
    monkeypatch.setitem(sys.modules, "p0_lite_watch", fixture.p0_lite_watch)
    monkeypatch.setattr(sys, "argv", [fixture.__file__, "new-sim", "--root", str(root),
                                     "--reference", ref])
    monkeypatch.setattr(sys, "path", sys.path.copy())
    runpy.run_path(fixture.__file__, run_name="__main__")
    proof = fixture.z.load(root / "evidence" / (created + ".json"))
    assert calls == ([] if keep else [(42, created, proof["name"],
                                      root / "evidence" / (created + ".cleanup.log"))])
