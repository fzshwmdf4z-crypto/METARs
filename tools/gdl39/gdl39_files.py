"""Read-only discovery: after the handshake, request candidate /RAM/ files and report which exist,
and decode the ownship block of /RAM/TRAFFIC_STATE. File requests only read; the GDL 39 answers
with size 0 for names it doesn't have.

    py gdl39_files.py COM5
"""
import struct
import sys
import time
import zlib

import gdl39_probe as g

CANDIDATES = [
    "/RAM/AHRS", "/RAM/AHRS_STATE", "/RAM/ATTITUDE", "/RAM/ATTITUDE_STATE", "/RAM/AHRS_DATA",
    "/RAM/GPS_STATE", "/RAM/GPS", "/RAM/OWNSHIP", "/RAM/OWNSHIP_STATE", "/RAM/POSITION",
    "/RAM/STATUS", "/RAM/SYSTEM_STATUS", "/RAM/DEVICE_STATUS", "/RAM/UNIT_INFO", "/RAM/DEVICE_INFO",
    "/RAM/BATTERY", "/RAM/PRESSURE_ALT", "/RAM/BARO",
]


class FileClient(g.Client):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.found = {}
        self.missing = []
        self.pending = {}       # type id -> path
        self.next_type = 40     # request ids we use for the candidates

    def file_header(self, m):
        if len(m) >= 17:
            ftype, size = m[14], struct.unpack_from("<I", m, 2)[0]
            if ftype in self.pending and size == 0:
                self.missing.append(self.pending.pop(ftype))
        super().file_header(m)

    def file_data(self, m):
        before = dict(self.transfers)
        super().file_data(m)
        if len(m) >= 6 and m[0] in before and m[0] not in self.transfers:
            ftype, size, data = before[m[0]]
            raw = bytes(data[:size]) if len(data) >= size else None
            if raw is not None and ftype in self.pending:
                path = self.pending.pop(ftype)
                try:
                    plain = zlib.decompress(raw)
                except zlib.error:
                    plain = raw
                self.found[path] = plain
                g.log(f"   FOUND {path}: {len(raw)} B ({len(plain)} B unpacked): {g.hx(plain, 64)}")

    def show_traffic(self, t):
        super().show_traffic(t)
        if len(t) >= 30 + 66:
            o = 30
            lat, lon = struct.unpack_from("<dd", t, o)
            spd, trk, hdg, palt, galt = struct.unpack_from("<5f", t, o + 16)
            aclen, acwid, hfom, crab = struct.unpack_from("<4f", t, o + 36)
            g.log(f"   ownship: lat {lat * 57.29578:.5f} lon {lon * 57.29578:.5f} gs {spd:.1f} trk {trk:.1f} "
                  f"hdg {hdg:.1f} palt {palt:.0f} galt {galt:.0f} hfom {hfom:.1f} crab {crab:.1f}")

    def run(self, seconds):
        end = time.time() + seconds
        asked = False
        while time.time() < end:
            data = self.ser.read(4096)
            if data:
                for p in self.dec.feed(data, self.big):
                    self.handle(p)
            if self.stage == 20 and not asked and time.time() > getattr(self, "_t20", 0):
                if not hasattr(self, "_t20"):
                    self._t20 = time.time() + 2       # let the first traffic transfer finish
                    continue
                asked = True
                for path in CANDIDATES:
                    t = self.next_type
                    self.next_type += 1
                    self.pending[t] = path
                    self.request_file(t, path)
                    time.sleep(0.3)
                    data = self.ser.read(4096)
                    if data:
                        for p in self.dec.feed(data, self.big):
                            self.handle(p)
        g.log(f"FOUND: {sorted(self.found)}")
        g.log(f"MISSING (size 0): {self.missing}")
        g.log(f"NO ANSWER: {sorted(self.pending.values())}")
        g.log(f"seen packet types: {sorted(self.seen)}")


if __name__ == "__main__":
    FileClient(sys.argv[1] if len(sys.argv) > 1 else "COM5", 115200).run(25)
