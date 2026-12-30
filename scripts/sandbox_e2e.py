#!/usr/bin/env python3
"""Sandboxed end-to-end tests for the GameConsole v1.4.3 `game-mode` CLI.

Runs the REAL GameConsole binary against a throwaway HERMES_HOME per scenario,
with fake `hermes` (HERMES_BIN) and `colima` (GAMECONSOLE_COLIMA_BIN) wrappers,
so the user's real ~/.hermes state and real colima are never touched.

Usage:
    python3 sandbox_e2e.py [path-to-binary]

Default binary:
    <repo>/build/GameConsole.app/Contents/MacOS/GameConsole
    <repo>/.build/release/GameConsole

Python 3 stdlib only. Exits 0 only when all 14 scenarios pass.
"""

import ctypes
import datetime
import json
import os
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import traceback

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_BUNDLED_BIN = os.path.join(ROOT, "build/GameConsole.app/Contents/MacOS/GameConsole")
DEFAULT_SWIFT_BIN = os.path.join(ROOT, ".build/release/GameConsole")
SAFE_PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
J4_PAUSED_AT = "2026-12-01T09:00:00+08:00"
J6_PAUSED_AT = "2026-12-02T10:00:00+08:00"

# ---------------------------------------------------------------------------
# Fake helpers written into each sandbox
# ---------------------------------------------------------------------------

FAKE_HERMES = r'''#!/usr/bin/env python3
"""Fake `hermes` CLI for sandbox tests.

Logs every call to $HERMES_HOME/calls.log as "<epoch> <argv...>" and edits
$HERMES_HOME/cron/jobs.json for `cron pause|resume <id>`.
"""
import datetime
import fcntl
import json
import os
import sys
import time

here = os.path.dirname(os.path.abspath(__file__))
home = os.environ.get("HERMES_HOME") or os.path.dirname(here)
cron_dir = os.path.join(home, "cron")
jobs_path = os.path.join(cron_dir, "jobs.json")
lock_path = os.path.join(cron_dir, ".jobs.lock")
calls_path = os.path.join(home, "calls.log")


def log_call():
    try:
        with open(calls_path, "a") as f:
            f.write("%.6f %s\n" % (time.time(), " ".join(sys.argv[1:])))
    except OSError:
        pass


def update_jobs(action, job_id):
    os.makedirs(cron_dir, exist_ok=True)
    with open(lock_path, "a+") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            try:
                with open(jobs_path, "r") as f:
                    data = json.load(f)
            except Exception as exc:
                print("fake-hermes: cannot read jobs.json: %s" % exc, file=sys.stderr)
                return 1
            found = False
            for job in data.get("jobs", []):
                if job.get("id") == job_id:
                    found = True
                    if action == "pause":
                        job["enabled"] = False
                        job["state"] = "paused"
                        job["paused_at"] = (
                            datetime.datetime.now()
                            .astimezone()
                            .isoformat(timespec="seconds")
                        )
                    else:
                        job["enabled"] = True
                        job["state"] = "scheduled"
                        job["paused_at"] = None
                    break
            if not found:
                print("fake-hermes: unknown job id %s" % job_id, file=sys.stderr)
                return 1
            tmp = "%s.tmp.%d" % (jobs_path, os.getpid())
            with open(tmp, "w") as f:
                json.dump(data, f, indent=2)
                f.write("\n")
            os.replace(tmp, jobs_path)
            return 0
        finally:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass


def main():
    log_call()
    args = sys.argv[1:]
    if len(args) >= 3 and args[0] == "cron" and args[1] in ("pause", "resume"):
        action, job_id = args[1], args[2]
        if action == "resume" and os.environ.get("FAKE_FAIL_ID") == job_id:
            print("fake-hermes: forced failure resuming %s" % job_id, file=sys.stderr)
            return 1
        return update_jobs(action, job_id)
    # `cron cancel` and anything else: recorded in calls.log, no state change.
    return 0


if __name__ == "__main__":
    sys.exit(main())
'''

FAKE_COLIMA = r'''#!/bin/sh
# Fake colima CLI for sandbox tests. Running state == $HERMES_HOME/colima.running
home="${HERMES_HOME:-$(cd "$(dirname "$0")/.." && pwd)}"
flag="$home/colima.running"
log="$home/colima.log"
printf '%s %s\n' "$(date +%s)" "$*" >> "$log" 2>/dev/null
case "$1" in
  status)
    if [ -f "$flag" ]; then exit 0; else exit 1; fi
    ;;
  start)
    : > "$flag"
    exit 0
    ;;
  stop)
    rm -f "$flag"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
'''


# ---------------------------------------------------------------------------
# Jobs fixtures
# ---------------------------------------------------------------------------

def make_job(jid, name, enabled, paused_at=None):
    if enabled:
        state = "scheduled"
        paused_at = None
    else:
        state = "paused"
        if paused_at is None:
            paused_at = "2026-12-01T09:00:00+08:00"
    return {
        "id": jid,
        "name": name,
        "enabled": enabled,
        "state": state,
        "paused_at": paused_at,
        "schedule_display": "every 5m",
        "next_run_at": "2026-12-18T21:12:48+08:00",
        "script": "%s.sh" % jid,
    }


def default_jobs():
    return [
        make_job("j1", "daily-backup", True),
        make_job("j2", "model-refresh", True),
        make_job("j3", "weekly-digest", True),
        make_job("j4", "streak-reminder", False, paused_at=J4_PAUSED_AT),
    ]


# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------

def read_json(path):
    with open(path, "r") as f:
        return json.load(f)


def atomic_write_json(path, data):
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    tmp = os.path.join(directory, ".tmp-%s-%d" % (os.path.basename(path), os.getpid()))
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def read_text(path):
    try:
        with open(path, "r", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def wait_until(predicate, timeout, interval=0.1, desc=""):
    """Poll predicate until truthy. Returns (ok, message)."""
    deadline = time.time() + timeout
    last_exc = None
    while True:
        try:
            if predicate():
                return True, None
            last_exc = None
        except Exception as exc:  # tolerate mid-write JSON etc. while polling
            last_exc = exc
        if time.time() >= deadline:
            msg = "timed out after %.1fs waiting for: %s" % (timeout, desc or "condition")
            if last_exc is not None:
                msg += " (last error: %r)" % (last_exc,)
            return False, msg
        time.sleep(interval)


def is_paused(job):
    return (
        isinstance(job, dict)
        and job.get("enabled") is False
        and job.get("state") == "paused"
    )


def is_active(job):
    return (
        isinstance(job, dict)
        and job.get("enabled") is True
        and job.get("state") == "scheduled"
    )


def state_paused_items(state):
    if not isinstance(state, dict):
        return []
    items = state.get("paused_jobs")
    return items if isinstance(items, list) else []


def state_paused_ids(state):
    ids = []
    for item in state_paused_items(state):
        if isinstance(item, dict) and item.get("id") is not None:
            ids.append(item.get("id"))
    return ids


def state_paused_pairs(state):
    pairs = set()
    for item in state_paused_items(state):
        if isinstance(item, dict):
            pairs.add((item.get("id"), item.get("name")))
    return pairs


def queue_pending_items(queue):
    if not isinstance(queue, dict):
        return []
    pend = queue.get("pending")
    if isinstance(pend, list):
        return pend
    if isinstance(pend, dict):
        out = []
        for key, value in pend.items():
            if isinstance(value, dict):
                item = dict(value)
                item.setdefault("id", key)
                out.append(item)
            else:
                out.append(key)
        return out
    return []


def queue_pending_ids(queue):
    ids = []
    for item in queue_pending_items(queue):
        if isinstance(item, str):
            ids.append(item)
        elif isinstance(item, dict):
            jid = item.get("id", item.get("job_id", item.get("jobId")))
            if jid is not None:
                ids.append(jid)
    return ids


def queue_dues(queue):
    """Extract numeric due timestamps (epoch seconds) in queue order, when parseable."""
    dues = []
    for item in queue_pending_items(queue):
        if not isinstance(item, dict):
            continue
        for key in ("due", "due_at", "due_epoch", "dueAt", "due_ts", "due_time"):
            if key not in item:
                continue
            value = item.get(key)
            if isinstance(value, bool):
                continue
            if isinstance(value, (int, float)):
                dues.append(float(value))
                break
            if isinstance(value, str):
                try:
                    dues.append(float(value))
                    break
                except ValueError:
                    pass
                try:
                    text = value[:-1] + "+00:00" if value.endswith("Z") else value
                    dues.append(datetime.datetime.fromisoformat(text).timestamp())
                    break
                except ValueError:
                    pass
    return dues


# ---------------------------------------------------------------------------
# Process discovery / cleanup (strictly scoped to one sandbox's temp dir)
# ---------------------------------------------------------------------------

def _ps_table():
    try:
        out = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,command="],
            capture_output=True,
            text=True,
            timeout=10,
        ).stdout
    except Exception:
        return []
    rows = []
    for line in out.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        rows.append((pid, ppid, parts[2]))
    return rows


