"""Socket<->emulator bridge scaffold (WIP) for GDL39 Connext.

Builds the full 3-layer emulated CXP (app+bonding+transport) and exposes feed()/drain() at the
CXP_incoming / CXP_outgoing layer. Status: CXP_incoming accepts the device sync without fault, but
CXP_outgoing drains 0 bytes because the transport is not ACTIVATED. Real activation runs through
CXP_active -> cb_cxp_active, which is a DiagnosticLogger callback that reads a logger singleton global
(~BASE+0xac040) and calls nested vtable methods; it must be populated for activation to complete and arm
the periodic sync. Alternative path (connext_cxp_outgoing) needs the JNI manager wrapper {[0]=cxp} AND a
populated protocol vtable at cxp[0x18]/[0x84]/[0x94]/[0x398] (currently null -> calls pc=0).
TODO: wire activation (logger), then feed()/drain() bridge to the live RFCOMM socket in btuuid.py.
"""

import sys; sys.argv=['x']; sys.path.insert(0,'.')
import cxpemu, struct
from unicorn import *
from unicorn.arm_const import *
e=cxpemu.Emu('fltplan_apk/so/lib/armeabi-v7a/libDCI_CONNEXT.so'); mu=e.mu
e.stub("cb_cxp_log","cxp_sys_log","cxp_rprt_assert","cb_cxp_active")
OPS=0x51000000; mu.mem_map(OPS,0x4000,UC_PROT_ALL)
ot=e.malloc(0x1000)
for off in range(0,0x1000,4): e.w32(ot+off,(OPS+off)|1)
tcfg=e.malloc(16); mu.mem_write(tcfg, struct.pack('<BxBxBxHHH',1,3,1,1024,1500,150))
physlog=[]
def oh(mu,a,s,u):
    if OPS<=a<OPS+0x4000:
        off=a-OPS
        if off==0x2ac: e.native_return(6)
        elif off==0x2e8: e.native_return(tcfg)
        else:
            physlog.append((off,mu.reg_read(UC_ARM_REG_R0),mu.reg_read(UC_ARM_REG_R1),mu.reg_read(UC_ARM_REG_R2)))
            e.native_return(e.malloc(0x200))
mu.hook_add(UC_HOOK_CODE,oh)
ctx=e.malloc(0x400); mu.mem_write(ctx,b'\x00'*0x400); e.w32(ctx,ot)
cfg=e.malloc(12); mu.mem_write(cfg,struct.pack('<6H',1,3,1,1024,1500,150))
path=e.malloc(16); mu.mem_write(path,b'/tmp/cxp\x00')
cxp=e.call(e.addr_of['connext_cxp_new'],(ctx,cfg,6,path),timeout=60_000_000)
def u32(a): return struct.unpack('<I',bytes(mu.mem_read(a,4)))[0]
faults=[]
def bad(mu,acc,addr,size,val,ud): faults.append((acc,hex(addr),hex(mu.reg_read(UC_ARM_REG_PC)))); return False
for h in (UC_HOOK_MEM_READ_UNMAPPED,UC_HOOK_MEM_WRITE_UNMAPPED,UC_HOOK_MEM_FETCH_UNMAPPED): mu.hook_add(h,bad)
IBUF=e.malloc(512); OBUF=e.malloc(512); MSG=e.malloc(16)
def feed(data):
    faults.clear(); physlog.clear(); mu.mem_write(IBUF,data)
    e.call(e.addr_of['CXP_msg_init'],(MSG,IBUF,IBUF+len(data),0))
    r=e.call(e.addr_of['CXP_incoming'],(cxp,MSG),timeout=30_000_000)
    return r
def drain(maxlen=256):
    faults.clear(); physlog.clear(); mu.mem_write(OBUF,b'\x00'*maxlen)
    e.call(e.addr_of['CXP_msg_init'],(MSG,OBUF,OBUF+maxlen,0))
    r=e.call(e.addr_of['CXP_outgoing'],(cxp,MSG),timeout=30_000_000)
    m=struct.unpack('<4I',bytes(mu.mem_read(MSG,16))); n=m[0]-m[1] if m[0]>=m[1] else 0
    return r, bytes(mu.mem_read(OBUF,min(max(n,0),96)))
print("cxp",hex(cxp))
devsync=bytes.fromhex('c001160003010025400201000410 27ffff445e5800 8a'.replace(' ',''))
try:
    r=feed(devsync); print("CXP_incoming(devsync)=",hex(r),"faults",faults[:2],"phys",[(hex(o),) for o,a,bb,c in physlog[:4]])
except Exception as ex: print("incoming EXC",str(ex)[:55],"pc",hex(mu.reg_read(UC_ARM_REG_PC)),"faults",faults[:3])
for i in range(2):
    try:
        r,out=drain(); print(f"drain{i}: CXP_outgoing={hex(r)} out({len(out)})={out.hex(' ')} faults={faults[:2]}")
    except Exception as ex: print(f"drain{i} EXC",str(ex)[:55],"pc",hex(mu.reg_read(UC_ARM_REG_PC)),"faults",faults[:3]); break
