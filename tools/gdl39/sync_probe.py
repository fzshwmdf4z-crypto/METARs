"""EXPERIMENTAL: answer the Connext transport hello and watch for device advance.
Transport-layer sync only (id=0x03) - NOT an app-layer CXP_ID_* firmware/settings command.
    py sync_probe.py [seconds]
"""
import time, sys
import btuuid

UUID = "58e1f790-aa26-11e3-a5e2-0800200c9a66"

def cksum(frame):           # two's complement of sum of all bytes incl C0
    return (-sum(frame)) & 0xFF

def build(hdr, payload):
    f = bytes(hdr) + bytes(payload)
    return f + bytes([cksum(f)])

def main():
    secs = float(sys.argv[1]) if len(sys.argv) > 1 else 8
    s = btuuid.connect(UUID)
    s.settimeout(0.4)
    print("CONNECTED")
    # 1) capture one hello to learn current token/counter
    hello = b""
    t0 = time.time()
    while time.time() - t0 < 3:
        try:
            d = s.recv(256)
        except Exception:
            continue
        if d:
            hello = d
            print("hello:", d.hex(" "))
            break
    # 2) craft client sync mirroring the device's sync structure
    #    header: C0 01 | len16 | id=03 | flags=01 | token(3) ; payload: 02 01 00 04 10 27 ff ff ctr32
    hdr = [0xC0, 0x01, 0x16, 0x00, 0x03, 0x01, 0x00, 0x25, 0x40]
    payload = [0x02, 0x01, 0x00, 0x04, 0x10, 0x27, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00]
    frame = build(hdr, payload)
    assert len(frame) == 0x16, len(frame)
    print("send  :", frame.hex(" "))
    s.send(frame)
    # 3) watch for any change (new id, different frame, close)
    t0 = time.time()
    seen = {}
    while time.time() - t0 < secs:
        try:
            d = s.recv(512)
        except Exception:
            continue
        if not d:
            print(f"{time.time()-t0:6.2f} CLOSED by device"); break
        key = d[:5].hex()
        seen[key] = seen.get(key, 0) + 1
        if seen[key] <= 3 or d[4:5] != b'\x03':
            print(f"{time.time()-t0:6.2f} [{len(d)}] {d.hex(' ')}")
    s.close()
    print("distinct frame-heads seen:", {k: v for k, v in seen.items()})

if __name__ == "__main__":
    main()