def _lsof_paths(args, timeout=10):
    """Run lsof and return {pid: [names...]} from -Fpn output."""
    try:
        proc = subprocess.run(
            ["lsof", "-w"] + args,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except Exception:
        return {}
    result = {}
    current = None
    for line in proc.stdout.splitlines():
        if line.startswith("p"):
            try:
                current = int(line[1:].strip())
            except ValueError:
                current = None
        elif line.startswith("n") and current is not None:
            result.setdefault(current, []).append(line[1:])
    return result


def _ancestor_pids():
    own = set([os.getpid()])
    rows = _ps_table()
    parent = dict((pid, ppid) for pid, ppid, _ in rows)
    parent.setdefault(os.getpid(), os.getppid())
    cur = os.getpid()
    for _ in range(64):
        cur = parent.get(cur, 0)
        if cur <= 1 or cur in own:
            break
        own.add(cur)
    return own


def _pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _signal_pid(pid, sig):
    try:
        os.kill(pid, sig)
    except (ProcessLookupError, PermissionError):
        pass


def _inside(path, markers):
    for marker in markers:
        if path == marker or path.startswith(marker + "/"):
            return True
    return False


class Sandbox(object):
    """One isolated HERMES_HOME with fake hermes/colima and a `game-mode` symlink."""

    def __init__(self, binary, jobs, colima_running=False, stagger=1):
        self.binary = binary
        self.tmp = tempfile.mkdtemp(prefix="gameconsole-e2e-")
        self.real_tmp = os.path.realpath(self.tmp)
        self.cron_dir = os.path.join(self.tmp, "cron")
        self.state_dir = os.path.join(self.tmp, "state")
        self.bin_dir = os.path.join(self.tmp, "bin")
        for d in (self.cron_dir, self.state_dir, self.bin_dir):
            os.makedirs(d)

        self.jobs_path = os.path.join(self.cron_dir, "jobs.json")
        self.state_file = os.path.join(self.state_dir, "game-mode.json")
        self.queue_file = os.path.join(self.state_dir, "game-mode-restore.json")
        self.restore_log = os.path.join(self.state_dir, "game-mode-restore.log")
        self.protect_file = os.path.join(self.state_dir, "game-mode-protect.json")
        self.calls_log = os.path.join(self.tmp, "calls.log")
        self.colima_log = os.path.join(self.tmp, "colima.log")
        self.colima_flag = os.path.join(self.tmp, "colima.running")
        self.fake_hermes = os.path.join(self.bin_dir, "hermes")
        self.fake_colima = os.path.join(self.bin_dir, "colima")
        self.cli = os.path.join(self.tmp, "game-mode")
        self.procs = []  # Popen objects started by tests in this sandbox

        atomic_write_json(self.jobs_path, {"jobs": jobs})
        self._write_exec(self.fake_hermes, FAKE_HERMES)
        self._write_exec(self.fake_colima, FAKE_COLIMA)
        os.symlink(binary, self.cli)
        if colima_running:
            with open(self.colima_flag, "w") as f:
                f.write("")

        self.env = {
            "HERMES_HOME": self.tmp,
            "HERMES_BIN": self.fake_hermes,
            "GAMECONSOLE_COLIMA_BIN": self.fake_colima,
            "GAMECONSOLE_STAGGER_SECONDS": str(stagger),
            "HOME": self.tmp,
            "PATH": SAFE_PATH,
            "TMPDIR": os.environ.get("TMPDIR") or "/tmp",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
        }

    @staticmethod
    def _write_exec(path, content):
        with open(path, "w") as f:
            f.write(content)
        os.chmod(path, 0o755)

    def spawn(self, argv):
        proc = subprocess.Popen(
            argv,
            env=self.env,
            cwd=self.tmp,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        self.procs.append(proc)
        return proc

    def jobs(self):
        return read_json(self.jobs_path).get("jobs", [])

    def job_map(self):
        return dict((j.get("id"), j) for j in self.jobs())

    def append_jobs(self, new_jobs):
        data = read_json(self.jobs_path)
        data.setdefault("jobs", []).extend(new_jobs)
        atomic_write_json(self.jobs_path, data)

    def write_jobs(self, jobs):
        atomic_write_json(self.jobs_path, {"jobs": jobs})

    def read_state(self):
        if not os.path.exists(self.state_file):
            return None
        try:
            return read_json(self.state_file)
        except ValueError as exc:
            raise RuntimeError("state/game-mode.json is not valid JSON: %s" % exc)

    def read_queue(self):
        if not os.path.exists(self.queue_file):
            return None
        try:
            return read_json(self.queue_file)
        except ValueError as exc:
            raise RuntimeError("state/game-mode-restore.json is not valid JSON: %s" % exc)

    def calls(self):
        """Return [(timestamp, argv_list), ...] parsed from calls.log."""
        text = read_text(self.calls_log) or ""
        out = []
        for line in text.splitlines():
            parts = line.strip().split()
            if len(parts) < 2:
                continue
            try:
                ts = float(parts[0])
            except ValueError:
                continue
            out.append((ts, parts[1:]))
        return out

    def pauses(self):
        return [
            (ts, argv[2])
            for ts, argv in self.calls()
            if len(argv) >= 3 and argv[0] == "cron" and argv[1] == "pause"
        ]

    def resumes(self):
        return [
            (ts, argv[2])
            for ts, argv in self.calls()
            if len(argv) >= 3 and argv[0] == "cron" and argv[1] == "resume"
        ]

    def colima_running(self):
        return os.path.exists(self.colima_flag)


class CliResult(object):
    def __init__(self, rc, out, err, elapsed, timed_out=False):
        self.rc = rc
        self.out = out
        self.err = err
        self.elapsed = elapsed
        self.timed_out = timed_out

    @property
    def text(self):
        return self.out + ("\n" + self.err if self.err else "")

    def describe(self):
        return (
            "rc=%r elapsed=%.2fs timed_out=%s\n      --- stdout ---\n      %s\n"
            "      --- stderr ---\n      %s"
            % (
                self.rc,
                self.elapsed,
                self.timed_out,
                self.out.strip().replace("\n", "\n      "),
                self.err.strip().replace("\n", "\n      "),
            )
        )


def run_cli(sb, args, timeout=20.0):
    """Run `<tmp>/game-mode <args>`.

    stdout/stderr go to temp files rather than pipes: `on`/`off` spawn detached
    guard/worker children that may inherit the descriptors, and with pipes
    subprocess.run() would block until those children exit.
    """
    out_f = tempfile.TemporaryFile(dir=sb.tmp)
    err_f = tempfile.TemporaryFile(dir=sb.tmp)
    started = time.time()
    timed_out = False
    rc = None
    oserr = None
    try:
        try:
            proc = subprocess.run(
                [sb.cli] + [str(a) for a in args],
                env=sb.env,
                cwd=sb.tmp,
                stdin=subprocess.DEVNULL,
                stdout=out_f,
                stderr=err_f,
                timeout=timeout,
            )
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            timed_out = True
        except OSError as exc:
            oserr = exc
        elapsed = time.time() - started
        out_f.seek(0)
        err_f.seek(0)
        out = out_f.read().decode("utf-8", "replace")
        err = err_f.read().decode("utf-8", "replace")
        if oserr is not None:
            err += "\n[OSError launching CLI: %r]" % (oserr,)
        if timed_out:
            err += "\n[TIMEOUT after %.1fs]" % timeout
    finally:
        out_f.close()
        err_f.close()
    return CliResult(rc, out, err, elapsed, timed_out)


def cleanup_sandbox(sb):
    """Kill processes that provably belong to this sandbox, then delete its temp dir.

    Matching is limited to identities that contain this sandbox's unique temp
    path: argv path, cwd, or open files under it. Real Hermes/GameConsole
    processes can never match.
    """
    try:
        markers = [sb.tmp, sb.real_tmp]

        # 1) Processes we started directly (e.g. the llama-server copy).
        for proc in sb.procs:
            try:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=1.0)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        try:
                            proc.wait(timeout=1.0)
                        except subprocess.TimeoutExpired:
                            pass
            except Exception:
                pass

        # 2) Anything whose command line, cwd or open files are inside the sandbox.
        own = _ancestor_pids()
        targets = set()
        for pid, _ppid, cmd in _ps_table():
            if pid in own or pid <= 1:
                continue
            if any(m in cmd for m in markers):
                targets.add(pid)
        for pid, paths in _lsof_paths(["-a", "-d", "cwd", "-Fpn"]).items():
            if pid in own or pid <= 1:
                continue
            if any(_inside(p, markers) for p in paths):
                targets.add(pid)
        for pid in _lsof_paths(["+D", sb.tmp, "-Fpn"]).keys():
            if pid in own or pid <= 1:
                continue
            targets.add(pid)

        for pid in targets:
            _signal_pid(pid, signal.SIGTERM)
        if targets:
            time.sleep(0.3)
            for pid in targets:
                if _pid_alive(pid):
                    _signal_pid(pid, signal.SIGKILL)
            time.sleep(0.1)
    except Exception as exc:  # cleanup must never mask test results
        sys.stderr.write("cleanup warning for %s: %r\n" % (sb.tmp, exc))
    finally:
        shutil.rmtree(sb.tmp, ignore_errors=True)
        if os.path.exists(sb.tmp):
            time.sleep(0.2)
            shutil.rmtree(sb.tmp, ignore_errors=True)


# ---------------------------------------------------------------------------
# Checks / runner
# ---------------------------------------------------------------------------

class AbortScenario(Exception):
    pass


class Checks(object):
    def __init__(self):
        self.failures = []

    def check(self, cond, msg, detail=None):
        if not cond:
            full = msg
            if detail is not None:
                full += "\n      detail: " + str(detail).replace("\n", "\n      ")
            self.failures.append(full)
        return bool(cond)

    def require(self, cond, msg, detail=None):
        if not self.check(cond, msg, detail):
            raise AbortScenario()


class Runner(object):
    def __init__(self, binary):
        self.binary = binary
        self.passed = 0
        self.failed = 0
        self.failures = []

    def run(self, name, fn):
        print("== %s" % name)
        sys.stdout.flush()
        t0 = time.time()
        chk = Checks()
        try:
            fn(chk)
        except AbortScenario:
            pass
        except Exception as exc:
            chk.failures.append("unexpected exception: %r" % (exc,))
            traceback.print_exc()
        dt = time.time() - t0
        if chk.failures:
            self.failed += 1
            print("  [FAIL] %s (%.1fs)" % (name, dt))
            for fail in chk.failures:
                print("    - " + fail)
            sys.stdout.flush()
            self.failures.append((name, chk.failures))
        else:
            self.passed += 1
            print("  [PASS] %s (%.1fs)" % (name, dt))
            sys.stdout.flush()

    def record_fail(self, name, message):
        self.failed += 1
        print("  [FAIL] %s" % name)
        print("    - " + message)
        self.failures.append((name, [message]))


# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Host local-model preflight (libproc/sysctl, mirrors ProcessTable.swift)
# ---------------------------------------------------------------------------

_PROC_ALL_PIDS = 1
_CTL_KERN = 1
_KERN_PROCARGS2 = 49
_libsystem = None


def _libsystem_handle():
    global _libsystem
    if _libsystem is None:
        lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        lib.proc_listpids.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_int]
        lib.proc_listpids.restype = ctypes.c_int
        lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        lib.proc_pidpath.restype = ctypes.c_int
        lib.sysctl.argtypes = [
            ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t,
        ]
        lib.sysctl.restype = ctypes.c_int
        _libsystem = lib
    return _libsystem


