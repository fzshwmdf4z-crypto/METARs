"""Live Connext driver: pure byte-shuttle between the GDL 39 and the emulated stack.

Runs on Windows (Bluetooth + emulator in one process). The emulated transport layer
(connext_stack.ConnextStack) owns the entire wire protocol - sync, ACK, sequencing,
retransmit - and cascades into the bonding layer (ECDH/AES). We only move bytes:
    device -> CXP_t_incoming ;  CXP_t_outgoing -> device.

SAFETY: every byte we transmit is produced by the real library code running under
emulation. We never craft app-layer command IDs and never fuzz the device.

    py live_connext.py [so_path] [seconds]
"""
import sys, time, struct
import btuuid
from connext_stack import ConnextStack

UUID = "58e1f790-aa26-11e3-a5e2-0800200c9a66"
DEFAULT_SO = r"C:\Users\tom\gdl39_work\libDCI_CONNEXT.so"


class FrameReader:
    def __init__(self, sock):
        self.s = sock; self.buf = bytearray()

    def pump(self, secs):
        t0 = time.time()
        while time.time() - t0 < secs:
            try:
                d = self.s.recv(2048)
            except Exception:
                continue
            if d:
                self.buf += d
                if time.time() - t0 > 0.05:   # small grace to coalesce
                    pass

    def frames(self):
        out = []
        while len(self.buf) >= 4:
            if self.buf[0] != 0xC0 or self.buf[1] != 0x01:
                self.buf.pop(0); continue
            n = self.buf[2] | (self.buf[3] << 8)
            if n < 8 or n > 2048:
                self.buf.pop(0); continue
            if len(self.buf) < n:
                break
            out.append(bytes(self.buf[:n])); del self.buf[:n]
        return out


def kind(f):
    if len(f) < 5:
        return "?"
    t = f[4]
    if t == 0x03:
        return "SYNC"
    if t == 0x02:
        return "ack" if f[2] == 8 else "DATA"
    return f"t{t:#x}"


def main():
    so = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_SO
    secs = float(sys.argv[2]) if len(sys.argv) > 2 else 40

    print("[*] building emulated stack ...")
    st = ConnextStack(so)
    print(f"    transport {hex(st.tobj)} bonding {hex(st.bond)} stage {hex(st.bond_stage())}")

    print("[*] connecting ...")
    s = btuuid.connect(UUID); s.settimeout(0.2)
    rd = FrameReader(s)
    print("    CONNECTED")

    def send_pending(tag):
        for p in st.drain_all():
            print(f"    -> {kind(p):4s}: {p.hex(' ')}")
            s.send(p)

    send_pending("init")
    t0 = time.time()
    last_bond = st.bond_snapshot()
    rnd = 0
    while time.time() - t0 < secs:
        rnd += 1
        rd.pump(1.2)
        frames = rd.frames()
        for f in frames:
            print(f"R{rnd} <- {kind(f):4s} seq={f[6] if len(f)>6 else -1} flags={f[5] if len(f)>5 else -1:#x}: {f.hex(' ')}")
            r = st.feed(f)
            if st.faults:
                print(f"       [feed fault {st.faults[:1]}]")
            send_pending(f"R{rnd}")
        # timer tick: let transport emit acks/retransmits even with no input
        send_pending(f"R{rnd}-tick")
        snap = st.bond_snapshot()
        if snap != last_bond:
            diff = ' '.join(f"+{i:#x}:{last_bond[i]:02x}->{snap[i]:02x}" for i in range(len(snap)) if last_bond[i] != snap[i])
            print(f"R{rnd} [bond state change] stage={hex(st.bond_stage())} {diff}")
            last_bond = snap
    s.close()
    print(f"[*] done. final bond stage {hex(st.bond_stage())}")


if __name__ == "__main__":
    main()
