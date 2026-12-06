"""Read-only checks for this three-part Zynq-7000 boot image."""
from pathlib import Path
import hashlib
import struct
import sys

path=Path(sys.argv[1])
data=path.read_bytes()
def u32(offset): return struct.unpack_from('<I',data,offset)[0]
assert u32(0x20)==0xaa995566, 'Width detection word'
assert u32(0x24)==0x584c4e58, 'Zynq image ID'
assert sum(struct.unpack_from('<11I',data,0x20)) & 0xffffffff == 0xffffffff, 'Boot header checksum'
iht=u32(0x98)
assert u32(iht+4)==3, 'Exactly three image partitions required'
pht=u32(0x9c)
parts=[]
for i,name in enumerate(['fsbl','pl_bitstream','arm_handoff']):
    words=struct.unpack_from('<16I',data,pht+i*64)
    assert sum(words)&0xffffffff==0xffffffff, f'{name} partition header checksum'
    begin=words[5]*4
    end=begin+words[2]*4
    assert 0<begin<end<=len(data), f'{name} file range'
    assert words[6]&0x30 == (0x20 if i==1 else 0x10), f'{name} PS/PL destination'
    if i==0:
        assert words[3]==words[4]==0, 'FSBL must run from OCM zero'
        assert words[2]*4<0x30000, 'FSBL must fit lower OCM'
    if i==2:
        assert words[3]==words[4]==0x100000, 'ARM app must run at DDR address 1MB'
    parts.append((begin,end,name))
for previous,current in zip(parts,parts[1:]):
    assert previous[1]<=current[0], 'Boot image file partitions overlap'
for begin,end,name in parts:
    print(f'{name}: file [{begin:#x},{end:#x}), {end-begin} bytes')
print('BOOT_HEADER_AND_PARTITIONS_PASS')
print('size:',len(data))
print('sha256:',hashlib.sha256(data).hexdigest())
