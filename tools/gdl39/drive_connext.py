import sys; sys.argv=['x']; sys.path.insert(0,'.')
import cxpemu, struct
from unicorn import *
from unicorn.arm_const import *
e=cxpemu.Emu('fltplan_apk/so/lib/armeabi-v7a/libDCI_CONNEXT.so')
mu=e.mu
# ops-table trap region: each 4-byte slot is a unique trap addr; calls through it are logged
OPS=0x51000000; OPSZ=0x2000
mu.mem_map(OPS, OPSZ, UC_PROT_ALL)
# build ops table in heap: 0x400 entries each pointing at OPS+off|1
ops_table=e.malloc(0x800)
for off in range(0,0x800,4):
    e.w32(ops_table+off, (OPS+off)|1)
# ctx: connext_cxp_new reads ctx[0]=ops_table; give some slack
ctx=e.malloc(0x400); mu.mem_write(ctx, b'\x00'*0x400)
e.w32(ctx, ops_table)   # ctx->[0] = ops table
ops_calls=[]
def ops_hook(mu, addr, size, ud):
    if OPS<=addr<OPS+OPSZ:
        off=(addr-OPS)
        a=[mu.reg_read(r) for r in (UC_ARM_REG_R0,UC_ARM_REG_R1,UC_ARM_REG_R2,UC_ARM_REG_R3)]
        ops_calls.append((off,tuple(a)))
        # return a fresh heap buffer (covers alloc-type callbacks); harmless for others
        ret=e.malloc(0x200)
        e.native_return(ret)
mu.hook_add(UC_HOOK_CODE, ops_hook)
faults=[]
def badmem(mu,acc,addr,size,val,ud):
    faults.append((acc,addr,mu.reg_read(UC_ARM_REG_PC))); return False
for h in (UC_HOOK_MEM_READ_UNMAPPED,UC_HOOK_MEM_WRITE_UNMAPPED,UC_HOOK_MEM_FETCH_UNMAPPED):
    mu.hook_add(h, badmem)
e.stub("cb_cxp_log","cxp_sys_log","cxp_rprt_assert")
e.verbose=True
print("calling connext_cxp_new(ctx, 0, 0, 0)")
try:
    r=e.call(e.addr_of['connext_cxp_new'], (ctx,0,0,0), timeout=20_000_000)
    print("connext_cxp_new ret:", hex(r))
except Exception as ex:
    print("stopped:", ex, "pc=",hex(mu.reg_read(UC_ARM_REG_PC)))
print("\nops-table offsets called (in order):")
for off,a in ops_calls[:40]:
    print(f"  ops[{off:#x}]  args={[hex(x) for x in a]}")
if faults: print("faults:", [(f[0],hex(f[1]),hex(f[2])) for f in faults[:5]])