def _all_host_pids():
    """Every pid on this host via libproc.proc_listpids; raises OSError on failure."""
    lib = _libsystem_handle()
    size = lib.proc_listpids(_PROC_ALL_PIDS, 0, None, 0)
    if size <= 0:
        raise OSError("proc_listpids size query returned %d (errno=%d)" % (size, ctypes.get_errno()))
    capacity = size // ctypes.sizeof(ctypes.c_int) + 128
    buf = (ctypes.c_int * capacity)()
    got = lib.proc_listpids(_PROC_ALL_PIDS, 0, buf, ctypes.sizeof(buf))
    if got <= 0:
        raise OSError("proc_listpids returned %d (errno=%d)" % (got, ctypes.get_errno()))
    count = got // ctypes.sizeof(ctypes.c_int)
    return [buf[i] for i in range(count) if buf[i] > 0]


def _proc_pidpath(pid):
    """Real executable path of pid ("" when unavailable)."""
    lib = _libsystem_handle()
    buf = ctypes.create_string_buffer(4096)
    n = lib.proc_pidpath(pid, buf, 4096)
    if n <= 0:
        return ""
    return buf.value.decode("utf-8", "replace")


def _parse_proc_args(data):
    """Parse a KERN_PROCARGS2 buffer the same way ProcessTable.parseProcArgs does."""
    if len(data) < 4:
        return []
    (argc,) = struct.unpack("<i", data[:4])
    if argc <= 0 or argc >= 4096:
        return []
    idx = 4
    while idx < len(data) and data[idx] != 0:
        idx += 1
    while idx < len(data) and data[idx] == 0:
        idx += 1
    args = []
    while len(args) < argc and idx < len(data):
        end = data.find(b"\0", idx)
        if end < 0:
            end = len(data)
        args.append(data[idx:end].decode("utf-8", "replace"))
        idx = end + 1
    return args


def _proc_args(pid):
    """Full argv of pid via sysctl(KERN_PROCARGS2); [] when unreadable (other users)."""
    lib = _libsystem_handle()
    mib = (ctypes.c_int * 3)(_CTL_KERN, _KERN_PROCARGS2, pid)
    size = ctypes.c_size_t(0)
    if lib.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or size.value <= 4:
        return []
    buf = ctypes.create_string_buffer(size.value)
    out_size = ctypes.c_size_t(size.value)
    if lib.sysctl(mib, 3, buf, ctypes.byref(out_size), None, 0) != 0:
        return []
    return _parse_proc_args(buf.raw[:out_size.value])


def _is_splash_server_args(args):
    """ProcessTable.isSplashServer: `-m server.server` plus `--binary` and `--serve-record`."""
    try:
        i = args.index("server.server")
    except ValueError:
        return False
    return i > 0 and args[i - 1] == "-m" and "--binary" in args and "--serve-record" in args


def _host_model_pids():
    """(pid, argv) of real local-model processes on this host.

    Mirrors Sources/GameConsoleCore/ProcessTable.swift:
      * llama-server: real executable path basename is `llama-server`
      * Splash engine: basename `splash` with `serve-native` in argv
      * Splash server: python* basename with `-m server.server --binary ... --serve-record ...`

    Reads real paths with libproc (proc_listpids/proc_pidpath) and argv with
    sysctl(KERN_PROCARGS2), so paths containing spaces and full argv are exact instead of
    `ps ... split()` text. Enumeration failure aborts (SystemExit 2), never returns [].
    """
    try:
        pids = _all_host_pids()
    except Exception as exc:
        sys.stderr.write("ERROR: cannot enumerate host processes via libproc: %r\n" % (exc,))
        raise SystemExit(2)
    rows = []
    for pid in pids:
        if pid <= 1 or pid == os.getpid():
            continue
        path = _proc_pidpath(pid)
        if not path:
            continue
        exe = os.path.basename(path)
        if exe == "llama-server":
            args = _proc_args(pid)
            rows.append((pid, (" ".join(args) if args else path)[:160]))
        elif exe == "splash":
            args = _proc_args(pid)
            if "serve-native" in args:
                rows.append((pid, " ".join(args)[:160]))
        elif exe.lower().startswith("python"):
            args = _proc_args(pid)
            if _is_splash_server_args(args):
                rows.append((pid, " ".join(args)[:160]))
    return rows


