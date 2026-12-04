import sys; sys.argv=['x']; sys.path.insert(0,'.')
import cxpemu, bisect
from unicorn import *
from unicorn.arm_const import *
e=cxpemu.Emu('fltplan_apk/so/lib/armeabi-v7a/libDCI_CONNEXT.so'); mu=e.mu
e.stub("cb_cxp_log","cxp_sys_log","cxp_rprt_assert")
# symbol starts for naming
starts=sorted(e.addr_of.values()); name_at={v:k for k,v in e.addr_of.items()}
OPS=0x51000000; mu.mem_map(OPS,0x2000,UC_PROT_ALL)
ops_table=e.malloc(0x800)
for off in range(0,0x800,4): e.w32(ops_table+off,(OPS+off)|1)
ctx=e.malloc(0x400); mu.mem_write(ctx,b'\x00'*0x400); e.w32(ctx,ops_table)
def ops_hook(mu,addr,size,ud):
    if OPS<=addr<OPS+0x2000: e.native_return(e.malloc(0x200))
mu.hook_add(UC_HOOK_CODE, ops_hook)
# function-entry tracer
trace=[]
base=e.base
def ftrace(mu,addr,size,ud):
    a=addr-base
    if (addr in name_at):
        trace.append((len(trace), name_at[addr], mu.reg_read(UC_ARM_REG_SP)))
mu.hook_add(UC_HOOK_CODE, ftrace)
r=e.call(e.addr_of['connext_cxp_new'],(ctx,0,0,0), timeout=30_000_000)
print("ret",hex(r),"  entries:",len(trace))
# print the call sequence (named), compressed with depth from sp
print("\n== function entry sequence (name @ depth) ==")
prev_sp=None
for i,(n,nm,sp) in enumerate(trace):
    print(f"  {i:3d} sp={sp&0xffff:#06x}  {nm}")
