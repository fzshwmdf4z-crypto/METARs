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
        # enable VFP/NEON (the lib uses hardware float); else vldr/vcvt = invalid insn
        self.mu.reg_write(UC_ARM_REG_C1_C0_2, self.mu.reg_read(UC_ARM_REG_C1_C0_2) | (0xf<<20))
        self.mu.reg_write(UC_ARM_REG_FPEXC, 0x40000000)
        self.STACK=0x70000000; self.STACK_SZ=0x200000
        self.HEAP=0x60000000;  self.HEAP_SZ=0x800000; self.heap_ptr=self.HEAP
        self.TRAP=0x50000000;  self.TRAP_SZ=0x4000
        self.STOP=0xAAAA0000
        self.trap_by_name={}; self.name_by_trap={}; self._resume=None; self.stubs={}; self.files={}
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
    def _cstr(self, addr, maxn=0x1000):
        out=b''
        while len(out)<maxn:
            c=bytes(self.mu.mem_read(addr+len(out),1))
            if c==b'\x00': break
            out+=c
        return out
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
    def stub(self, *names, ret=0):
        """Force internal functions (by symbol name) to return `ret` immediately."""
        for n in names:
            a=self.addr_of.get(n)
            if a is not None: self.stubs[a]=ret
    def _code_hook(self, mu, addr, size, ud):
        if self.TRAP<=addr<self.TRAP+self.TRAP_SZ:
            nm=self.name_by_trap.get(addr) or self.name_by_trap.get(addr&~1)
            self._handle_import(nm)
        elif addr in self.stubs:
            self.native_return(self.stubs[addr])
    def native_return(self, val=0):
        """Return from an emulated native/callback stub: schedule a resume at LR
        (Thumb) and stop the engine so call() can restart cleanly."""
        lr=self.mu.reg_read(UC_ARM_REG_LR)
        if val is not None: self.mu.reg_write(UC_ARM_REG_R0, val&0xffffffff)
        self._resume=lr&~1
        self.mu.emu_stop()
    def _ret(self, val=0):
        self.native_return(val)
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
            self.mu.mem_write(a[0], bytes(self.mu.mem_read(a[1],a[2]))); return self._ret(a[0])
        if nm in ('__aeabi_memclr','__aeabi_memclr4','__aeabi_memclr8'):
            self.mu.mem_write(a[0], b'\x00'*a[1]); return self._ret(a[0])
        if nm=='memcmp':
            x=bytes(self.mu.mem_read(a[0],a[2])); y=bytes(self.mu.mem_read(a[1],a[2]))
            return self._ret(0 if x==y else (1 if x>y else 0xffffffff))
        if nm=='memchr':
            buf=bytes(self.mu.mem_read(a[0],a[2])); i=buf.find(a[1]&0xff)
            return self._ret(0 if i<0 else a[0]+i)
        if nm in ('strncpy',):
            src=self._cstr(a[1], a[2]); src=src[:a[2]]
            self.mu.mem_write(a[0], src + b'\x00'*(a[2]-len(src))); return self._ret(a[0])
        if nm in ('strlen','__strlen_chk'):
            return self._ret(len(self._cstr(a[0])))
        if nm in ('strcmp','strncmp'):
            n=a[2] if nm=='strncmp' else 0x1000
            x=self._cstr(a[0],n); y=self._cstr(a[1],n)
            return self._ret(0 if x==y else (1 if x>y else 0xffffffff))
        if nm in ('strcat','__strcat_chk'):
            dst=self._cstr(a[0]); src=self._cstr(a[1])
            self.mu.mem_write(a[0]+len(dst), src+b'\x00'); return self._ret(a[0])
        if nm in ('strstr',):
            h=self._cstr(a[0]); n=self._cstr(a[1]); i=h.find(n)
            return self._ret(0 if i<0 else a[0]+i)
        if nm in ('__errno',):
            return self._ret(self.STOP & ~0xfff)  # a dummy writable errno slot
        if nm in ('__stack_chk_fail','abort','raise','__assert2'):
            raise RuntimeError("native abort via "+str(nm))
        if nm in ('time',): return self._ret(0x66000000)
        if nm in ('lrand48',): return self._ret(0x12345678)
        if nm=='gettimeofday':
            if a[0]: self.mu.mem_write(a[0], struct.pack('<II', 0x66000000, 0))
            return self._ret(0)
        # filesystem / NV storage: in-memory, empty (fresh, unbonded device)
        if nm in ('access','stat'): return self._ret(0xffffffff)   # ENOENT
        if nm=='fopen':
            path=self._cstr(a[0]).decode('latin1','replace')
            h=0x7F000000 + len(self.files) + 1
            self.files[h]={'path':path,'rand':('random' in path)}
            return self._ret(h)
        if nm=='opendir': return self._ret(0)                      # NULL dir
        if nm=='fread':                                            # ptr,size,nmemb,stream
            n=a[1]*a[2]; f=self.files.get(a[3])
            if f and f['rand']:
                import os; self.mu.mem_write(a[0], os.urandom(n)); return self._ret(a[2])
            return self._ret(0)                                    # NV file: EOF/empty
        if nm in ('fgets','__fgets_chk','readdir'): return self._ret(0)
        if nm=='fwrite': return self._ret(a[2])                    # pretend full write
        if nm in ('fclose','fseek','fflush','closedir','close'): return self._ret(0)
        if nm=='ftell': return self._ret(0)
        if nm=='ferror': return self._ret(0)
        if nm in ('srand48','__cxa_atexit','__cxa_finalize','printf','fprintf',
                  'dl_unwind_find_exidx','__stack_chk_guard'):
            return self._ret(0)
        # default: no-op returning 0
        return self._ret(0)
    # ---- call ----
    def call(self, func_addr, args=(), timeout=5_000_000):
        regs=[UC_ARM_REG_R0,UC_ARM_REG_R1,UC_ARM_REG_R2,UC_ARM_REG_R3]
        for i,v in enumerate(args[:4]): self.mu.reg_write(regs[i], v&0xffffffff)
        sp=self.STACK+self.STACK_SZ-0x1000
        extra=args[4:]
        if extra:
            import struct as _st
            # AAPCS: args 5+ on stack at [sp],[sp+4],...; keep sp 8-byte aligned
            area=(len(extra)*4 + 7)&~7
            sp-=area
            self.mu.mem_write(sp, b''.join(_st.pack('<I', v&0xffffffff) for v in extra))
        self.mu.reg_write(UC_ARM_REG_SP, sp)
        self.mu.reg_write(UC_ARM_REG_LR, self.STOP|1)
        self.mu.reg_write(UC_ARM_REG_CPSR, self.mu.reg_read(UC_ARM_REG_CPSR)|(1<<5))
        pc=(func_addr&~1)|1  # thumb
        # Run in segments: a trap handler calls native_return() -> sets _resume and
        # emu_stop(); we then restart at the (Thumb) return address. Natural return
        # lands on STOP with _resume still None.
        while True:
            self._resume=None
            self.mu.emu_start(pc, self.STOP, timeout=timeout)
            if self._resume is None:
                break
            pc=self._resume|1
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
