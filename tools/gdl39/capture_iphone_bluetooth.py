#!/usr/bin/env python3
"""
capture_iphone_bluetooth.py — record a connected iPhone's live Bluetooth HCI traffic to a file.

This is the PacketLogger-equivalent capture that works WITHOUT a Mac. It drives
`pymobiledevice3 btlogger`, which talks to Apple's on-device Bluetooth logging service over USB,
so you get every HCI packet (ACL / L2CAP / RFCOMM / iAP2) the phone's radio sees — including a
GDL 39 / Connext accessory link. Output is a Wireshark-openable pcapng (or Apple .pklg).

Typical use (capture a fresh FltPlan Go <-> GDL 39 connection so the subscription request is included):
    1) Turn the iPhone's Bluetooth OFF (disconnects the accessory).
    2) python capture_iphone_bluetooth.py -d 90          # start recording, runs 90 s
    3) Turn Bluetooth back ON and open FltPlan Go so it reconnects while recording.
    4) The .pcapng lands in ../../logs (or wherever -o points).

Run until you stop it instead of a fixed time:
    python capture_iphone_bluetooth.py                   # Ctrl+C to stop

PREREQUISITES
  * iPhone plugged in via USB, unlocked, and "Trust This Computer?" accepted.
  * Apple's usbmux service running (installed by the "Apple Devices" app or iTunes).
      - On Windows that service is Windows-side. You can run this with the Windows Python directly
        (`python.exe capture_iphone_bluetooth.py`), OR just run it from WSL (`./capture_iphone_bluetooth.py`)
        -- when launched in WSL without pymobiledevice3 here, it auto-re-runs itself under python.exe.
  * pymobiledevice3 installed in that Python:  python -m pip install --user pymobiledevice3
  * For full HCI detail, install Apple's "Bluetooth" logging profile on the phone
    (developer.apple.com/bug-reporting/profiles-and-logs/) and reboot. Capture works without it,
    but the profile makes the logging reliable.

No arguments are sent to the device other than starting/stopping logging — nothing is written to it.
"""
import argparse
import datetime as _dt
import os
import signal
import subprocess
import sys
import time


def _have_pymobiledevice3() -> bool:
    try:
        import pymobiledevice3  # noqa: F401
        return True
    except Exception:
        return False


def _is_wsl() -> bool:
    if os.environ.get("WSL_DISTRO_NAME"):
        return True
    try:
        with open("/proc/version") as f:
            return "microsoft" in f.read().lower()
    except Exception:
        return False


def _reexec_under_windows_python(argv) -> "int | None":
    """Run-from-WSL support. btlogger needs Apple's usbmux, which on Windows is a Windows-side service
    WSL can't reach; so when we're in WSL and pymobiledevice3 isn't importable here, transparently
    re-launch THIS script under the Windows Python (python.exe), which can reach it. Returns the child's
    exit code, or None if re-exec isn't possible (the caller then prints the normal install hint)."""
    if os.environ.get("_IPHONE_CAP_REEXEC"):          # already delegated once -- never loop
        return None
    if not _is_wsl():
        return None
    import shutil
    winpy = shutil.which("python.exe")
    if not winpy:
        return None
    # This script lives on a Windows-visible path (/mnt/c/...). Convert it so python.exe can open it.
    script = os.path.abspath(__file__)
    try:
        winscript = subprocess.run(["wslpath", "-w", script],
                                   capture_output=True, text=True, check=True).stdout.strip()
    except Exception:
        if script.startswith("/mnt/") and len(script) > 6 and script[6] == "/":
            winscript = script[5].upper() + ":" + script[6:].replace("/", "\\")
        else:
            return None
    print("[*] WSL detected, pymobiledevice3 not in this Python -> re-running under Windows Python:\n"
          f"      {winpy} {winscript} {' '.join(argv)}", file=sys.stderr)
    env = dict(os.environ, _IPHONE_CAP_REEXEC="1")
    try:
        return subprocess.run([winpy, winscript, *argv], env=env).returncode
    except Exception as e:
        print(f"error: could not launch Windows Python ({winpy}): {e}", file=sys.stderr)
        return None


def _run_module(args, **kw):
    """Run `python -m pymobiledevice3 ...` with the same interpreter running this script."""
    return subprocess.run([sys.executable, "-m", "pymobiledevice3", *args], **kw)


def list_devices() -> int:
    try:
        r = _run_module(["usbmux", "list"], capture_output=True, text=True)
    except FileNotFoundError:
        print("error: could not launch pymobiledevice3", file=sys.stderr)
        return 2
    sys.stdout.write(r.stdout or "")
    sys.stderr.write(r.stderr or "")
    return r.returncode


