"""Proactively initiate the GDL39 legacy handshake and report firmware + serial.
Reuses gdl39_probe. Sends only documented handshake packets (10/0xB2 wake, 249 inquiry).
Run with Windows Python: py fw_serial.py COM5 --seconds 20
"""
import sys, time, argparse
import gdl39_probe as g

ap = argparse.ArgumentParser()
ap.add_argument("port", nargs="?", default="COM5")
ap.add_argument("--baud", type=int, default=115200)
ap.add_argument("--seconds", type=float, default=20)
a = ap.parse_args()

c = g.Client(a.port, a.baud)
# drain whatever stale packets the device emits on connect
t0 = time.time()
while time.time() - t0 < 1.5:
    d = c.ser.read(4096)
    if d:
        for p in c.dec.feed(d, c.big):
            c.handle(p)
# proactively kick stage 0 -> 1 with the known wake + inquiry
g.log("== proactively sending 10/0xB2 wake + 249 inquiry")
c.send(10, b"\xb2\x00")
c.send(249)
c.set_stage(1, "proactive initiation")
c.run(a.seconds)

print("\n==== RESULT ====")
rv = c.remote_version
print("remote 255 payload (hex):", rv.hex() if rv else "(none)")
if rv:
    print("  shorts:", " ".join(f"{rv[i]:02X}" for i in range(min(4, len(rv)))))
    txt = bytes(x for x in rv[4:] if 32 <= x < 127)
    print("  text  :", txt.decode('ascii', 'replace'))
print("remote_id / 0_33 (serial, hex):", c.remote_id.hex() if c.remote_id else "(none)")
if c.remote_id and len(c.remote_id) >= 4:
    import struct
    print("  as uint32 LE:", struct.unpack_from('<I', c.remote_id, 0)[0])
print("stage reached:", c.stage)
print("packets seen:", sorted(c.seen))
