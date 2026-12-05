"""Emulated Connext bonding engine (two-way).

Wraps libDCI_CONNEXT.so under Unicorn and exposes the bonding layer as a clean
feed/drain pair, so a live transport driver can run the real ECDH/AES bonding
handshake against a GDL 39 without a working Bluetooth stack on the host.

Verified against the real device (see docs/GDL39-Protocol.md):
  - drain()            -> our bonding "hello"  (01 0f 00 02 .. 01 14); drove the
                          real device to its next bonding stage.
  - feed(dev_frame)    -> processes a device bonding payload (no loop, no fault).
  - drain() again      -> the next frame we must send.

CXP_msg field layout (offsets into the 16-byte msg struct), established by
disassembly of CXP_get_u8 / CXP_put_u8 / CXP_msg_remain:
    [0x0] base pointer (const)
    [0x4] cursor pointer (advances on both read and write)
    [0x8] READ : remaining byte COUNT (decrements; ==0 means empty)
          WRITE: write cursor pointer (advances; space = [0xc]-[0x8])
    [0xc] end pointer / limit (const)
So a READ msg is  [buf, buf, len,  buf+len]
and  a WRITE msg is [buf, buf, buf,  buf+cap].
Getting [0x8] wrong on a read msg makes CXP_get_u8 never see empty -> the app
parser (cxp_protocol_parse) spins forever: that was the receive-path bug.
"""
import struct
import cxpemu
from unicorn import UC_HOOK_CODE
from unicorn.arm_const import UC_ARM_REG_PC

# Native platform callbacks that are pure notifications into the Java layer.
# In emulation they read uninitialised platform globals and fault, so stub them
# to return 0. cb_cxp_read/cb_cxp_write are the transport I/O callbacks and are
# intentionally NOT stubbed (the live driver owns transport).
_STUB_CALLBACKS = (
    "cb_cxp_log", "cxp_sys_log", "cxp_rprt_assert",
    "cb_cxp_active", "cb_cxp_open", "cb_cxp_close",
    "cb_cxp_new_data", "cb_cxp_new_mode", "cb_cxp_chck_data",
)


class BondingEngine:
    def __init__(self, sopath, insn_cap=2_000_000):
        self.e = e = cxpemu.Emu(sopath)
        self.mu = mu = e.mu
        e.stub(*_STUB_CALLBACKS)

        # ops/platform-callback table: unknown entries return a fresh buffer;
        # 0x2ac -> layer count (6), 0x2e8 -> transport config struct.
        OPS = 0x51000000
        mu.mem_map(OPS, 0x4000, 7)
        ot = e.malloc(0x1000)
        for off in range(0, 0x1000, 4):
            e.w32(ot + off, (OPS + off) | 1)
        tcfg = e.malloc(16)
        mu.mem_write(tcfg, struct.pack('<BxBxBxHHH', 1, 3, 1, 1024, 1500, 150))

        self._cnt = [0]
        self._cap_on = [False]
        self._cap = insn_cap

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

        # build the full 3-layer stack (app + bonding + transport)
        ctx = e.malloc(0x400); mu.mem_write(ctx, b'\x00' * 0x400); e.w32(ctx, ot)
        cfg = e.malloc(12); mu.mem_write(cfg, struct.pack('<6H', 1, 3, 1, 1024, 1500, 150))
        path = e.malloc(16); mu.mem_write(path, b'/tmp/cxp\x00')
        self.cxp = e.call(e.addr_of['connext_cxp_new'], (ctx, cfg, 6, path), timeout=60_000_000)
        self.bond = self._u32(self.cxp + (1 << 4) + 0x109c)   # layer idx 1 (bonding) data ptr

        self.IB = e.malloc(1024)
        self.OB = e.malloc(1024)
        self.MSG = e.malloc(16)

    def _u32(self, a):
        return struct.unpack('<I', bytes(self.mu.mem_read(a, 4)))[0]

    def _run(self, fn, args, tmo=60_000_000):
        self._cnt[0] = 0
        self._cap_on[0] = True
        try:
            return self.e.call(self.e.addr_of[fn], args, timeout=tmo)
        finally:
            self._cap_on[0] = False

    def stage(self):
        return self.e.call(self.e.addr_of['CXP_bonding_get_stage'], (self.bond,), timeout=5_000_000)

    def feed(self, payload):
        """Hand a de-framed device bonding payload to the bonding layer."""
        self.mu.mem_write(self.IB, payload)
        self.mu.mem_write(self.MSG, struct.pack('<4I', self.IB, self.IB, len(payload), self.IB + len(payload)))
        return self._run('CXP_bonding_incoming', (self.bond, self.MSG))

    def drain(self, cap=1024):
        """Pull the next bonding payload the layer wants to send (b'' if none)."""
        self.mu.mem_write(self.OB, b'\x00' * cap)
        self.mu.mem_write(self.MSG, struct.pack('<4I', self.OB, self.OB, self.OB, self.OB + cap))
        self._run('CXP_bonding_outgoing', (self.bond, self.MSG))
        f = struct.unpack('<4I', bytes(self.mu.mem_read(self.MSG, 16)))
        n = f[2] - self.OB                       # write advances msg[8]
        return bytes(self.mu.mem_read(self.OB, n)) if n > 0 else b''


if __name__ == "__main__":
    import sys
    so = sys.argv[1] if len(sys.argv) > 1 else "libDCI_CONNEXT.so"
    be = BondingEngine(so)
    print("bonding obj:", hex(be.bond), "stage:", hex(be.stage()))
    print("our hello      :", be.drain().hex(' '))
    be.feed(bytes.fromhex('010f00020000000000000000000114'))     # device hello
    print("after dev hello:", be.drain().hex(' '))
    be.feed(bytes.fromhex('0114000c00000000000000000400000002000000'))  # device stage-2
    print("after dev stg2 :", be.drain().hex(' '))