def capture(out_path: str, fmt: str, duration: int, udid: str | None) -> int:
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)

    cmd = [sys.executable, "-m", "pymobiledevice3", "btlogger", out_path, "-f", fmt]
    if udid:
        cmd += ["--udid", udid]

    print(f"capturing -> {out_path}  (format={fmt}, "
          + (f"duration={duration}s)" if duration > 0 else "until Ctrl+C)"))

    creationflags = 0
    if os.name == "nt":
        creationflags = subprocess.CREATE_NEW_PROCESS_GROUP  # lets us send Ctrl+Break to flush

    proc = subprocess.Popen(cmd, creationflags=creationflags)

    try:
        if duration > 0:
            # Let it run, then ask btlogger to stop gracefully so the trailer is flushed.
            time.sleep(duration)
            _stop(proc)
        else:
            proc.wait()  # user presses Ctrl+C
    except KeyboardInterrupt:
        _stop(proc)

    rc = proc.wait()
    _report(out_path)
    # btlogger exits non-zero when interrupted by design; treat a produced file as success.
    return 0 if os.path.exists(out_path) and os.path.getsize(out_path) > 0 else (rc or 1)


def _stop(proc: subprocess.Popen) -> None:
    """Stop btlogger as gently as the platform allows, so the capture file is finalized."""
    try:
        if os.name == "nt":
            proc.send_signal(signal.CTRL_BREAK_EVENT)
        else:
            proc.send_signal(signal.SIGINT)
    except Exception:
        pass
    try:
        proc.wait(timeout=8)
    except Exception:
        proc.terminate()


def _report(out_path: str) -> None:
    if not os.path.exists(out_path):
        print("warning: no capture file was produced", file=sys.stderr)
        return
    size = os.path.getsize(out_path)
    pkts, linktype = _pcapng_summary(out_path)
    detail = f", {pkts} HCI packets, linktype={linktype}" if pkts is not None else ""
    print(f"done: {out_path}  ({size} bytes{detail})")


def _pcapng_summary(path: str):
    """Best-effort packet/linktype count for a pcapng (returns (None, None) for .pklg or on error)."""
    import struct
    try:
        d = open(path, "rb").read()
    except Exception:
        return None, None
    if d[:4] != b"\x0a\x0d\x0d\x0a":  # not pcapng (e.g. PacketLogger .pklg)
        return None, None
    i = 0
    epb = 0
    linktype = None
    while i + 8 <= len(d):
        btype, blen = struct.unpack_from("<II", d, i)
        if blen < 12 or i + blen > len(d):
            break
        if btype == 0x00000001:       # Interface Description Block
            linktype = struct.unpack_from("<H", d, i + 8)[0]
        elif btype == 0x00000006:     # Enhanced Packet Block
            epb += 1
        i += blen
    names = {187: "BLUETOOTH_HCI_H4", 201: "BLUETOOTH_HCI_H4_WITH_PHDR"}
    return epb, names.get(linktype, linktype)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        description="Record a connected iPhone's live Bluetooth HCI traffic to a pcapng/pklg file.")
    here = os.path.dirname(os.path.abspath(__file__))
    default_dir = os.path.normpath(os.path.join(here, "..", "..", "logs"))
    stamp = _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    ap.add_argument("-o", "--output",
                    help="output file (default: <repo>/logs/iphone-bt-<timestamp>.pcapng)")
    ap.add_argument("-f", "--format", choices=["pcapng", "packetlogger"], default="pcapng",
                    help="pcapng for Wireshark (default) or packetlogger (.pklg)")
    ap.add_argument("-d", "--duration", type=int, default=0,
                    help="seconds to record, then stop automatically (0 = until Ctrl+C)")
    ap.add_argument("--udid", help="target a specific device UDID (default: the only one attached)")
    ap.add_argument("--list", action="store_true", help="list attached devices and exit")
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    args = ap.parse_args(argv)

    if not _have_pymobiledevice3():
        # Running from WSL? Delegate to Windows Python (which has pymobiledevice3 + usbmux access).
        rc = _reexec_under_windows_python(raw_argv)
        if rc is not None:
            return rc
        print("error: pymobiledevice3 is not installed for this Python.\n"
              f"  install it with:  {sys.executable} -m pip install --user pymobiledevice3\n"
              "  and make sure the Apple Devices app (or iTunes) is installed so usbmux is running.\n"
              "  (from WSL this normally auto-delegates to python.exe -- that failed; is python.exe\n"
              "   on PATH and pymobiledevice3 installed in the Windows Python?)",
              file=sys.stderr)
        return 2

    if args.list:
        return list_devices()

    out = args.output
    if not out:
        ext = "pcapng" if args.format == "pcapng" else "pklg"
        out = os.path.join(default_dir, f"iphone-bt-{stamp}.{ext}")
    return capture(out, args.format, args.duration, args.udid)


if __name__ == "__main__":
    raise SystemExit(main())
