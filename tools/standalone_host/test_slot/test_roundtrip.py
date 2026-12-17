"""Exercise the real guest handlers with independent register banks and a
shared slot. Model the narrow hardware status register and CP15 requests.
This is not a simulation of the MiSTer peripherals or its cache controller.
"""
from pathlib import Path
import random,struct,ctypes,json
import unicorn as u
from unicorn.arm_const import *
from capstone import Cs, CS_ARCH_ARM, CS_MODE_ARM
import build
CTRL=0xd7ffffc
IO=0x4000000
dtcm=0x27e0000
irq={7:0x1fb0,9:0xffff06d8}
R=[UC_ARM_REG_R0+i for i in range(13)]+[UC_ARM_REG_SP,UC_ARM_REG_LR]
rng=random.Random(1948)
def w(m,a,v):m.mem_write(a,struct.pack('<I',v))
def get(m,a):return struct.unpack('<I',m.mem_read(a,4))[0]
def vram_write(m,kind,a,size,value,ctx):
 assert 0x4000240<=a<=a+size-1<=0x4000249, 'Invalid H3D VRAM register write'
def stage_io(m,kind,a,size,value,ctx):
 system,n=ctx
 assert a==CTRL and size==4
 if kind==u.UC_MEM_READ:
    w(m,a,0x534ca000|int(system.valid)<<12|system.cmd<<8|system.stages[9]<<4|system.stages[7])
 else:
    assert n==7 or not system.c1&1,'MPU would drop the slot control write'
    system.stages[n]=value&15
    system.trace[n].append(value&15)
    if getattr(system,'cancel_race',False) and n==9 and value in (1,2):
        system.stages[7]=1 if value==1 else 14
    if system.cmd==1:
        if value==2:system.valid=False
        if list(system.stages.values())==[10,10]:system.valid=True
def cp(m,addr,size,ctx):
 system,op=ctx
 if op.mnemonic=='mrc':
    rd=op.op_str.split(', ')[2]
    v=system.c1 if 'c1, c0' in op.op_str else system.dtcm if op.op_str.endswith('#0') else 0x20
    m.reg_write(R[int(rd[1:])],v)
 else:
    if 'c1, c0' in op.op_str:system.c1=m.reg_read(R[int(op.op_str.split(', ')[2][1:])])
    if 'c7, c14' in op.op_str:system.flush.add(m.reg_read(R[0]))
 m.reg_write(UC_ARM_REG_PC,addr+4)
def seed(m,n):
 old=[rng.getrandbits(32) for _ in R]
 old[13]=0x380ff88 if n==7 else dtcm+0x3f80
 for mode in [0xdf,0xd3,0xd2]:
    m.reg_write(UC_ARM_REG_CPSR,mode)
    m.reg_write(UC_ARM_REG_SP,rng.getrandbits(30)<<2)
    m.reg_write(UC_ARM_REG_LR,rng.getrandbits(32))
    if mode==0xd3:m.reg_write(UC_ARM_REG_SPSR,0x6000001f)
 for k,v in zip(R,old):m.reg_write(k,v)
 m.reg_write(UC_ARM_REG_SPSR,rng.choice([0x6000001f,0x8000003f,0xa0000013]))
 for a,l in regions[n]:
    m.mem_write(a,rng.randbytes(l))
 m.mem_write(IO+0xb0,rng.randbytes(48))
 w(m,IO+4,193<<16)
 w(m,IO+0x210,0x20001|(rng.getrandbits(7)<<1));w(m,IO+0x214,1)
 if n==9:
    m.mem_write(IO+0x240,rng.randbytes(10))
 else:
    w(m,IO+0x500,0x807a)
def cpu_regs(m):
 r=[m.reg_read(i)for i in R]+[m.reg_read(UC_ARM_REG_SPSR)]
 for mode in [0xdf,0xd3]:
    m.reg_write(UC_ARM_REG_CPSR,mode)
    r+=[m.reg_read(UC_ARM_REG_SP),m.reg_read(UC_ARM_REG_LR)]
    if mode==0xd3:r.append(m.reg_read(UC_ARM_REG_SPSR))
 m.reg_write(UC_ARM_REG_CPSR,0xd2)
 return r
