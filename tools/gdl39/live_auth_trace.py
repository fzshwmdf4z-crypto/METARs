"""Live auth-stream trace: same flow as live_data.py but with UC_HOOK_CODE hooks on the
auth / file-manager functions, so we can see whether/how the library drives the auth stream
when the real GDL 39 AUTH_CHALLENGE arrives (option 3 diagnostic).

    py live_auth_trace.py [so_path] [seconds]
"""
import sys, time, struct, json, os
import btuuid
from connext_stack import ConnextStack
from live_data import FrameReader, kind, REGISTER, UUID, DEFAULT_SO, AUTH_JSON
from unicorn import UC_HOOK_CODE
from unicorn.arm_const import UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3

TRACE = [
    "CXP_auth_client_pwrp", "cxp_auth_open", "cxp_auth_write", "cxp_auth_read",
    "cxp_auth_chck_data", "cxp_auth_id_is_authorized", "cxp_auth_reset", "cxp_auth_close",
    "cxp_app_fm_add", "cxp_app_fm_in", "cxp_app_fm_in_begin", "cxp_app_fm_update_auth",
    "cxp_app_fm_new_data",
    # crypto: find what computes the response from the challenge
    "cxp_MD5_Init", "cxp_MD5_Update", "cxp_MD5_Final",
    "mbedtls_aes_setkey_enc", "mbedtls_aes_setkey_dec", "mbedtls_aes_crypt_ecb",
    "mbedtls_aes_crypt_cbc", "mbedtls_cipher_auth_encrypt", "mbedtls_ccm_encrypt_and_tag",
]


