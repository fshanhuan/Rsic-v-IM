from pathlib import Path
import struct
root=Path(__file__).resolve().parents[1]
for source,name,size,base in [('text.bin','boot_rec.hex',16384,0),('data.bin','boot_rec_dram.hex',32768,0x4000)]:
    data=(root/'sw/build'/source).read_bytes()
    data+=b'\0'*((-len(data))%4)
    words=list(struct.unpack('<'+'I'*(len(data)//4),data)) if data else []
    assert base+len(words)<=size
    mem=[0]*size;mem[base:base+len(words)]=words
    (root/'project_src'/name).write_text(''.join(f'{v:08x}\n' for v in mem),encoding='ascii')
    print(name,len(mem),'words;',len(words),'used')
