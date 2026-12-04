"""Unicorn harness to emulate libDCI_CONNEXT.so (ARM Thumb, Android/bionic)."""
import struct, sys
from unicorn import *
from unicorn.arm_const import *
from elftools.elf.elffile import ELFFile

R_ARM_ABS32=2; R_ARM_GLOB_DAT=21; R_ARM_JUMP_SLOT=22; R_ARM_RELATIVE=23

class Emu:
    def __init__(self, path, base=0x10000000, verbose=False):
        self.base=base; self.verbose=verbose
        self.elf=ELFFile(open(path,'rb'))
        self.mu=Uc(UC_ARCH_ARM, UC_MODE_THUMB)
        self.STACK=0x70000000; self.STACK_SZ=0x200000
        self.HEAP=0x60000000;  self.HEAP_SZ=0x800000; self.heap_ptr=self.HEAP
        self.TRAP=0x50000000;  self.TRAP_SZ=0x4000
        self.STOP=0xAAAA0000
        self.trap_by_name={}; self.name_by_trap={}
        self._map_image(); self._map_aux(); self._symbols(); self._relocate(); self._hooks()
    # ---- memory ----
    def _map_image(self):
        top=0
        for seg in self.elf.iter_segments():
            if seg['p_type']=='PT_LOAD':
                top=max(top, seg['p_vaddr']+seg['p_memsz'])
        size=(top+0xfff)&~0xfff
        self.mu.mem_map(self.base, size, UC_PROT_ALL)
        for seg in self.elf.iter_segments():
            if seg['p_type']=='PT_LOAD':
                self.mu.mem_write(self.base+seg['p_vaddr'], seg.data())
        self.image_size=size
    def _map_aux(self):
        self.mu.mem_map(self.STACK, self.STACK_SZ, UC_PROT_ALL)
        self.mu.mem_map(self.HEAP, self.HEAP_SZ, UC_PROT_ALL)
        self.mu.mem_map(self.TRAP, self.TRAP_SZ, UC_PROT_ALL)
        self.mu.mem_map(self.STOP & ~0xfff, 0x1000, UC_PROT_ALL)
    # ---- symbols ----
    def _symbols(self):
        self.dsym=self.elf.get_section_by_name('.dynsym')
        self.syms=list(self.dsym.iter_symbols())
        self.addr_of={}
        for s in self.syms:
            if s.name and s['st_shndx']!='SHN_UNDEF':
                self.addr_of[s.name]=self.base+(s['st_value']&~1)
        # assign trap addrs to undefined symbols
        t=self.TRAP
        for s in self.syms:
            if s.name and s['st_shndx']=='SHN_UNDEF' and s.name not in self.trap_by_name:
                self.trap_by_name[s.name]=t; self.name_by_trap[t]=s.name; t+=4
    def r32(self,a): return struct.unpack('<I', self.mu.mem_read(a,4))[0]
    def w32(self,a,v): self.mu.mem_write(a, struct.pack('<I', v&0xffffffff))
    def _relocate(self):
        for secn in ('.rel.dyn','.rel.plt'):
            sec=self.elf.get_section_by_name(secn)
            if not sec: continue
            for r in sec.iter_relocations():
                off=self.base+r['r_offset']; typ=r['r_info_type']; si=r['r_info_sym']
                if typ==R_ARM_RELATIVE:
                    self.w32(off, self.r32(off)+self.base)
                elif typ in (R_ARM_GLOB_DAT,R_ARM_JUMP_SLOT,R_ARM_ABS32):
                    s=self.syms[si]; nm=s.name
                    if s['st_shndx']!='SHN_UNDEF':
                        val=self.base+s['st_value']
                    else:
                        val=self.trap_by_name.get(nm, self.TRAP) | 1  # thumb-bit so PLT stays thumb
                    if typ==R_ARM_ABS32: val=(val+self.r32(off))&0xffffffff
                    self.w32(off, val)
    # ---- heap ----
    def malloc(self,n):
        p=self.heap_ptr; self.heap_ptr=(self.heap_ptr+n+7)&~7; return p
    # ---- import hook ----
    def _hooks(self):
        self.mu.hook_add(UC_HOOK_CODE, self._code_hook)
    def _code_hook(self, mu, addr, size, ud):
        if self.TRAP<=addr<self.TRAP+self.TRAP_SZ:
            nm=self.name_by_trap.get(addr) or self.name_by_trap.get(addr&~1)
            self._handle_import(nm)
    def _ret(self, val=0):
        lr=self.mu.reg_read(UC_ARM_REG_LR)
        if val is not None: self.mu.reg_write(UC_ARM_REG_R0, val&0xffffffff)
        # stay thumb
        cpsr=self.mu.reg_read(UC_ARM_REG_CPSR)|(1<<5)
        self.mu.reg_write(UC_ARM_REG_CPSR, cpsr)
        self.mu.reg_write(UC_ARM_REG_PC, lr&~1)
    def _args(self,n=4):
        return [self.mu.reg_read(r) for r in (UC_ARM_REG_R0,UC_ARM_REG_R1,UC_ARM_REG_R2,UC_ARM_REG_R3)][:n]
    def _handle_import(self, nm):
        a=self._args()
        if self.verbose: print("  [import]", nm, [hex(x) for x in a])
        if nm in ('malloc','calloc'):
            n=a[0] if nm=='malloc' else a[0]*a[1]
            p=self.malloc(n)
            if nm=='calloc': self.mu.mem_write(p, b'\x00'*n)
            return self._ret(p)
        if nm=='free': return self._ret(0)
        if nm in ('memset','__memset_chk'):
            self.mu.mem_write(a[0], bytes([a[1]&0xff])*a[2]); return self._ret(a[0])
        if nm in ('memcpy','__memcpy_chk','__aeabi_memcpy','__aeabi_memcpy4','__aeabi_memcpy8','memmove','__memmove_chk'):
            self.mu.mem_write(a[0], self.mu.mem_read(a[1],a[2])); return self._ret(a[0])
        if nm=='__aeabi_memclr':
            self.mu.mem_write(a[0], b'\x00'*a[1]); return self._ret(a[0])
        if nm=='memcmp':
            x=self.mu.mem_read(a[0],a[2]); y=self.mu.mem_read(a[1],a[2])
            return self._ret(0 if x==y else (1 if x>y else 0xffffffff))
        if nm in ('__errno',):
            return self._ret(self.STOP & ~0xfff)  # a dummy writable errno slot
        if nm in ('__stack_chk_fail','abort','raise','__assert2'):
            raise RuntimeError("native abort via "+str(nm))
        if nm in ('time',): return self._ret(0x66000000)
        if nm in ('lrand48',): return self._ret(0x12345678)
        if nm in ('srand48','__cxa_atexit','__cxa_finalize','gettimeofday','printf','fprintf',
                  'dl_unwind_find_exidx','__stack_chk_guard'):
            return self._ret(0)
        # default: no-op returning 0
        return self._ret(0)
    # ---- call ----
    def call(self, func_addr, args=(), timeout=5_000_000):
        regs=[UC_ARM_REG_R0,UC_ARM_REG_R1,UC_ARM_REG_R2,UC_ARM_REG_R3]
        for i,v in enumerate(args[:4]): self.mu.reg_write(regs[i], v&0xffffffff)
        self.mu.reg_write(UC_ARM_REG_SP, self.STACK+self.STACK_SZ-0x1000)
        self.mu.reg_write(UC_ARM_REG_LR, self.STOP|1)
        start=(func_addr&~1)|1  # thumb
        self.mu.reg_write(UC_ARM_REG_CPSR, self.mu.reg_read(UC_ARM_REG_CPSR)|(1<<5))
        self.mu.emu_start(func_addr|1, self.STOP, timeout=timeout)
        return self.mu.reg_read(UC_ARM_REG_R0)

if __name__=='__main__':
    SO='fltplan_apk/so/lib/armeabi-v7a/libDCI_CONNEXT.so'
    e=Emu(SO, verbose=True)
    # oracle test: cxp_t_checksum over the device ACK's first 7 bytes -> 0x32
    frame=bytes.fromhex('c0 01 08 00 02 02 01')
    buf=e.malloc(32); e.mu.mem_write(buf, frame)
    cs=e.addr_of['cxp_t_checksum']
    r=e.call(cs, (buf, 7))
    print(f"cxp_t_checksum(ACK,7) = {r&0xff:#x}  (expect 0x32)  {'PASS' if (r&0xff)==0x32 else 'FAIL'}")
    # second: over hello first 7 bytes
    hello=bytes.fromhex('c0 01 16 00 03 01 00')
    e.mu.mem_write(buf, hello)
    r2=e.call(cs,(buf,7)); 
    man=(-sum(hello))&0xff
    print(f"cxp_t_checksum(hello7) = {r2&0xff:#x}  manual={man:#x}  {'PASS' if (r2&0xff)==man else 'FAIL'}")