def _host_has_loaded_models():
    """True when the real host currently has any model engine (llama-server / Splash)."""
    return bool(_host_model_pids())


def _require_no_host_models(chk, sb=None):
    """Abort a scenario that is about to run `game-mode on` for real when host models exist.

    Processes started by the sandbox itself (its fake llama-server / Splash engine and
    server) belong to the scenario and are not host models, so they are ignored.
    """
    if os.environ.get("GAMECONSOLE_E2E_ALLOW_UNLOAD") == "1":
        return
    host_models = _host_model_pids()
    if sb is not None:
        own = set(getattr(proc, "pid", None) for proc in sb.procs)
        markers = (sb.tmp, sb.real_tmp)
        host_models = [
            (pid, text)
            for pid, text in host_models
            if pid not in own and not any(marker in text for marker in markers)
        ]
    chk.require(
        not host_models,
        "no local model processes running on this host right before `game-mode on` "
        "(set GAMECONSOLE_E2E_ALLOW_UNLOAD=1 deliberately to override)",
        host_models[:5],
    )


def _state_changing_hermes_calls(sb):
    return [
        argv
        for _ts, argv in sb.calls()
        if len(argv) >= 2 and argv[0] == "cron" and argv[1] in ("pause", "resume")
    ]


def scenario_1(chk, binary):
    """status in normal mode."""
    sb = Sandbox(binary, default_jobs(), colima_running=False, stagger=1)
    try:
        res = run_cli(sb, ["status"], timeout=15)
        chk.require(res.rc == 0, "`status` exits 0", res.describe())
        out = res.out
        low = out.lower()
        chk.check("mode: normal" in low, "status prints 'mode: normal'", res.describe())
        if _host_has_loaded_models():
            chk.check(
                re.search(r"loaded models:\s*\S+", low) is not None,
                "status prints a 'loaded models: ...' line",
                res.describe(),
            )
        else:
            chk.check(
                "loaded models: none" in low,
                "status prints 'loaded models: none'",
                res.describe(),
            )
        chk.check("restore queue: none" in low, "status prints 'restore queue: none'", res.describe())
        chk.check(
            re.search(r"free memory:\s*\d+\s*%", low) is not None,
            "status prints 'free memory: N%'",
            res.describe(),
        )
        chk.check(
            re.search(r"colima:\s*stopped\b", low) is not None,
            "status prints 'colima: stopped' when fake colima is not running",
            res.describe(),
        )
        chk.check(
            "paused: streak-reminder" not in low
            and re.search(r"paused:\s+\S.*\(j\d+\)", low) is None,
            "status lists no paused-by-game-mode jobs in normal mode",
            res.describe(),
        )
        enabled_ids = sorted(j["id"] for j in sb.jobs() if j.get("enabled"))
        chk.check(
            enabled_ids == ["j1", "j2", "j3"],
            "setup sanity: exactly j1,j2,j3 enabled in jobs.json",
            enabled_ids,
        )
        chk.check(not os.path.exists(sb.state_file), "no state file exists before `on`")
        chk.check(
            not _state_changing_hermes_calls(sb),
            "`status` made no state-changing hermes calls",
            sb.calls(),
        )
    finally:
        cleanup_sandbox(sb)


def _start_fake_llama(sb):
    """Launch a sleeper named `llama-server` inside the sandbox.

    Returns (path, Popen). On recent macOS a plain copy of the platform binary
    /bin/sleep is SIGKILLed on exec, so if the first launch dies we ad-hoc
    re-sign the copy with codesign and launch it again.
    """
    llama_path = os.path.join(sb.tmp, "llama-server")
    # copyfile + chmod (copy2 fails on macOS: copystat tries chflags, EPERM)
    shutil.copyfile("/bin/sleep", llama_path)
    os.chmod(llama_path, 0o755)
    proc = sb.spawn([llama_path, "300"])
    time.sleep(0.25)
    if proc.poll() is not None:
        try:
            subprocess.run(
                ["codesign", "--force", "--sign", "-", llama_path],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=30,
            )
        except Exception:
            pass
        proc = sb.spawn([llama_path, "300"])
        time.sleep(0.25)
    return llama_path, proc


def _make_sleeper(sb, name):
    """Compile a pause-loop binary with an exact basename (arbitrary argv support)."""
    path = os.path.join(sb.tmp, name)
    src = "#include <unistd.h>\nint main(void) { for (;;) pause(); }\n"
    res = subprocess.run(
        ["cc", "-O0", "-x", "c", "-", "-o", path],
        input=src, text=True, capture_output=True, timeout=30,
    )
    if res.returncode != 0:
        raise RuntimeError("cc failed building %s: %s" % (name, res.stderr[:300]))
    os.chmod(path, 0o755)
    return path


def scenario_2(chk, sb):
    """on: pauses jobs, stops colima, kills llama-server and Splash, writes state."""
    # Start fake colima running and launch fake llama-server, Splash server and engine.
    if not sb.colima_running():
        with open(sb.colima_flag, "w") as f:
            f.write("")
    _llama_path, llama = _start_fake_llama(sb)
    chk.require(
        llama.poll() is None,
        "llama-server test process is running before `on`",
        "pid=%d returncode=%r" % (llama.pid, llama.poll()),
    )
    splash_engine_path = _make_sleeper(sb, "splash")
    splash_server_path = _make_sleeper(sb, "python3")
    splash_engine = sb.spawn([splash_engine_path, "serve-native", os.path.join(sb.tmp, "model")])
    splash_server = sb.spawn([
        splash_server_path, "-u", "-P", "-m", "server.server", os.path.join(sb.tmp, "model"),
        "--model", "m", "--binary", splash_engine_path, "--port", "8099",
        "--serve-record", os.path.join(sb.tmp, "serve.json"),
    ])
    time.sleep(0.25)
    chk.require(
        splash_engine.poll() is None and splash_server.poll() is None,
        "fake Splash engine and server are running before `on`",
        "engine=%r server=%r" % (splash_engine.poll(), splash_server.poll()),
    )
    pre = run_cli(sb, ["status"], timeout=15)
    chk.require(pre.rc == 0, "`status` exits 0 before `on`", pre.describe())
    chk.check(
        "loaded models: 2 local model runner(s)" in pre.out,
        "status counts fake llama-server + Splash engine (not the Splash server wrapper)",
        pre.describe(),
    )

    _require_no_host_models(chk, sb)
    res = run_cli(sb, ["on"], timeout=25)
    chk.require(res.rc == 0, "`game-mode on` exits 0", res.describe())
    chk.check(
        "unload models: ok (3 killed)" in res.out,
        "`on` unloads llama-server + Splash server + Splash engine",
        res.describe(),
    )

    jm = sb.job_map()
    for jid in ("j1", "j2", "j3"):
        chk.check(
            is_paused(jm.get(jid)),
            "%s paused after `on` (enabled=false, state=paused)" % jid,
            jm.get(jid),
        )
    j4 = jm.get("j4")
    chk.check(
        isinstance(j4, dict)
        and j4.get("enabled") is False
        and j4.get("state") == "paused"
        and j4.get("paused_at") == J4_PAUSED_AT,
        "j4 (manually disabled) untouched by `on`: disabled, paused, paused_at unchanged",
        j4,
    )

    state = sb.read_state()
    chk.require(state is not None, "state/game-mode.json exists after `on`", res.describe())
    chk.check(state.get("on") is True, "state.on is true", state)
    chk.check(
        sorted(state_paused_ids(state)) == ["j1", "j2", "j3"],
        "state.paused_jobs lists exactly j1,j2,j3",
        state,
    )
    chk.check(
        state_paused_pairs(state)
        == {
            ("j1", "daily-backup"),
            ("j2", "model-refresh"),
            ("j3", "weekly-digest"),
        },
        "state.paused_jobs has correct id/name pairs",
        state,
    )
    chk.check(
        state.get("colima_stopped") is True,
        "state.colima_stopped is true (fake colima was running before `on`)",
        state,
    )
    chk.check(bool(state.get("since")), "state.since is set", state)
    chk.check(not sb.colima_running(), "fake colima.running removed after `on`")

    for label, proc in (("llama-server", llama), ("Splash engine", splash_engine),
                        ("Splash server", splash_server)):
        ok, msg = wait_until(
            lambda proc=proc: proc.poll() is not None,
            3.0,
            0.05,
            "%s (pid %d) killed" % (label, proc.pid),
        )
        chk.check(
            ok,
            "%s process killed within 3s of `on`" % label,
            msg or ("returncode=%r" % proc.returncode),
        )

    pause_ids = set(jid for _ts, jid in sb.pauses())
    chk.check(
        {"j1", "j2", "j3"} <= pause_ids,
        "fake hermes received `cron pause` for j1,j2,j3",
        sb.calls(),
    )

    st = run_cli(sb, ["status"], timeout=15)
    chk.check(st.rc == 0, "`status` exits 0 in game mode", st.describe())
    chk.check(
        "mode: game mode ON" in st.out,
        "status shows 'mode: game mode ON'",
        st.describe(),
    )
    for line in (
        "paused: daily-backup (j1)",
        "paused: model-refresh (j2)",
        "paused: weekly-digest (j3)",
    ):
        chk.check(line in st.out, "status shows '%s'" % line, st.describe())
    chk.check("colima: stopped" in st.out.lower(), "status shows 'colima: stopped'", st.describe())
    chk.check(
        "restore queue: none" in st.out.lower(),
        "status shows 'restore queue: none'",
        st.describe(),
    )


