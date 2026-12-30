#!/usr/bin/env python3
"""Extra hostile-environment e2e scenarios for the real GameConsole CLI.

Covers paths the main sandbox_e2e.py does not: unicode/space HERMES_HOME, corrupt settings,
read-only state dir, settings scope flags, fake colima under a spaced path, repeated cycles.
Never touches the real ~/.hermes state: every run uses its own throwaway HERMES_HOME and
supplies GAMECONSOLE_COLIMA_BIN (or points at a nonexistent binary).
"""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_BUNDLED_BIN = ROOT / "build/GameConsole.app/Contents/MacOS/GameConsole"
_SWIFT_BIN = ROOT / ".build/release/GameConsole"
BINARY = _BUNDLED_BIN if _BUNDLED_BIN.exists() else _SWIFT_BIN
SAFE_PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

FAKE_COLIMA = """#!/bin/sh
H="${HERMES_HOME}"
RUN="$H/colima.running"
LOG="$H/colima.log"
case "${1:-status}" in
  status) [ -f "$RUN" ]; exit $? ;;
  start) echo start >> "$LOG"; touch "$RUN"; exit 0 ;;
  stop) echo stop >> "$LOG"; rm -f "$RUN"; exit 0 ;;
  *) exit 2 ;;
esac
"""


def make_env(root: Path, home_name: str = "home"):
    home = root / home_name
    (home / "state").mkdir(parents=True, exist_ok=True)
    (home / "cron").mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env.update({
        "HERMES_HOME": str(home),
        "HERMES_BIN": str(root / "no-hermes"),
        "GAMECONSOLE_COLIMA_BIN": str(root / "no-colima"),
        "PATH": SAFE_PATH,
    })
    return home, env


def run(env, *args, timeout=30):
    return subprocess.run([str(BINARY), *args], env=env, capture_output=True, text=True, timeout=timeout)


def write_settings(home: Path, **kw):
    defaults = dict(
        pauseCron=False, unloadModels=False, stopColima=False, staggeredRestore=False,
        staggerSeconds=30, reminderHours=0, notifyRestoreFailure=False,
        residentCPUSampling=False, refreshInterval=2, confirmBeforeKill=False, language="zh",
    )
    defaults.update(kw)
    (home / "state" / "game-console-settings.json").write_text(json.dumps(defaults), encoding="utf-8")


def state_exists(home: Path) -> bool:
    return (home / "state" / "game-mode.json").exists()


def scenario_unicode_space_home(root: Path):
    home, env = make_env(root, "主目录 home ñ 测试")
    write_settings(home, language="en")
    r = run(env, "on")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "Hermes cron disabled in settings" in r.stdout, r.stdout
    assert "model unload disabled in settings" in r.stdout, r.stdout
    assert "colima stop disabled in settings" in r.stdout, r.stdout
    assert state_exists(home)
    r = run(env, "status")
    # GAMECONSOLE_COLIMA_BIN points at a nonexistent binary: status reports colima as
    # unknown (127) and exits non-zero while still showing the game-mode state.
    assert (
        r.returncode == 1
        and "mode: game mode on" in r.stdout.lower()
        and "colima: unknown" in r.stdout.lower()
    ), r.stdout
    r = run(env, "off", "--now")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not state_exists(home), "state must be cleared"
    return "unicode/space home + all scope off ok"


def scenario_corrupt_settings_falls_back(root: Path):
    home, env = make_env(root)
    (home / "state" / "game-console-settings.json").write_bytes(b"\xff\xfe{not json")
    r = run(env, "on", "--dry-run")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "mode: game mode on (dry run)" in r.stdout, r.stdout
    assert "Hermes cron not found" in r.stdout, r.stdout
    # Defaults are restored for a normal run when the user disables side effects afterwards.
    write_settings(home, language="zh")
    r = run(env, "on")
    assert r.returncode == 0 and state_exists(home), r.stdout + r.stderr
    r = run(env, "off", "--now")
    assert r.returncode == 0 and not state_exists(home), r.stdout + r.stderr
    return "corrupt settings falls back to defaults"


def scenario_readonly_state_dir(root: Path):
    home, env = make_env(root)
    write_settings(home)
    state_dir = home / "state"
    os.chmod(state_dir, 0o555)
    try:
        r = run(env, "on")
        assert r.returncode != 0, r.stdout + r.stderr
        assert "could not open operation lock" in r.stdout + r.stderr, r.stdout + r.stderr
        assert not state_exists(home)
    finally:
        os.chmod(state_dir, 0o755)
    r = run(env, "on")
    assert r.returncode == 0 and state_exists(home), r.stdout + r.stderr
    r = run(env, "off", "--now")
    assert r.returncode == 0 and not state_exists(home)
    return "read-only state dir fails cleanly and recovers"


def scenario_spaced_tools_colima_scope(root: Path):
    home, env = make_env(root, "home with spaces")
    colima = root / "fake colima 脚本"
    colima.write_text(FAKE_COLIMA)
    os.chmod(colima, 0o755)
    env["GAMECONSOLE_COLIMA_BIN"] = str(colima)
    (home / "colima.running").write_text("")
    write_settings(home, stopColima=True, unloadModels=False)
    r = run(env, "on")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not (home / "colima.running").exists(), "colima should be stopped"
    assert "stop" in (home / "colima.log").read_text(), "fake colima stop must be called"
    r = run(env, "off", "--now")
    assert r.returncode == 0, r.stdout + r.stderr
    deadline = time.time() + 4
    while time.time() < deadline and not (home / "colima.running").exists():
        time.sleep(0.05)
    assert (home / "colima.running").exists(), "colima should be started again"
    assert not state_exists(home)
    return "spaced tools path + colima scope stop/start ok"


def scenario_repeated_cycles(root: Path):
    home, env = make_env(root)
    write_settings(home)
    for i in range(5):
        r = run(env, "on")
        assert r.returncode == 0, f"cycle {i} on: {r.stdout}{r.stderr}"
        r = run(env, "off", "--now")
        assert r.returncode == 0, f"cycle {i} off: {r.stdout}{r.stderr}"
        assert not state_exists(home), f"cycle {i} state left behind"
    return "5 repeated on/off cycles clean"


SCENARIOS = [
    ("unicode_space_home", scenario_unicode_space_home),
    ("corrupt_settings", scenario_corrupt_settings_falls_back),
    ("readonly_state_dir", scenario_readonly_state_dir),
    ("spaced_tools_colima", scenario_spaced_tools_colima_scope),
    ("repeated_cycles", scenario_repeated_cycles),
]


def main():
    global BINARY
    if len(sys.argv) == 2:
        BINARY = Path(sys.argv[1]).expanduser().resolve()
    if not BINARY.exists():
        print(f"missing binary: {BINARY}")
        return 2
    passed = 0
    failed = 0
    for name, fn in SCENARIOS:
        root = Path(tempfile.mkdtemp(prefix="gc-stress-"))
        try:
            msg = fn(root)
            print(f"PASS {name}: {msg}")
            passed += 1
        except Exception as exc:
            print(f"FAIL {name}: {exc}")
            failed += 1
        finally:
            for p in root.rglob("*"):
                try:
                    if p.is_dir():
                        os.chmod(p, 0o755)
                except OSError:
                    pass
            shutil.rmtree(root, ignore_errors=True)
    print(f"RESULT: {passed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
