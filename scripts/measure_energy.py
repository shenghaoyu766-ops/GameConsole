#!/usr/bin/env python3
"""Measure CPU time, wakeups and memory footprint of a live macOS process.

Reads libproc's proc_pid_rusage(pid, RUSAGE_INFO_V2, ...) via ctypes before and
after a sleep window, then prints one JSON object:

    {"pid": ..., "seconds": ..., "cpu_seconds": ..., "cpu_pct": ...,
     "wakeups": ..., "wakeups_per_min": ..., "footprint_bytes": ...}

Usage:
    python3 measure_energy.py <pid> [seconds=300]

Notes:
  * ri_user_time / ri_system_time are cumulative CPU timestamps in mach
    absolute-time units. We convert with mach_timebase_info: on 1:1 timebase
    hosts (Intel) this is exactly the nanoseconds / 1e9 formula, while on Apple
    Silicon (timebase 125/3, 24 MHz) it yields true CPU seconds instead of a
    value 41.67x too small.
  * wakeups is the delta of (ri_pkg_idle_wkups + ri_interrupt_wkups).
  * footprint_bytes is ri_phys_footprint (the number Activity Monitor calls
    "Memory"), sampled after the window.
  * A KeyboardInterrupt still prints the measurement for the elapsed window.
"""

import ctypes
import ctypes.util
import json
import math
import os
import sys
import time

RUSAGE_INFO_V2 = 2


class RusageInfoV2(ctypes.Structure):
    """Exact layout of struct rusage_info_v2 from <libproc.h> (160 bytes)."""

    _fields_ = [
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
        ("ri_child_user_time", ctypes.c_uint64),
        ("ri_child_system_time", ctypes.c_uint64),
        ("ri_child_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_child_interrupt_wkups", ctypes.c_uint64),
        ("ri_child_pageins", ctypes.c_uint64),
        ("ri_child_elapsed_abstime", ctypes.c_uint64),
        ("ri_diskio_bytesread", ctypes.c_uint64),
        ("ri_diskio_byteswritten", ctypes.c_uint64),
    ]


_EXPECTED_SIZE = 16 + 18 * 8  # 16-byte uuid + 18 uint64 fields == 160 bytes

if ctypes.sizeof(RusageInfoV2) != _EXPECTED_SIZE:
    raise RuntimeError(
        "RusageInfoV2 layout mismatch: got %d bytes, expected %d"
        % (ctypes.sizeof(RusageInfoV2), _EXPECTED_SIZE)
    )

_LIBPROC = None
_NS_PER_TICK = None


