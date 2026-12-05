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
import time
import cxpemu
from unicorn import UC_HOOK_CODE, UC_HOOK_MEM_READ_UNMAPPED, UC_HOOK_MEM_WRITE_UNMAPPED, UC_HOOK_MEM_FETCH_UNMAPPED
from unicorn.arm_const import UC_ARM_REG_PC, UC_ARM_REG_R1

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

        self._ot = ot; self._OPS = OPS

        def ops_hook(mu, a, size, u):
            if OPS <= a < OPS + 0x4000:
                off = a - OPS
                if off == 0x2ac:
                    e.native_return(6)
                elif off == 0x2e8:
                    e.native_return(tcfg)
                elif off == 0x398:
                    # JNI GetDirectBufferAddress(env=r0, bb=r1): bb = {ptr,len} -> ptr
                    e.native_return(self._u32(mu.reg_read(UC_ARM_REG_R1)))
                elif off == 0x39c:
                    # JNI GetDirectBufferCapacity(env=r0, bb=r1): bb = {ptr,len} -> len
                    e.native_return(self._u32(mu.reg_read(UC_ARM_REG_R1) + 4))
                else:
                    e.native_return(e.malloc(0x200))
        mu.hook_add(UC_HOOK_CODE, ops_hook)

        # cxp_ms_timer is defined in the lib but reads a platform time callback that
        # is never registered under emulation, so it returns a constant (~0). That
        # stalls the outgoing scheduler: cxp_auth_chck_data(AUTH_RESPONSE) returns
        # cxp_ms_timer() when the response is armed, and cxp_app_ctrl_read compares
        # that timer to decide the message is due -- a constant 0 is never "due".
        # Intercept it and return a real monotonic millisecond clock so the library's
        # scheduling and retransmit timing run in real time against the live device.
        self._t0 = time.time()
        mst = e.addr_of.get('cxp_ms_timer')
        if mst is not None:
            def ms_hook(mu, a, size, u, _t=mst & ~1):
                if a == _t:
                    e.native_return(int((time.time() - self._t0) * 1000) & 0xffffffff)
            mu.hook_add(UC_HOOK_CODE, ms_hook)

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
        self.app = self._u32(self.cxp + (0 << 4) + 0x109c)    # app layer (idx 0)

        # capture app-layer "new data" notifications: when the lib signals a decoded
        # message is ready, record (r0..r3) so the driver can pull/inspect it.
        self.new_data = []
        nd = e.addr_of.get('cb_cxp_new_data')
        if nd is not None:
            from unicorn.arm_const import UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3
            def _nd_hook(mu, a, size, u, _nd=nd):
                if a == (_nd & ~1):
                    self.new_data.append(tuple(mu.reg_read(r) for r in
                        (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3)))
            mu.hook_add(UC_HOOK_CODE, _nd_hook)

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

    # ---- app-layer message registration / requests ----
    # CxpModeType: OFF=0, PRDC=1 (periodic stream), RQST=2 (one-shot), CNT=3.
    # CxpRateType: NONE=0.
    def app_add(self, cxp_id, rate=0):
        """Register a message type with the app layer (CXP_app_add). cxp_id must be >= 0x1000."""
        return self._call('CXP_app_add', (self.app, cxp_id, rate), tmo=60_000_000)

    def app_rqst(self, cxp_id):
        """One-shot request for a message type (CXP_app_rqst)."""
        return self._call('CXP_app_rqst', (self.app, cxp_id), tmo=60_000_000)

    def app_rqst_mode(self, cxp_id, mode=1):
        """Request a streaming mode for a type (CXP_app_rqst_mode); mode 1 = PRDC (periodic)."""
        return self._call('CXP_app_rqst_mode', (self.app, cxp_id, mode), tmo=60_000_000)

    def auth(self, user_id, token, e_buf):
        """Authenticate so the library answers the device's AUTH_CHALLENGE.

        Calls the pure-native core CXP_auth_client_pwrp(cxp, struct) directly, bypassing the
        connext_cxp_auth JNI wrapper (which calls back into Java via GetMethodID/CallBooleanMethod
        and can't run under emulation). We build the exact 68-byte struct the wrapper assembles:
            +0x00 user_id (u32)
            +0x04 token   (48 bytes, copied with a fixed 0x30 length)
            +0x34 e_len   (E ByteBuffer capacity)
            +0x38 e_ptr   (E buffer pointer)
            +0x3c G1, +0x40 G2  (two relocated library globals)
        token = 48B app credential, e_buf = 'GRM_SALT..' blob (both from ConnextA/AesObfuscator)."""
        m = self.e.malloc; w = self.mu.mem_write; u = self._u32; BASE = 0x10000000
        eb = m(len(e_buf)); w(eb, e_buf)
        G1 = u(BASE + 0xa6744); G2 = u(BASE + 0xa6748)
        tok = (bytes(token) + b'\x00' * 48)[:48]
        sp = m(0x44)
        w(sp, struct.pack('<I', user_id & 0xffffffff) + tok
             + struct.pack('<IIII', len(e_buf), eb, G1, G2))
        return self._call('CXP_auth_client_pwrp', (self.cxp, sp), tmo=120_000_000)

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