def main():
    so = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_SO
    secs = float(sys.argv[2]) if len(sys.argv) > 2 else 45

    st = ConnextStack(so)
    print(f"[*] stack: app {hex(st.app)} bond {hex(st.bond)} transport {hex(st.tobj)}")

    # install trace hooks
    tlog = []
    regs = (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3)
    def u32(a):
        try: return struct.unpack('<I', bytes(st.mu.mem_read(a, 4)))[0]
        except Exception: return -1
    def u8(a):
        try: return st.mu.mem_read(a, 1)[0]
        except Exception: return -1
    def cur_sess():
        return u32(st.cxp + 0x1074)
    for nm in TRACE:
        a = st.e.addr_of.get(nm)
        if a is None:
            print(f"    (no symbol {nm})"); continue
        def mk(name, addr):
            tgt = addr & ~1
            def hook(mu, pc, size, u):
                if pc == tgt:
                    r = tuple(mu.reg_read(x) for x in regs)
                    extra = ""
                    s = cur_sess()
                    ctxsess = u32(u32(r[0]) + 0x1074) if name in ("cxp_auth_close", "cxp_auth_open") else 0
                    if name in ("cxp_auth_close", "cxp_auth_open"):
                        extra = (f"  ctx[4]mode={u32(r[0]+4):#x} ctx[8]flag={u8(r[0]+8):#x}"
                                 f"  *(ctx)+0x1074={ctxsess:#x} realsess={s:#x}")
                    if name == "cxp_auth_close":
                        extra += f"  sess[0]={u8(s):#x}->(after close check below)"
                    if name == "cxp_auth_chck_data" and r[1] == 3:
                        extra = f"  sess[0]={u8(s):#x} (bit0x10={'Y' if u8(s)&0x10 else 'n'})"
                    tlog.append((name, r, extra))
            return hook
        st.mu.hook_add(UC_HOOK_CODE, mk(nm, a))

    tf = open(r"C:\Users\tom\gdl39_work\auth_trace.log", "w")
    # Capture the MD5 challenge/response I/O to verify the auth algorithm offline.
    import hashlib
    md5io = {"updates": [], "finals": []}
    def md5_hook_setup():
        for nm in ("cxp_MD5_Update", "cxp_MD5_Final"):
            a = st.e.addr_of.get(nm)
            if a is None:
                continue
            def mk(name, addr):
                tgt = addr & ~1
                def hook(mu, pc, size, u):
                    if pc != tgt:
                        return
                    r = [mu.reg_read(x) for x in regs]
                    try:
                        if name == "cxp_MD5_Update":
                            # (ctx, buf, len) -> capture buf[0:len]
                            md5io["updates"].append(bytes(mu.mem_read(r[1], r[2] & 0xffff)))
                        else:  # cxp_MD5_Final(out, ctx): out not written yet at entry; record addr
                            md5io["finals"].append(r[0])
                    except Exception:
                        pass
                return hook
            st.mu.hook_add(UC_HOOK_CODE, mk(nm, a))
    md5_hook_setup()

    def flush_trace(tag):
        if tlog:
            for name, r, extra in tlog:
                line = f"[TRACE {tag}] {name}(r0={r[0]:#x}, r1={r[1]:#x}, r2={r[2]:#x}, r3={r[3]:#x}){extra}"
                tf.write(line + "\n")
                # on stdout: hide idle chck_data polls, but SHOW any id=3 poll that sees bit0x10
                hide = name == "cxp_auth_chck_data" and "bit0x10=Y" not in extra
                if not hide:
                    print("    " + line)
            tf.flush(); tlog.clear()

    for cid, nm, _ in REGISTER:
        st.app_add(cid, 0)
    flush_trace("register")

    if os.path.exists(AUTH_JSON):
        a = json.load(open(AUTH_JSON))
        r = st.auth(a["user_id"], bytes.fromhex(a["token_hex"]), bytes.fromhex(a["e_hex"]))
        print(f"[*] auth -> {hex(r)}")
        flush_trace("auth")

    print("[*] connecting ...")
    s = None
    for attempt in range(10):
        try:
            s = btuuid.connect(UUID); break
        except Exception:
            print(f"    connect attempt {attempt+1} failed; retrying ..."); time.sleep(3)
    if s is None:
        print("[!] could not connect"); return
    s.settimeout(0.2)
    rd = FrameReader(s)
    print("    CONNECTED")

    sent_resp = {}
    def send_pending(tag):
        for p in st.drain_all():
            s.send(p)
            # scan for outgoing AUTH_RESPONSE app msg: ... 0c 03 00 00 00 01 00 00 00 <16B>
            h = p.hex()
            marker = "0c03000000" + "01000000"
            k = h.find(marker)
            if k >= 0:
                start = (k + len(marker)) // 2
                sent_resp["bytes"] = p[start:start+16]
        flush_trace(tag + "-drain")

    send_pending("init")
    t0 = time.time(); rnd = 0; requested = set()
    while time.time() - t0 < secs:
        rnd += 1
        rd.pump(1.0)
        for f in rd.frames():
            k = kind(f)
            if k == "DATA":
                print(f"R{rnd} <- DATA: {f[8:-1].hex(' ')}")
            st.feed(f)
            if st.faults:
                line = f"[FAULT R{rnd}-feed] {st.faults[:6]}"
                print("    " + line); tf.write(line + "\n"); tf.flush()
            flush_trace(f"R{rnd}-feed")
            send_pending(f"R{rnd}")
        if rnd >= 2:
            for cid, nm, mode in REGISTER:
                if cid in requested:
                    continue
                r = st.app_rqst_mode(cid, 1) if mode == "prdc" else st.app_rqst(cid)
                if r:
                    requested.add(cid); print(f"R{rnd} [request OK] {nm} -> {hex(r)}")
            flush_trace(f"R{rnd}-rqst")
        send_pending(f"R{rnd}-tick")
        s_ = cur_sess()
        if s_:
            print(f"R{rnd} session={s_:#x} session[0]={u8(s_):#x} bit0x10={'Y' if u8(s_)&0x10 else 'n'}")
    s.close()
    print(f"[*] done. requests OK: {sorted(hex(c) for c in requested)}")
    # verify MD5(token || challenge) == device-accepted response
    a = json.load(open(AUTH_JSON)); token = bytes.fromhex(a["token_hex"])
    print(f"\n[MD5] {len(md5io['updates'])} Update buffers, {len(md5io['finals'])} Final digests")
    for i, u in enumerate(md5io["updates"]):
        print(f"   update[{i}] len={len(u)}: {u[:16].hex()}{'...' if len(u)>16 else ''}")
    finals = []
    for i, addr in enumerate(md5io["finals"]):
        try:
            d = bytes(mu.mem_read(addr, 16)); finals.append(d)
            print(f"   final[{i}] @ {addr:#x} = {d.hex()}")
        except Exception:
            finals.append(None)
    chals = [u for u in md5io["updates"] if len(u) == 16 and set(u) != {0x78}]
    if chals and "bytes" in sent_resp:
        ch = chals[0]
        calc = hashlib.md5(token[:0x30] + ch).digest()
        print(f"\n[MD5] token[:48] = {token[:0x30].hex()}")
        print(f"[MD5] challenge           = {ch.hex()}")
        print(f"[MD5] md5(token||chal)    = {calc.hex()}")
        print(f"[MD5] response sent on wire = {sent_resp['bytes'].hex()}")
        print(f"[MD5] *** RESPONSE == MD5(token||challenge): {calc == sent_resp['bytes']} ***")


if __name__ == "__main__":
    main()
