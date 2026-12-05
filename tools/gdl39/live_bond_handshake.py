"""Live Connext bonding handshake driver (runs on Windows: Bluetooth + emulator in one process).

Hand-rolled transport framing (verified against the device) + the emulated bonding layer
(bonding_engine.BondingEngine) for the crypto/state machine. We:
  1. complete the transport handshake (sync/ack),
  2. for every bonding data frame the device sends: de-frame it, feed() it to the emulated
     bonding layer, ACK the transport seq, drain() our next bonding frame and send it.

SAFETY: only transport ACK frames and data frames wrapping emulator-produced bonding payloads
are sent. No app-layer CXP_ID_* command is ever sent; the device is never fuzzed.

    py live_bond_handshake.py [so_path] [max_rounds]
"""
import sys, time, struct
import btuuid
from bonding_engine import BondingEngine

UUID = "58e1f790-aa26-11e3-a5e2-0800200c9a66"
DEFAULT_SO = r"C:\Users\tom\gdl39_work\libDCI_CONNEXT.so"


def ck(b):
    return (-sum(b)) & 0xFF


def ack_frame(seq, flags=0x02):            # 8-byte header-only transport frame
    h = [0xC0, 0x01, 0x08, 0x00, 0x02, flags, seq]
    return bytes(h) + bytes([ck(h)])


def data_frame(seq, payload, flags=0x02):  # header + payload + trailing ck
    n = 8 + len(payload) + 1
    h = [0xC0, 0x01, n & 0xFF, (n >> 8) & 0xFF, 0x02, flags, seq]
    frame = bytes(h) + bytes([ck(h)]) + payload
    return frame + bytes([ck(frame)])


class FrameReader:
    """Reassemble the RFCOMM byte stream into whole frames (total len = u16le at bytes 2-3)."""
    def __init__(self, sock):
        self.s = sock
        self.buf = bytearray()

    def pump(self, secs):
        t0 = time.time()
        while time.time() - t0 < secs:
            try:
                d = self.s.recv(1024)
            except Exception:
                continue
            if d:
                self.buf += d

    def frames(self):
        out = []
        while len(self.buf) >= 4:
            if self.buf[0] != 0xC0 or self.buf[1] != 0x01:
                self.buf.pop(0); continue                 # resync
            n = self.buf[2] | (self.buf[3] << 8)
            if n < 8 or n > 2048:
                self.buf.pop(0); continue
            if len(self.buf) < n:
                break
            out.append(bytes(self.buf[:n]))
            del self.buf[:n]
        return out


def is_data(f):
    return len(f) >= 7 and f[4] == 0x02 and f[2] > 8


def main():
    so = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_SO
    max_rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 20

    print("[*] building emulated bonding engine ...")
    eng = BondingEngine(so)
    print(f"    bonding obj {hex(eng.bond)}  stage {hex(eng.stage())}")

    print("[*] connecting ...")
    s = btuuid.connect(UUID); s.settimeout(0.3)
    rd = FrameReader(s)
    print("    CONNECTED")

    # --- transport handshake ---
    rd.pump(2.5)                                           # device sync (hello)
    for f in rd.frames():
        print("    <- sync :", f.hex(' '))
    our_sync = bytes.fromhex("c00116000301002540020100041027ffff0000000084")
    print("    -> sync :", our_sync.hex(' ')); s.send(our_sync)
    rd.pump(2.5)
    for f in rd.frames():
        print("    <- ack? :", f.hex(' '))
    print("    -> ACK  :", ack_frame(1).hex(' ')); s.send(ack_frame(1))

    # --- bonding loop ---
    our_seq = 1
    # send our opening bonding frame
    out = eng.drain()
    if out:
        df = data_frame(our_seq, out)
        print(f"R0 -> our bonding (seq {our_seq}): {out.hex(' ')}")
        s.send(df); our_seq += 1

    seen = set()
    for rnd in range(1, max_rounds + 1):
        rd.pump(2.5)
        frames = rd.frames()
        if not frames:
            print(f"R{rnd}: (silence) stage={hex(eng.stage())}")
            # nothing new; stop if we've already exchanged something
            if rnd > 2:
                break
            continue
        for f in frames:
            tag = "DATA" if is_data(f) else ("ack" if f[2] == 8 else "ctrl")
            dev_seq = f[6] if len(f) > 6 else -1
            key = f.hex()
            dup = " (dup)" if key in seen else ""
            seen.add(key)
            print(f"R{rnd} <- {tag} seq={dev_seq} flags={f[5]:#x}{dup}: {f.hex(' ')}")
            if not is_data(f) or dup:
                continue
            payload = f[8:-1]                              # strip header + trailing ck
            s.send(ack_frame(dev_seq))                     # ACK the device's data
            eng.feed(payload)
            out = eng.drain()
            if out:
                df = data_frame(our_seq, out)
                print(f"       -> our bonding (seq {our_seq}) stage={hex(eng.stage())}: {out.hex(' ')}")
                s.send(df); our_seq += 1
    s.close()
    print("[*] done.")


if __name__ == "__main__":
    main()
