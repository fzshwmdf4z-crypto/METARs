"""EXPERIMENTAL live transport handshake: sync -> recv device ACK -> send our ACK -> listen for bonding.
Only sends lib-derived transport frames (sync mirrors device's own sync; ACK mirrors the device's own ACK).
Never sends app-layer CXP_ID_* commands. Passive after the handshake.
    py live_handshake.py [listen_secs]
"""
import time, sys
import btuuid

UUID = "58e1f790-aa26-11e3-a5e2-0800200c9a66"

def cksum(frame):
    return (-sum(frame)) & 0xFF

def build(body):
    b = bytes(body)
    return b + bytes([cksum(b)])

def main():
    secs = float(sys.argv[1]) if len(sys.argv) > 1 else 15
    s = btuuid.connect(UUID)
    s.settimeout(0.4)
    print("CONNECTED")
    # capture device sync (hello)
    hello = b""
    t0 = time.time()
    while time.time() - t0 < 3:
        try:
            d = s.recv(256)
        except Exception:
            continue
        if d:
            hello = d
            print("device sync:", d.hex(" "))
            break
    if not hello:
        print("no hello"); s.close(); return
    # our sync (verified: makes device ACK + stop hello)
    our_sync = build([0xC0,0x01,0x16,0x00,0x03,0x01,0x00,0x25,0x40,
                      0x02,0x01,0x00,0x04,0x10,0x27,0xFF,0xFF,0x00,0x00,0x00,0x00])
    print("-> our sync :", our_sync.hex(" "))
    s.send(our_sync)
    # wait for device ACK (id=0x02)
    dev_ack = None
    t0 = time.time()
    while time.time() - t0 < 4:
        try:
            d = s.recv(256)
        except Exception:
            continue
        if not d:
            print("CLOSED"); s.close(); return
        print(f"{time.time()-t0:6.2f} <- {d.hex(' ')}")
        if len(d) >= 5 and d[4] == 0x02:
            dev_ack = d
            break
    if dev_ack is None:
        print("no device ACK");
    # send our ACK of the device's sync (mirror the device's own ACK frame)
    our_ack = build([0xC0,0x01,0x08,0x00,0x02,0x02,0x01])
    print("-> our ACK  :", our_ack.hex(" "), "(mirror of device ACK)")
    s.send(our_ack)
    # listen for whatever comes next (bonding = id != 0x03/0x02)
    print(f"-- listening {secs}s for post-handshake frames --")
    t0 = time.time()
    seen = {}
    while time.time() - t0 < secs:
        try:
            d = s.recv(1024)
        except Exception:
            continue
        if not d:
            print(f"{time.time()-t0:6.2f} CLOSED by device"); break
        key = d[:6].hex()
        seen[key] = seen.get(key, 0) + 1
        ident = d[4] if len(d) > 4 else -1
        tag = "BONDING?" if ident not in (0x02, 0x03) else ("sync" if ident == 0x03 else "ack")
        if seen[key] <= 4:
            print(f"{time.time()-t0:6.2f} [{len(d)}] id=0x{ident:02x} {tag}: {d.hex(' ')}")
    s.close()
    print("distinct frame-heads:", seen)

if __name__ == "__main__":
    main()