def scenario_3(chk, sb):
    """Idempotent on while already on."""
    chk.require(os.path.exists(sb.state_file), "precondition: game mode is on (state exists)")
    jobs_before = read_json(sb.jobs_path)
    state_before = sb.read_state()

    res = run_cli(sb, ["on"], timeout=20)
    chk.check(res.rc == 0, "second `on` exits 0", res.describe())
    chk.check("already on" in res.text.lower(), "second `on` prints 'already on'", res.describe())
    jobs_after = read_json(sb.jobs_path)
    chk.check(
        jobs_after == jobs_before,
        "jobs.json unchanged by second `on`",
        "before=%s after=%s" % (json.dumps(jobs_before), json.dumps(jobs_after)),
    )
    chk.check(
        sb.read_state() == state_before,
        "state/game-mode.json unchanged by second `on`",
        "before=%s after=%s" % (state_before, sb.read_state()),
    )


def scenario_4(chk, sb):
    """Adaptive guard pauses newly added enabled jobs, ignores disabled ones."""
    chk.require(os.path.exists(sb.state_file), "precondition: game mode is on")
    j5 = make_job("j5", "new-job", True)
    j6 = make_job("j6", "new-disabled-job", False, paused_at=J6_PAUSED_AT)
    sb.append_jobs([j5, j6])

    ok, msg = wait_until(
        lambda: is_paused(sb.job_map().get("j5")),
        8.0,
        0.1,
        "guard pauses newly added enabled job j5",
    )
    chk.check(ok, "guard paused newly added enabled job j5 within 8s", msg)
    ok2, msg2 = wait_until(
        lambda: "j5" in state_paused_ids(sb.read_state() or {}),
        3.0,
        0.1,
        "j5 recorded in state.paused_jobs",
    )
    chk.check(ok2, "j5 appended to state.paused_jobs", msg2)

    # Give the guard extra time to (incorrectly) touch j6 / j4 before checking.
    time.sleep(0.6)
    jm = sb.job_map()
    j6_now = jm.get("j6")
    state = sb.read_state() or {}
    ids = state_paused_ids(state)
    chk.check(
        isinstance(j6_now, dict)
        and j6_now.get("enabled") is False
        and j6_now.get("state") == "paused"
        and j6_now.get("paused_at") == J6_PAUSED_AT,
        "newly added disabled j6 stays disabled with paused_at unchanged",
        j6_now,
    )
    chk.check("j6" not in ids, "j6 NOT in state.paused_jobs", state)
    chk.check("j4" not in ids, "manually disabled j4 NOT in state.paused_jobs", state)
    chk.check(
        sorted(ids) == ["j1", "j2", "j3", "j5"],
        "state.paused_jobs is exactly j1,j2,j3,j5",
        state,
    )
    chk.check(
        all(is_paused(jm.get(x)) for x in ("j1", "j2", "j3", "j5")),
        "j1,j2,j3,j5 all paused after guard activity",
        jm,
    )
    chk.check(
        "j5" in [jid for _ts, jid in sb.pauses()],
        "guard paused j5 via fake hermes (`cron pause j5`)",
        sb.calls(),
    )


def scenario_5(chk, sb):
    """off (default): staggered restore queue + worker, colima restarted."""
    chk.require(os.path.exists(sb.state_file), "precondition: game mode is on after scenario 4")
    jm = sb.job_map()
    chk.require(
        all(is_paused(jm.get(x)) for x in ("j1", "j2", "j3", "j5")),
        "precondition: j1,j2,j3,j5 paused before `off`",
        jm,
    )
    chk.require(not sb.colima_running(), "precondition: fake colima stopped before `off`")

    calls_before = len(sb.calls())
    t_off = time.time()
    res = run_cli(sb, ["off"], timeout=20)
    wall = time.time() - t_off
    chk.check(res.rc == 0, "`game-mode off` exits 0", res.describe())
    chk.check(wall < 5.0, "`off` returns quickly (<5s)", "wall=%.2fs" % wall)
    chk.check(
        not os.path.exists(sb.state_file),
        "state/game-mode.json removed right after `off`",
    )
    chk.require(
        os.path.exists(sb.queue_file),
        "state/game-mode-restore.json exists right after `off`",
        "state dir: %s" % os.listdir(sb.state_dir),
    )
    queue = sb.read_queue()
    qids = queue_pending_ids(queue)
    chk.check(
        sorted(qids) == ["j1", "j2", "j3", "j5"],
        "restore queue pending ids are j1,j2,j3,j5",
        queue,
    )
    chk.check("j4" not in qids, "restore queue does not include manually disabled j4", queue)
    dues = queue_dues(queue)
    if len(dues) == 4:
        chk.check(
            all(dues[i] < dues[i + 1] for i in range(3)),
            "restore queue dues strictly increase (staggered)",
            dues,
        )
        chk.check(
            dues[-1] - dues[0] >= 2.0,
            "restore queue due spread reflects stagger (expect ~3s for 4 jobs)",
            dues,
        )

    def drained():
        jm_now = sb.job_map()
        return (
            all(is_active(jm_now.get(x)) for x in ("j1", "j2", "j3", "j5"))
            and not os.path.exists(sb.queue_file)
            and not os.path.exists(sb.state_file)
            and sb.colima_running()
        )

    ok, msg = wait_until(
        drained, 15.0, 0.15, "worker resumes all jobs, removes queue, starts colima"
    )
    jm2 = sb.job_map()
    chk.check(
        ok,
        "restore worker resumed j1,j2,j3,j5, removed queue, restarted colima within 15s",
        "%s | jobs=%s | queue_exists=%s | state_exists=%s | colima_running=%s"
        % (
            msg,
            {k: (v.get("enabled"), v.get("state")) for k, v in jm2.items()},
            os.path.exists(sb.queue_file),
            os.path.exists(sb.state_file),
            sb.colima_running(),
        ),
    )
    for jid in ("j1", "j2", "j3", "j5"):
        chk.check(
            is_active(jm2.get(jid)),
            "%s enabled=true state=scheduled after restore" % jid,
            jm2.get(jid),
        )
        chk.check(
            isinstance(jm2.get(jid), dict) and jm2.get(jid).get("paused_at") is None,
            "%s paused_at is null after restore" % jid,
            jm2.get(jid),
        )
    j4 = jm2.get("j4")
    chk.check(
        isinstance(j4, dict)
        and j4.get("enabled") is False
        and j4.get("state") == "paused"
        and j4.get("paused_at") == J4_PAUSED_AT,
        "j4 still manually disabled and untouched after restore",
        j4,
    )
    restore_log = read_text(sb.restore_log)
    chk.check(
        restore_log is not None and "resume" in restore_log.lower(),
        "restore log exists and mentions resume",
        restore_log,
    )

    new_calls = sb.calls()[calls_before:]
    resumes = [
        (ts, argv[2])
        for ts, argv in new_calls
        if len(argv) >= 3 and argv[0] == "cron" and argv[1] == "resume"
    ]
    rids = [jid for _ts, jid in resumes]
    chk.check(len(resumes) == 4, "exactly 4 `cron resume` calls recorded", new_calls)
    chk.check(sorted(rids) == ["j1", "j2", "j3", "j5"], "resume calls cover j1,j2,j3,j5", rids)
    chk.check("j4" not in rids, "no resume call for manually disabled j4", rids)
    if resumes:
        ts_list = [ts for ts, _jid in resumes]
        chk.check(ts_list == sorted(ts_list), "resume calls are chronological", ts_list)
        chk.check(
            resumes[0][0] - t_off >= 0.5,
            "first resume fired >= 0.5s after `off` started",
            "delta=%.2fs" % (resumes[0][0] - t_off),
        )
        if len(resumes) >= 2:
            spread = resumes[-1][0] - resumes[0][0]
            chk.check(
                spread >= 2.0,
                "stagger observed: last resume >= 2.0s after first (base 1s, 4 jobs)",
                "spread=%.2fs timestamps=%s" % (spread, ["%.3f" % t for t in ts_list]),
            )