regions={9:[(0x2000000,0x400000),(0,0x8000),(dtcm,0x4000),(0x3010000,0x8000),(0x5000000,2048),(0x7000000,2048),(0x6800000,0xa4000)],7:[(0x3800000,0x10000)]}
class Rig:
 def __init__(self):
    self.mem=ctypes.create_string_buffer(8<<20)
    self.c1=0x5707d
    self.dtcm=dtcm+10
    self.valid=False
    self.cpus={}
    for n in [7,9]:
        m=self.cpus[n]=u.Uc(u.UC_ARCH_ARM,u.UC_MODE_ARM)
        m.ctl_set_cpu_model(UC_CPU_ARM_946 if n==9 else UC_CPU_ARM_TI925T)
        m.mem_map_ptr(0xd000000,8<<20,u.UC_PROT_ALL,ctypes.addressof(self.mem))
        m.mem_map(IO,0x10000)
        v=0xffff0000 if n==9 else 0
        m.mem_map(v,0x4000)
        orig,b,l,h=build.images(n)
        m.mem_write(v,b);m.mem_write(v+24,b[0x818:0x81c])
        assert b[:0x818]==orig[:0x818] and b[h:]==orig[h:]
        for a,size in regions[n]:m.mem_map(a,max(size,4096))
        m.hook_add(u.UC_HOOK_MEM_WRITE,vram_write,None,begin=IO+0x240,end=IO+0x24b)
        m.hook_add(u.UC_HOOK_MEM_READ|u.UC_HOOK_MEM_WRITE,stage_io,(self,n),begin=CTRL,end=CTRL+3)
        for op in Cs(CS_ARCH_ARM,CS_MODE_ARM).disasm(b[0x820:h],v+0x820):
            if op.mnemonic in ('mrc','mcr'):m.hook_add(u.UC_HOOK_CODE,cp,(self,op),begin=op.address,end=op.address)
        seed(m,n)
 def run(self,cmd,who=(9,7),expect=10):
    self.stages={9:0,7:0}; self.trace={7:[],9:[]};self.flush=set();self.cmd=cmd
    pc={9:0xffff0018,7:0x18}
    for j in range(2000):
        for n in who:
            m=self.cpus[n]
            if pc[n]==irq[n]:continue
            m.emu_start(pc[n],irq[n],count=19000)
            pc[n]=m.reg_read(UC_ARM_REG_PC)
        if all(pc[i]==irq[i]for i in who):break
    else:raise AssertionError((self.trace,pc))
    if expect is not None:assert all(self.stages[i]==expect for i in who),(self.trace,pc)
    return self.trace
 def snap(self):
    return {n:dict(reg=cpu_regs(m),data={a:bytes(m.mem_read(a,l))for a,l in regions[n]},dma=bytes(m.mem_read(IO+0xb0,48)),vram=bytes(m.mem_read(IO+0x240,12)),ie=get(m,IO+0x210))for n,m in self.cpus.items()}
 def check(self,t):
    cur=self.snap()
    for n in self.cpus:
        assert t[n]['reg']==cur[n]['reg'],(n,[(k,hex(l),hex(r))for k,(l,r)in enumerate(zip(t[n]['reg'],cur[n]['reg'])) if l!=r])
        for key in ('dma','vram','ie'):assert t[n][key]==cur[n][key],(n,key)
        sp=t[n]['reg'][13]
        for a,x in t[n]['data'].items():
            y=cur[n]['data'][a]
            # Exception entry may consume scratch below the IRQ stack pointer.
            if a<=sp<a+len(x):assert x[:sp-a-60]==y[:sp-a-60] and x[sp-a:]==y[sp-a:],(n,a)
            else:assert x==y,(n,a)
    assert self.c1==0x5707d
    assert get(self.cpus[7],IO+0x500)==0x807a
