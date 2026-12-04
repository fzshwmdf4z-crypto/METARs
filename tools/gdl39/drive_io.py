import sys; sys.argv=['x']; sys.path.insert(0,'.')
import cxpemu
from unicorn import *
from unicorn.arm_const import *
e=cxpemu.Emu('fltplan_apk/so/lib/armeabi-v7a/libDCI_CONNEXT.so'); mu=e.mu
e.stub("cb_cxp_log","cxp_sys_log","cxp_rprt_assert")
OPS=0x51000000; mu.mem_map(OPS,0x2000,UC_PROT_ALL)
ops_table=e.malloc(0x800)
for off in range(0,0x800,4): e.w32(ops_table+off,(OPS+off)|1)
ops_log=[]
def ops_hook(mu,addr,size,ud):
    if OPS<=addr<OPS+0x2000: ops_log.append(addr-OPS); e.native_return(e.malloc(0x200))
mu.hook_add(UC_HOOK_CODE, ops_hook)
ctx=e.malloc(0x400); mu.mem_write(ctx,b'\x00'*0x400); e.w32(ctx,ops_table)
inst=e.call(e.addr_of['connext_cxp_new'],(ctx,0,0,0), timeout=30_000_000)
print("instance:",hex(inst))
heap_before=e.heap_ptr
faults=[]
def badmem(mu,acc,addr,size,val,ud): faults.append((acc,addr,mu.reg_read(UC_ARM_REG_PC))); return False
for h in (UC_HOOK_MEM_READ_UNMAPPED,UC_HOOK_MEM_WRITE_UNMAPPED,UC_HOOK_MEM_FETCH_UNMAPPED): mu.hook_add(h,badmem)
# try to drive outgoing; allocate an output buffer
outbuf=e.malloc(0x400); mu.mem_write(outbuf,b'\x00'*0x400)
for args in [(inst,0,0,0,0),(inst,outbuf,0x400,0,0)]:
    faults.clear(); ops_log.clear()
    # 5th arg via stack: push to stack frame - cxpemu.call only sets r0-r3; put arg5 on stack
    try:
        r=e.call(e.addr_of['connext_cxp_outgoing'], args[:4], timeout=10_000_000)
        print(f"outgoing{args[:4]} -> ret={hex(r)} faults={[(f[0],hex(f[1]),hex(f[2])) for f in faults[:3]]}")
    except Exception as ex:
        print(f"outgoing{args[:4]} EXC {ex} pc={hex(mu.reg_read(UC_ARM_REG_PC))} faults={[(f[0],hex(f[1])) for f in faults[:3]]}")
# scan all heap for a fresh c0 01 frame
data=bytes(mu.mem_read(e.HEAP, min(e.heap_ptr-e.HEAP, 0x700000)))
i=data.find(b'\xc0\x01')
print("c0 01 frame in heap at +%x:"%i, data[i:i+24].hex(' ') if i>=0 else "none")