def run_chain_2_to_5(runner):
    """Scenarios 2-5 share one sandbox: on -> on again -> guard -> off."""
    names = [
        "2. on: pauses j1-j3, stops colima, kills llama-server, writes state",
        "3. idempotent on while already on",
        "4. adaptive guard pauses new enabled j5, ignores disabled j6",
        "5. off default: staggered restore queue/worker, colima restarted",
    ]
    try:
        sb = Sandbox(runner.binary, default_jobs(), colima_running=True, stagger=1)
    except Exception as exc:
        for name in names:
            runner.record_fail(name, "sandbox setup failed: %r" % (exc,))
        return
    try:
        runner.run(names[0], lambda c: scenario_2(c, sb))
        runner.run(names[1], lambda c: scenario_3(c, sb))
        runner.run(names[2], lambda c: scenario_4(c, sb))
        runner.run(names[3], lambda c: scenario_5(c, sb))
    finally:
        cleanup_sandbox(sb)


def scenario_6(chk, binary):
    """off --now: fast immediate restore."""
    sb = Sandbox(binary, default_jobs(), colima_running=True, stagger=1)
    try:
        _require_no_host_models(chk)
        res_on = run_cli(sb, ["on"], timeout=25)
        chk.require(res_on.rc == 0, "`on` exits 0", res_on.describe())
        chk.require(not sb.colima_running(), "fake colima stopped by `on`", read_text(sb.colima_log))
        chk.require(
            all(is_paused(sb.job_map().get(x)) for x in ("j1", "j2", "j3")),
            "j1,j2,j3 paused after `on`",
            sb.jobs(),
        )

        t0 = time.time()
        res = run_cli(sb, ["off", "--now"], timeout=20)
        wall = time.time() - t0
        chk.check(res.rc == 0, "`off --now` exits 0", res.describe())
        chk.check(wall < 3.0, "`off --now` returns in <3s", "wall=%.2fs" % wall)
        jm = sb.job_map()
        for jid in ("j1", "j2", "j3"):
            chk.check(
                is_active(jm.get(jid)),
                "%s immediately enabled=true state=scheduled after `off --now`" % jid,
                jm.get(jid),
            )
        j4 = jm.get("j4")
        chk.check(
            isinstance(j4, dict)
            and j4.get("enabled") is False
            and j4.get("state") == "paused"
            and j4.get("paused_at") == J4_PAUSED_AT,
            "j4 untouched by `off --now`",
            j4,
        )
        chk.check(not os.path.exists(sb.state_file), "state/game-mode.json removed by `off --now`")
        chk.check(not os.path.exists(sb.queue_file), "restore queue absent after `off --now`")
        ok, msg = wait_until(sb.colima_running, 2.0, 0.05, "fake colima restarted")
        chk.check(ok, "colima restarted in background after `off --now`", msg)
        resumes = sb.resumes()
        chk.check(
            sorted(jid for _ts, jid in resumes) == ["j1", "j2", "j3"],
            "exactly 3 `cron resume` calls (j1,j2,j3 only)",
            sb.calls(),
        )
    finally:
        cleanup_sandbox(sb)


def scenario_7(chk, binary):
    """Protect list: protected jobs are never paused or resumed by game mode."""
    sb = Sandbox(binary, default_jobs(), colima_running=True, stagger=1)
    try:
        atomic_write_json(
            sb.protect_file,
            {"protected_ids": ["j2"], "protected_names": ["model-refresh"]},
        )
        _require_no_host_models(chk)
        res_on = run_cli(sb, ["on"], timeout=25)
        chk.require(res_on.rc == 0, "`on` exits 0 with protect list", res_on.describe())

        jm = sb.job_map()
        j2 = jm.get("j2")
        chk.check(
            isinstance(j2, dict) and j2.get("enabled") is True and j2.get("state") == "scheduled",
            "protected j2 still enabled/scheduled after `on`",
            j2,
        )
        for jid in ("j1", "j3"):
            chk.check(is_paused(jm.get(jid)), "%s paused after `on`" % jid, jm.get(jid))

        state = sb.read_state()
        chk.require(state is not None, "state/game-mode.json exists after `on`")
        ids = state_paused_ids(state)
        chk.check(
            sorted(ids) == ["j1", "j3"],
            "state.paused_jobs is exactly j1,j3 (j2 protected)",
            state,
        )
        pause_ids = [jid for _ts, jid in sb.pauses()]
        chk.check("j2" not in pause_ids, "no `cron pause j2` call for protected job", pause_ids)

        st = run_cli(sb, ["status"], timeout=15)
        chk.check(
            "paused: daily-backup (j1)" in st.out
            and "paused: weekly-digest (j3)" in st.out,
            "status lists j1 and j3 as paused",
            st.describe(),
        )
        chk.check(
            "paused: model-refresh" not in st.out,
            "status does not list protected j2 as paused",
            st.describe(),
        )

        res_off = run_cli(sb, ["off", "--now"], timeout=20)
        chk.check(res_off.rc == 0, "`off --now` exits 0", res_off.describe())
        jm = sb.job_map()
        chk.check(
            all(is_active(jm.get(x)) for x in ("j1", "j2", "j3")),
            "all j1,j2,j3 enabled=true state=scheduled after `off --now`",
            jm,
        )
        chk.check(not os.path.exists(sb.state_file), "state removed after `off --now`")
        chk.check(not os.path.exists(sb.queue_file), "queue absent after `off --now`")
        chk.check(
            all(jid != "j2" for _ts, jid in sb.resumes()),
            "j2 never received a `cron resume` call (it was never paused)",
            sb.calls(),
        )
    finally:
        cleanup_sandbox(sb)


def scenario_8(chk, binary):
    """off --now flushes a pending restore queue when game mode is already off."""
    jobs = [
        make_job("j1", "daily-backup", True),
        make_job("j2", "model-refresh", True),
    ]
    sb = Sandbox(binary, jobs, colima_running=False, stagger=1)
    try:
        _require_no_host_models(chk)
        res_on = run_cli(sb, ["on"], timeout=25)
        chk.require(res_on.rc == 0, "`on` exits 0", res_on.describe())
        chk.require(
            all(is_paused(sb.job_map().get(x)) for x in ("j1", "j2")),
            "j1,j2 paused after `on`",
            sb.jobs(),
        )

        res_off = run_cli(sb, ["off"], timeout=20)
        chk.require(res_off.rc == 0, "`off` (staggered) exits 0", res_off.describe())
        chk.require(
            os.path.exists(sb.queue_file) or all(is_active(sb.job_map().get(x)) for x in ("j1", "j2")),
            "queue exists after `off` (or worker already finished)",
            os.listdir(sb.state_dir),
        )

        res_now = run_cli(sb, ["off", "--now"], timeout=20)
        chk.check(
            res_now.rc == 0,
            "`off --now` with pending queue (no state file) exits 0",
            res_now.describe(),
        )

        def flushed():
            jm_now = sb.job_map()
            return (
                all(is_active(jm_now.get(x)) for x in ("j1", "j2"))
                and not os.path.exists(sb.queue_file)
                and not os.path.exists(sb.state_file)
            )

        ok, msg = wait_until(flushed, 5.0, 0.1, "pending queue flushed, both jobs active")
        chk.check(ok, "pending queue flushed by `off --now` within 5s", msg)
        jm = sb.job_map()
        for jid in ("j1", "j2"):
            chk.check(
                is_active(jm.get(jid)),
                "%s enabled=true state=scheduled after flush" % jid,
                jm.get(jid),
            )
        chk.check(not os.path.exists(sb.state_file), "state absent after flush")
        chk.check(not os.path.exists(sb.queue_file), "queue absent after flush")
        chk.check(
            sorted(jid for _ts, jid in sb.resumes()) == ["j1", "j2"],
            "exactly 2 `cron resume` calls (no duplicates, no stale worker)",
            sb.calls(),
        )
    finally:
        cleanup_sandbox(sb)