def imported():
    s=Rig()
    addr=[IO+engine+reg for engine in (0,0x1000) for reg in (8,12,0x48,0x50,0x6c,0)]
    for i,k in enumerate(addr):w(s.cpus[9],k,0x1050000+i)
    w(s.cpus[9],IO+0x304,0x820f)
    w(s.cpus[9],IO+0x60,0xfeedf72d)  # include status bits and a different neighbor
    w(s.cpus[9],IO+0x1050,0xff)
    w(s.cpus[9],IO+0x1054,5)
    # Exercise empty pages, group boundaries and a lone high bit.
    for base in (0x2000000,0x6800000):
        s.cpus[9].mem_write(base,bytes(34*1024))
        w(s.cpus[9],base+32*1024-4,0x80000000)
    s.cpus[9].mem_write(0x68a3c00,bytes(1024))
    initial=s.snap()
    s.run(1)
    raw=ctypes.string_at(ctypes.addressof(s.mem),0x500400)
    sig=0x5285d903
    assert struct.unpack_from('<I',raw,0x500170)[0]==0x3150475a
    for index,m in enumerate(struct.unpack_from('<149I',raw,0x500180)):
        sig=((sig>>5)|(sig<<27))&0xffffffff ^ m
        for bit in range(32):
            at=(32*index+bit)*1024
            assert bool(m&(1<<(31-bit)))==(at<0x4a4000 and any(raw[at:at+1024])), (hex(at),hex(m))
    assert struct.unpack_from('<I',raw,0x500174)[0]==sig
    assert get(s.cpus[9],IO+0x1054)==5
    # Two brand new CPUs with newly seeded stacks. Only the payload crosses.
    r=Rig()
    for off,n in ((0,0x4a4000),(0x4b0000,0x1000),(0x4c0000,0xc000),(0x4d0000,0x10000),(0x4e0000,0x8000),(0x500000,0x100),(0x510000,0x100)):
        ctypes.memmove(ctypes.addressof(r.mem)+off,ctypes.addressof(s.mem)+off,n)
    assert ctypes.string_at(ctypes.addressof(r.mem)+0x5000c4,2)==bytes(2)
    ctypes.memmove(ctypes.addressof(r.mem)+0x5000c4,bytes([3,5,1]),3)
    xy=[0x80040+i for i in range(8)]
    ctypes.memmove(ctypes.addressof(r.mem)+0x500100,struct.pack('<8I',*xy),32)
    gx=[0x143f2715,0x71834129,0x71845612,0x61876412,0x3f1f0000,0x7fff]
    ctypes.memmove(ctypes.addressof(r.mem)+0x500120,struct.pack('<6I',*gx),24)
    sent=[]
    r.cpus[9].hook_add(u.UC_HOOK_MEM_WRITE,lambda m,k,a,z,v,d:sent.append((z,v)),begin=IO+0x400,end=IO+0x403)
    w(r.cpus[9],IO+0x60,0xbeef0000)
    w(r.cpus[9],IO+0x54,7)
    w(r.cpus[9],IO+0x1054,16)
    before=r.snap()
    assert not r.valid
    r.run(2,expect=14); r.check(before)
    r.dtcm+=0x4000
    r.run(8,expect=14);r.check(before)
    r.dtcm-=0x4000
    assert get(r.cpus[9],IO+0x1054)==16
    assert sent==[]
    assert get(r.cpus[9],IO+0x60)==0xbeef0000
    r.run(8,who=(7,9));r.check(initial)
    assert [get(r.cpus[9], IO+x) for x in (0x330,0x334,0x338,0x33c,0x350,0x354)]==gx
    assert sent==[(4,0)]*128
    assert get(r.cpus[9],IO+0x60)==0xbeef472d
    assert get(r.cpus[9],IO+0x54)==3 and get(r.cpus[9],IO+0x1054)==5
    w(r.cpus[9],IO+0x1054,16)
    assert [get(r.cpus[9],k)for k in addr]==[0xff if k==IO+0x1050 else 0x1050000+i for i,k in enumerate(addr)]
    assert get(r.cpus[9],IO+0x304)==0x820f
    for n,m in r.cpus.items():seed(m,n)
    r.run(8);r.check(initial)
    assert get(r.cpus[9],IO+0x1054)==5
    assert [get(r.cpus[9],IO+x+0x10+4*i)for x in (0,0x1000) for i in range(4)]==xy
    print('PASS all eight background positions')
    print('PASS both mirrored fade factors survive a full blackout')
    print('PASS cross-session CPU import, CP15 guard, both display banks, screen order and second import')
def tests():
 s=Rig(); initial=s.snap()
 s.run(2,expect=14);s.check(initial)
 s.run(3);s.check(initial)
 s.run(5);s.check(initial)
 s.run(6);s.check(initial)
 s.run(1,who=(7,),expect=14);s.check(initial)
 s.cancel_race=True
 s.run(1,who=(9,),expect=14);s.check(initial)
 assert s.trace[9]==[1,2,14] and not s.valid
 s.cancel_race=False
 for reg,flag in ((0x1a0,0x80),(0x1a0,0x40),(0x1a4,0x80000000)):
    for m in s.cpus.values():w(m,IO+reg,flag)
    s.run(1,expect=0);s.check(initial)
    for m in s.cpus.values():w(m,IO+reg,0)
 w(s.cpus[9],IO+0x350,0x12345678)
 w(s.cpus[9],IO+0x60,0x4f1d)
 saved=s.run(1)
 w(s.cpus[9],IO+0x60,0)
 assert s.valid and len(s.flush)==128
 s.check(initial)
 for m in s.cpus.values():w(m,IO+0x214,0)
 s.run(2,expect=0)
 for m in s.cpus.values():w(m,IO+0x214,1)
 for n,m in s.cpus.items():seed(m,n)
 changed=s.snap()
 s.dtcm+=0x4000
 s.run(2,expect=14);s.check(changed)
 s.dtcm-=0x4000
 loaded=s.run(2,who=(7,9));s.check(initial)
 assert get(s.cpus[9],IO+0x60)==0x4f1d
 assert get(s.cpus[9],IO+0x350)==0x12345678  # no mirror
 for n,m in s.cpus.items():seed(m,n)
 s.run(2);s.check(initial)
 for n,m in s.cpus.items():seed(m,n)
 newest=s.snap()
 s.run(1,who=(7,9));s.check(newest)
 for n,m in s.cpus.items():seed(m,n)
 s.run(2);s.check(newest)
 return dict(save=saved,load=loaded,region_bytes=sum(l for t in regions.values() for a,l in t),cache_indices=len(s.flush),cases=['empty','ping','vblank','bank probe','missing peer','late cancellation','SPI busy','SPI held','ROM busy','capture','not VBlank','configuration mismatch','load','retry','replace','load replacement'])
if __name__=='__main__':print(json.dumps(tests(),indent=2));imported()