class _MachTimebaseInfo(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


def ns_per_tick():
    """Nanoseconds per mach absolute-time tick (1.0 on Intel, 125/3 on Apple Silicon)."""
    global _NS_PER_TICK
    if _NS_PER_TICK is not None:
        return _NS_PER_TICK
    try:
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        info = _MachTimebaseInfo()
        rc = libc.mach_timebase_info(ctypes.byref(info))
        if rc == 0 and info.denom > 0 and info.numer > 0:
            _NS_PER_TICK = float(info.numer) / float(info.denom)
        else:
            _NS_PER_TICK = 1.0
    except (OSError, AttributeError):
        _NS_PER_TICK = 1.0
    return _NS_PER_TICK


def _load_libproc():
    """Load libproc and configure proc_pid_rusage. Raises RuntimeError on failure."""
    global _LIBPROC
    if _LIBPROC is not None:
        return _LIBPROC

    candidates = ["/usr/lib/libproc.dylib"]
    found = ctypes.util.find_library("proc")
    if found and found not in candidates:
        candidates.append(found)
    if "libproc.dylib" not in candidates:
        candidates.append("libproc.dylib")

    errors = []
    for candidate in candidates:
        try:
            lib = ctypes.CDLL(candidate, use_errno=True)
            fn = lib.proc_pid_rusage
            fn.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
            fn.restype = ctypes.c_int
            _LIBPROC = lib
            return lib
        except (OSError, AttributeError) as exc:
            errors.append("%s: %s" % (candidate, exc))

    raise RuntimeError("cannot load libproc (%s)" % "; ".join(errors))


def sample_rusage(pid):
    """Return raw rusage fields for pid. Raises OSError if the pid cannot be sampled."""
    lib = _load_libproc()
    buf = RusageInfoV2()
    ctypes.set_errno(0)
    rc = lib.proc_pid_rusage(int(pid), RUSAGE_INFO_V2, ctypes.byref(buf))
    if rc != 0:
        # proc_pid_rusage returns an errno value directly on failure.
        err = rc if rc > 0 else ctypes.get_errno()
        if err <= 0:
            err = 1
        raise OSError(
            err,
            "proc_pid_rusage(%d, RUSAGE_INFO_V2) failed: %s"
            % (pid, os.strerror(err)),
        )
    return {
        "user_ns": int(buf.ri_user_time),
        "system_ns": int(buf.ri_system_time),
        "pkg_idle_wkups": int(buf.ri_pkg_idle_wkups),
        "interrupt_wkups": int(buf.ri_interrupt_wkups),
        "pageins": int(buf.ri_pageins),
        "wired_size": int(buf.ri_wired_size),
        "resident_size": int(buf.ri_resident_size),
        "phys_footprint": int(buf.ri_phys_footprint),
    }


def measure_process(pid, seconds):
    """Sample pid before/after `seconds` and return the result dict."""
    pid = int(pid)
    seconds = float(seconds)
    if seconds < 0 or not math.isfinite(seconds):
        raise ValueError("seconds must be a finite number >= 0")

    # Validate the pid up front so a bad pid fails before we sleep.
    before = sample_rusage(pid)
    started = time.monotonic()
    try:
        time.sleep(seconds)
    except KeyboardInterrupt:
        pass
    elapsed = time.monotonic() - started
    after = sample_rusage(pid)

    if elapsed <= 0:
        elapsed = 1e-9

    cpu_before = before["user_ns"] + before["system_ns"]
    cpu_after = after["user_ns"] + after["system_ns"]
    # rusage timestamps are mach absolute-time ticks; ns_per_tick is 1.0 where
    # the kernel already reports nanoseconds (so this is delta / 1e9 there).
    cpu_seconds = (cpu_after - cpu_before) * ns_per_tick() / 1e9

    wkups_before = before["pkg_idle_wkups"] + before["interrupt_wkups"]
    wkups_after = after["pkg_idle_wkups"] + after["interrupt_wkups"]
    wakeups = wkups_after - wkups_before

    return {
        "pid": pid,
        "seconds": round(elapsed, 3),
        "cpu_seconds": round(cpu_seconds, 6),
        "cpu_pct": round(cpu_seconds / elapsed * 100.0, 3),
        "wakeups": int(wakeups),
        "wakeups_per_min": round(wakeups / elapsed * 60.0, 2),
        "footprint_bytes": int(after["phys_footprint"]),
    }


def _usage(stream):
    stream.write("Usage: python3 measure_energy.py <pid> [seconds=300]\n")


def main(argv):
    args = argv[1:]
    if args and args[0] in ("-h", "--help"):
        _usage(sys.stdout)
        return 0
    if len(args) < 1 or len(args) > 2:
        _usage(sys.stderr)
        return 2

    try:
        pid = int(args[0])
    except ValueError:
        sys.stderr.write("measure_energy: pid must be an integer, got %r\n" % args[0])
        return 2
    if pid <= 0:
        sys.stderr.write("measure_energy: pid must be positive, got %d\n" % pid)
        return 2

    seconds = 300.0
    if len(args) == 2:
        try:
            seconds = float(args[1])
        except ValueError:
            sys.stderr.write(
                "measure_energy: seconds must be a number, got %r\n" % args[1]
            )
            return 2
        if seconds < 0 or not math.isfinite(seconds):
            sys.stderr.write("measure_energy: seconds must be finite and >= 0\n")
            return 2

    try:
        result = measure_process(pid, seconds)
    except OSError as exc:
        sys.stderr.write("measure_energy: %s\n" % exc)
        return 1
    except RuntimeError as exc:
        sys.stderr.write("measure_energy: %s\n" % exc)
        return 1

    sys.stdout.write(json.dumps(result) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