def scenario_9(chk, binary):
    """on --dry-run: plan only, no mutation."""
    jobs = [
        make_job("j1", "daily-backup", True),
        make_job("j2", "model-refresh", True),
    ]
    sb = Sandbox(binary, jobs, colima_running=True, stagger=1)
    try:
        with open(sb.jobs_path, "rb") as f:
            jobs_before_bytes = f.read()
        jobs_before = read_json(sb.jobs_path)

        res = run_cli(sb, ["on", "--dry-run"], timeout=20)
        chk.check(res.rc == 0, "`on --dry-run` exits 0", res.describe())
        chk.check("plan" in res.text.lower(), "dry-run output contains 'plan'", res.describe())

        with open(sb.jobs_path, "rb") as f:
            jobs_after_bytes = f.read()
        jobs_after = read_json(sb.jobs_path)
        chk.check(
            jobs_after == jobs_before,
            "jobs.json structurally unchanged by `on --dry-run`",
            "before=%s after=%s" % (json.dumps(jobs_before), json.dumps(jobs_after)),
        )
        if jobs_after_bytes != jobs_before_bytes:
            print("    (note: jobs.json bytes changed but structure is equal)")
        chk.check(not os.path.exists(sb.state_file), "no state/game-mode.json created by --dry-run")
        chk.check(not os.path.exists(sb.queue_file), "no restore queue created by --dry-run")
        calls = sb.calls()
        mutations = [
            argv
            for _ts, argv in calls
            if len(argv) >= 2 and argv[0] == "cron" and argv[1] in ("pause", "resume")
        ]
        chk.check(
            not mutations,
            "no `cron pause`/`cron resume` calls to fake hermes during --dry-run",
            calls,
        )
        chk.check(
            all(j.get("enabled") is True for j in sb.jobs()),
            "all jobs still enabled after --dry-run",
            sb.jobs(),
        )
        chk.check(sb.colima_running(), "fake colima still running after --dry-run")
    finally:
        cleanup_sandbox(sb)


def scenario_10(chk, binary):
    """Idempotent off with nothing on."""
    sb = Sandbox(binary, default_jobs(), colima_running=False, stagger=1)
    try:
        before = read_json(sb.jobs_path)
        res = run_cli(sb, ["off"], timeout=15)
        chk.check(res.rc == 0, "`off` with nothing on exits 0", res.describe())
        chk.check(not os.path.exists(sb.state_file), "no state file created")
        chk.check(not os.path.exists(sb.queue_file), "no restore queue created")
        chk.check(read_json(sb.jobs_path) == before, "jobs.json unchanged by no-op `off`", sb.jobs())
        chk.check(not sb.resumes(), "no resume calls made by no-op `off`", sb.calls())
    finally:
        cleanup_sandbox(sb)


def scenario_11(chk, binary):
    """Unknown flag exits 2."""
    sb = Sandbox(binary, default_jobs(), colima_running=False, stagger=1)
    try:
        before = read_json(sb.jobs_path)
        res = run_cli(sb, ["on", "--bogus"], timeout=15)
        chk.check(res.rc == 2, "`game-mode on --bogus` exits 2", res.describe())
        chk.check(not os.path.exists(sb.state_file), "no state file created by rejected invocation")
        chk.check(
            read_json(sb.jobs_path) == before,
            "jobs.json unchanged by rejected invocation",
            sb.jobs(),
        )
    finally:
        cleanup_sandbox(sb)


def scenario_12(chk, binary):
    """--version."""
    sb = Sandbox(binary, default_jobs(), colima_running=False, stagger=1)
    try:
        res = run_cli(sb, ["--version"], timeout=15)
        chk.check(res.rc == 0, "`--version` exits 0", res.describe())
        chk.check("1.4.3" in res.text, "`--version` output contains '1.4.3'", res.describe())
    finally:
        cleanup_sandbox(sb)


def scenario_13(chk, binary):
    """Custom agent catalog: task hook pause/resume + optional graceful CLI quit."""
    sb = Sandbox(binary, default_jobs(), colima_running=False, stagger=1)
    try:
        hook = os.path.join(sb.tmp, "hook.sh")
        hook_log = os.path.join(sb.tmp, "hook.log")
        with open(hook, "w") as f:
            f.write('#!/bin/sh\necho "$@" >> "%s"\nexit 0\n' % hook_log)
        os.chmod(hook, 0o755)
        agents = {
            "version": 1,
            "replace_builtin": True,
            "providers": [
                {"id": "demo", "name": "Demo Agent", "kind": "scheduler",
                 "commands": [hook], "pause": [hook, "pause"], "resume": [hook, "resume"]},
                {"id": "demoagent", "name": "DemoAgent", "kind": "cli",
                 "commands": ["demoagent"], "processes": ["demoagent"]},
            ],
        }
        atomic_write_json(os.path.join(sb.state_dir, "game-mode-agents.json"), agents)
        atomic_write_json(os.path.join(sb.state_dir, "game-console-settings.json"), {
            "pauseCron": True, "unloadModels": False, "stopColima": False,
            "quitAgentApps": True, "staggeredRestore": False, "language": "en",
        })
        sleeper = _make_sleeper(sb, "demoagent")
        agent_proc = sb.spawn([sleeper])
        time.sleep(0.25)
        chk.require(agent_proc.poll() is None, "fake CLI agent is running before `on`")

        res = run_cli(sb, ["on"], timeout=25)
        chk.require(res.rc == 0, "`game-mode on` with custom catalog exits 0", res.describe())
        chk.check("pause Demo Agent (provider:demo)" in res.out,
                  "custom provider task hook ran pause", res.describe())
        chk.check("quit local agents: 0 app(s), 1 process(es)" in res.out,
                  "optional graceful quit targeted the fake CLI agent", res.describe())
        chk.check("quit demoagent (pid" in res.out, "graceful quit logged the CLI pid", res.describe())
        ok, msg = wait_until(lambda: agent_proc.poll() is not None, 3.0, 0.05, "fake CLI agent quit")
        chk.check(ok, "graceful quit terminated the fake CLI agent", msg)
        try:
            with open(hook_log) as f:
                log_text = f.read()
        except OSError:
            log_text = ""
        chk.check(log_text.strip() == "pause", "provider hook log contains pause", log_text)
        state = sb.read_state() or {}
        chk.check(any(p.get("id") == "provider:demo" for p in state.get("paused_jobs", [])),
                  "state records provider:demo as paused", state)
        st = run_cli(sb, ["status"], timeout=15)
        chk.check("paused: Demo Agent (provider:demo)" in st.out,
                  "status lists the paused custom provider", st.describe())
        resumed_jobs_before = sb.job_map()

        off = run_cli(sb, ["off", "--now"], timeout=25)
        chk.require(off.rc == 0, "`off --now` restores custom hook", off.describe())
        with open(hook_log) as f:
            log_text = f.read()
        chk.check(log_text.strip() == "pause\nresume", "provider hook log contains pause then resume", log_text)
        chk.check(not os.path.exists(sb.state_file), "state cleared after provider restore")
        chk.check(sb.job_map().get("j1", {}).get("enabled") is True,
                  "Hermes jobs restored alongside provider", resumed_jobs_before.get("j1"))
    finally:
        cleanup_sandbox(sb)


