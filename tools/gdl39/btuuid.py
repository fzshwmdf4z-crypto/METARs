"""Connect to a Bluetooth RFCOMM service by UUID on Windows (Windows looks up the channel via SDP).

    py btuuid.py <uuid> [seconds]      listen only; prints what arrives
"""
import ctypes
import socket
import sys
import time
import uuid

ADDR = 0x148F21A2874D            # GDL 39


class SOCKADDR_BTH(ctypes.Structure):
    _pack_ = 1
    _fields_ = [("addressFamily", ctypes.c_ushort), ("btAddr", ctypes.c_ulonglong),
                ("serviceClassId", ctypes.c_byte * 16), ("port", ctypes.c_ulong)]


def connect(service_uuid):
    s = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_STREAM, socket.BTPROTO_RFCOMM)
    sa = SOCKADDR_BTH()
    sa.addressFamily = 32        # AF_BTH
    sa.btAddr = ADDR
    ctypes.memmove(sa.serviceClassId, uuid.UUID(service_uuid).bytes_le, 16)   # GUID layout
    sa.port = 0                  # 0 = look the channel up from the service UUID
    ws2 = ctypes.WinDLL("ws2_32")
    if ws2.connect(ctypes.c_size_t(s.fileno()), ctypes.byref(sa), ctypes.sizeof(sa)) != 0:
        err = ws2.WSAGetLastError()
        s.close()
        raise OSError(err, ctypes.FormatError(err).strip())
    return s


def listen(s, seconds):
    s.settimeout(0.3)
    t0 = time.time()
    total = b""
    while time.time() - t0 < seconds:
        try:
            d = s.recv(4096)
        except socket.timeout:
            continue
        if not d:
            print(f"{time.time() - t0:6.2f} connection closed by device")
            break
        total += d
        print(f"{time.time() - t0:6.2f} [{len(d)}] {d.hex(' ')}", flush=True)
    return total


if __name__ == "__main__":
    u = sys.argv[1]
    secs = float(sys.argv[2]) if len(sys.argv) > 2 else 8
    try:
        s = connect(u)
    except OSError as e:
        print("connect failed:", e)
        sys.exit(1)
    print("CONNECTED to", u)
    data = listen(s, secs)
    s.close()
    print("total", len(data), "bytes")
