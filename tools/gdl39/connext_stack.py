"""Emulated full Connext stack (transport + bonding + app) as a byte shuttle.

The transport layer (CXP_t_*) owns the wire protocol: sync, ACK, sequence numbers,
retransmit timers. Feeding it raw device bytes cascades up through bonding (ECDH/AES,
statically-linked mbedtls) to the app layer; draining it produces fully-framed,
correctly-sequenced transport packets to put on the wire.

Driving at this layer means we never hand-roll the ARQ: everything we send is produced
by the real library code running under emulation.

msg field layout (see bonding_engine.py): read = [buf,buf,len,buf+len],
write = [buf,buf,buf,buf+cap]; msg[8] is a decrementing count on read / an advancing
write cursor on write.
"""
import struct
import cxpemu
from unicorn import UC_HOOK_CODE, UC_HOOK_MEM_READ_UNMAPPED, UC_HOOK_MEM_WRITE_UNMAPPED, UC_HOOK_MEM_FETCH_UNMAPPED
from unicorn.arm_const import UC_ARM_REG_PC

_STUB_CALLBACKS = (
    "cb_cxp_log", "cxp_sys_log", "cxp_rprt_assert",
    "cb_cxp_active", "cb_cxp_open", "cb_cxp_close",
    "cb_cxp_new_data", "cb_cxp_new_mode", "cb_cxp_chck_data",
)


class ConnextStack:
    def __init__(self, sopath, insn_cap=3_000_000, catch_faults=True):
        self.e = e = cxpemu.Emu(sopath)
        self.mu = mu = e.mu
        e.stub(*_STUB_CALLBACKS)

        OPS = 0x51000000
        mu.mem_map(OPS, 0x4000, 7)
        ot = e.malloc(0x1000)
        for off in range(0, 0x1000, 4):
            e.w32(ot + off, (OPS + off) | 1)
        tcfg = e.malloc(16)
        mu.mem_write(tcfg, struct.pack('<BxBxBxHHH', 1, 3, 1, 1024, 1500, 150))

        self._cnt = [0]; self._cap_on = [False]; self._cap = insn_cap
        self.faults = []

        def ops_hook(mu, a, size, u):
            if OPS <= a < OPS + 0x4000:
                off = a - OPS
                if off == 0x2ac:
                    e.native_return(6)
                elif off == 0x2e8:
                    e.native_return(tcfg)
                else:
                    e.native_return(e.malloc(0x200))
        mu.hook_add(UC_HOOK_CODE, ops_hook)

        def cap_hook(mu, a, size, u):
            if self._cap_on[0] and a < 0x50000000:
                self._cnt[0] += 1
                if self._cnt[0] > self._cap:
                    mu.emu_stop()
        mu.hook_add(UC_HOOK_CODE, cap_hook)

        if catch_faults:
            def bad(mu, acc, addr, size, val, ud):
                self.faults.append((acc, hex(addr), hex(mu.reg_read(UC_ARM_REG_PC))))
                return False
            for h in (UC_HOOK_MEM_READ_UNMAPPED, UC_HOOK_MEM_WRITE_UNMAPPED, UC_HOOK_MEM_FETCH_UNMAPPED):
                mu.hook_add(h, bad)

        ctx = e.malloc(0x400); mu.mem_write(ctx, b'\x00' * 0x400); e.w32(ctx, ot)
        cfg = e.malloc(12); mu.mem_write(cfg, struct.pack('<6H', 1, 3, 1, 1024, 1500, 150))
        path = e.malloc(16); mu.mem_write(path, b'/tmp/cxp\x00')
        self.cxp = e.call(e.addr_of['connext_cxp_new'], (ctx, cfg, 6, path), timeout=60_000_000)
        self.tobj = self._u32(self.cxp + (2 << 4) + 0x109c)   # transport layer (idx 2)
        self.bond = self._u32(self.cxp + (1 << 4) + 0x109c)   # bonding layer (idx 1)

        self.IB = e.malloc(2048)
        self.OB = e.malloc(2048)
        self.MSG = e.malloc(16)

        # bring the transport layer up
        self._call('CXP_t_active', (self.tobj, 0, 0, 0), tmo=20_000_000)

    def _u32(self, a):
        return struct.unpack('<I', bytes(self.mu.mem_read(a, 4)))[0]

    def _call(self, fn, args, tmo=90_000_000):
        self._cnt[0] = 0; self._cap_on[0] = True; self.faults = []
        try:
            return self.e.call(self.e.addr_of[fn], args, timeout=tmo)
        finally:
            self._cap_on[0] = False

    def feed(self, raw):
        """Push raw bytes received from the device into the transport layer."""
        self.mu.mem_write(self.IB, raw)
        self.mu.mem_write(self.MSG, struct.pack('<4I', self.IB, self.IB, len(raw), self.IB + len(raw)))
        return self._call('CXP_t_incoming', (self.tobj, self.MSG))

    def drain_one(self, cap=1024):
        """Pull one framed transport packet to send (b'' if none pending)."""
        self.mu.mem_write(self.OB, b'\x00' * cap)
        self.mu.mem_write(self.MSG, struct.pack('<4I', self.OB, self.OB, self.OB, self.OB + cap))
        self._call('CXP_t_outgoing', (self.tobj, self.MSG))
        f = struct.unpack('<4I', bytes(self.mu.mem_read(self.MSG, 16)))
        n = f[2] - self.OB
        return bytes(self.mu.mem_read(self.OB, n)) if n > 0 else b''

    def drain_all(self, limit=8):
        out = []
        for _ in range(limit):
            p = self.drain_one()
            if not p:
                break
            out.append(p)
        return out

    def bond_stage(self):
        return self.e.call(self.e.addr_of['CXP_bonding_get_stage'], (self.bond,), timeout=5_000_000)

    def bond_snapshot(self, n=0x60):
        return bytes(self.mu.mem_read(self.bond, n))


if __name__ == "__main__":
    import sys
    so = sys.argv[1] if len(sys.argv) > 1 else "libDCI_CONNEXT.so"
    st = ConnextStack(so)
    print("transport", hex(st.tobj), "bonding", hex(st.bond))
    print("initial outgoing:", [p.hex(' ') for p in st.drain_all()])
    dev_sync = bytes.fromhex("c00116000301002540020100041027ffff28db880 0f9".replace(" ", ""))