def scenario_14(chk, binary):
    """Hermes launchd gateway: bootout keeps it offline during game mode; bootstrap on off."""
    sb = Sandbox(binary, default_jobs(), colima_running=False, stagger=1)
    try:
        label = "com.gameconsole.testgateway"
        plist = os.path.join(sb.tmp, label + ".plist")
        with open(plist, "w") as f:
            f.write('<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
                    '<key>Label</key><string>%s</string></dict></plist>\n' % label)
        loaded = os.path.join(sb.tmp, "gateway.loaded")
        lc_log = os.path.join(sb.tmp, "launchctl.log")
        fake_lc = os.path.join(sb.bin_dir, "launchctl")
        sb._write_exec(fake_lc, (
            "#!/bin/sh\n"
            "STATE='%s'\nLOG='%s'\necho \"$@\" >> \"$LOG\"\n"
            "case \"${1:-}\" in\n"
            "  print) if [ -f \"$STATE\" ]; then echo loaded; exit 0; fi; "
            "echo 'Could not find service' >&2; exit 113 ;;\n"
            "  bootout) rm -f \"$STATE\"; exit 0 ;;\n"
            "  bootstrap) touch \"$STATE\"; exit 0 ;;\n"
            "esac\nexit 2\n" % (loaded, lc_log)
        ))
        with open(loaded, "w") as f:
            f.write("")
        atomic_write_json(os.path.join(sb.state_dir, "game-mode-agents.json"), {
            "version": 1, "replace_builtin": True, "providers": [],
        })
        atomic_write_json(os.path.join(sb.state_dir, "game-console-settings.json"), {
            "pauseCron": False, "unloadModels": False, "stopColima": False,
            "quitAgentApps": True, "staggeredRestore": False, "language": "en",
        })
        sb.env.update({
            "GAMECONSOLE_GATEWAY_PLIST": plist,
            "GAMECONSOLE_GATEWAY_LABEL": label,
            "GAMECONSOLE_LAUNCHCTL_BIN": fake_lc,
            "GAMECONSOLE_GATEWAY_TIMEOUT": "1",
        })

        dry = run_cli(sb, ["on", "--dry-run"], timeout=20)
        chk.require(dry.rc == 0, "gateway dry-run exits 0", dry.describe())
        chk.check("plan  suspend Hermes gateway (launchd)" in dry.out,
                  "dry-run plans the launchd gateway suspension", dry.describe())
        chk.check(os.path.exists(loaded), "dry-run leaves the fake gateway loaded", dry.describe())

        res = run_cli(sb, ["on"], timeout=25)
        chk.require(res.rc == 0, "`on` with launchd gateway exits 0", res.describe())
        chk.check("suspend Hermes gateway (launchd)" in res.out,
                  "`on` logs the launchd gateway suspension", res.describe())
        chk.check(not os.path.exists(loaded), "`on` unloads the fake gateway", res.describe())
        state = sb.read_state() or {}
        chk.check(state.get("hermes_gateway_suspended") is True,
                  "state records hermes_gateway_suspended", state)
        time.sleep(1.5)
        chk.check(not os.path.exists(loaded),
                  "fake gateway stays unloaded (no bootstrap during game mode)")
        st = run_cli(sb, ["status"], timeout=15)
        chk.check("Hermes gateway: suspended (launchd)" in st.out,
                  "status reports the suspended gateway", st.describe())

        off = run_cli(sb, ["off", "--now"], timeout=25)
        chk.require(off.rc == 0, "`off --now` restores the gateway", off.describe())
        chk.check("resume Hermes gateway (launchd)" in off.out,
                  "`off` logs the launchd gateway restore", off.describe())
        chk.check(os.path.exists(loaded), "`off` bootstraps the fake gateway again", off.describe())
        chk.check(not os.path.exists(sb.state_file), "state cleared after gateway restore")
        try:
            with open(lc_log) as f:
                log_text = f.read()
        except OSError:
            log_text = ""
        chk.check("bootout gui/" in log_text and label in log_text,
                  "fake launchctl received bootout for the gateway label", log_text)
        chk.check("bootstrap gui/" in log_text and plist in log_text,
                  "fake launchctl received bootstrap with the plist", log_text)
    finally:
        cleanup_sandbox(sb)


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def _executable(path):
    return os.path.isfile(path) and os.access(path, os.X_OK)


def resolve_binary(argv):
    if len(argv) == 2 and argv[1] in ("-h", "--help"):
        print("Usage: python3 sandbox_e2e.py [path-to-binary]")
        sys.exit(0)
    if len(argv) > 2:
        print("Usage: python3 sandbox_e2e.py [path-to-binary]", file=sys.stderr)
        sys.exit(2)
    if len(argv) == 2:
        given = os.path.abspath(os.path.expanduser(argv[1]))
        if _executable(given):
            return given
        print("ERROR: GameConsole binary not found or not executable: %s" % given, file=sys.stderr)
        print("Build the core first (swift build -c release or ./build.sh).", file=sys.stderr)
        sys.exit(2)
    for candidate in (DEFAULT_BUNDLED_BIN, DEFAULT_SWIFT_BIN):
        if _executable(candidate):
            return candidate
    print("ERROR: GameConsole binary not found.", file=sys.stderr)
    print("  checked: %s" % DEFAULT_BUNDLED_BIN, file=sys.stderr)
    print("  checked: %s" % DEFAULT_SWIFT_BIN, file=sys.stderr)
    print("Build the core first (e.g. `swift build -c release` or ./build.sh), then re-run,", file=sys.stderr)
    print("or pass the binary path: python3 sandbox_e2e.py /path/to/GameConsole", file=sys.stderr)
    sys.exit(2)


def main(argv):
    binary = resolve_binary(argv)
    print("GameConsole sandbox e2e")
    print("binary: %s" % binary)
    print("python: %s" % sys.version.split()[0])
    host_models = _host_model_pids()
    if host_models and os.environ.get("GAMECONSOLE_E2E_ALLOW_UNLOAD") != "1":
        print("")
        print("ERROR: local model processes are running on this host right now:")
        for pid, args in host_models[:5]:
            print("  %s %s" % (pid, args))
        print("Scenario 2 runs `game-mode on` for real and unloads llama-server / Splash.")
        print("Quit them first, or re-run with GAMECONSOLE_E2E_ALLOW_UNLOAD=1 deliberately.")
        raise SystemExit(2)
    print("")

    runner = Runner(binary)
    try:
        runner.run("1. status in normal mode", lambda c: scenario_1(c, binary))
        run_chain_2_to_5(runner)
        runner.run(
            "6. off --now: immediate restore + colima restart",
            lambda c: scenario_6(c, binary),
        )
        runner.run(
            "7. protect list: j2 protected, only j1/j3 paused",
            lambda c: scenario_7(c, binary),
        )
        runner.run(
            "8. off --now flushes pending queue when already off",
            lambda c: scenario_8(c, binary),
        )
        runner.run("9. on --dry-run: plan only, no mutation", lambda c: scenario_9(c, binary))
        runner.run("10. idempotent off with nothing on", lambda c: scenario_10(c, binary))
        runner.run("11. unknown flag exits 2", lambda c: scenario_11(c, binary))
        runner.run("12. --version prints 1.4.3", lambda c: scenario_12(c, binary))
        runner.run("13. custom agent hook + optional graceful quit",
                   lambda c: scenario_13(c, binary))
        runner.run("14. launchd Hermes gateway suspend/resume",
                   lambda c: scenario_14(c, binary))
    except KeyboardInterrupt:
        print("\nInterrupted.")
        return 130

    total = runner.passed + runner.failed
    print("")
    print("%d passed, %d failed" % (runner.passed, runner.failed))
    if runner.failed:
        print("Failed scenario(s):")
        for name, fails in runner.failures:
            first = fails[0].splitlines()[0] if fails else ""
            print("  - %s :: %s" % (name, first))
        print("RESULT: FAIL (%d/%d scenarios)" % (runner.failed, total))
        return 1
    print("RESULT: PASS (%d/%d scenarios)" % (runner.passed, total))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
