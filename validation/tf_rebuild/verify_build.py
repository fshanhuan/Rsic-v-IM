from pathlib import Path
from zipfile import ZipFile
import hashlib,json,re

root=Path(r'D:\scope_tf_rebuild_20261206')
timing=(root/'artifacts/timing_summary.rpt').read_text(errors='replace')
assert 'All user specified timing constraints are met.' in timing
drc=(root/'artifacts/drc.rpt').read_text(errors='replace')
rules={m[0]:int(m[1]) for m in re.findall(r'^\|\s*([A-Z][A-Z0-9_-]+)\s*\|\s*Warning\s*\|[^\n]*?\|\s*(\d+)\s*\|',drc,re.M)}
assert rules=={'DPIP-1':7,'DPOP-1':4,'DPOP-2':4},rules
assert not re.search(r'^\|[^\n]*\|\s*(?:Error|Critical Warning)\s*\|',drc,re.M)
sim=(root/'checks/tb_scope_system.log').read_text(errors='replace')
assert 'SCOPE_SYSTEM_PASS' in sim and 'FATAL' not in sim
with ZipFile(root/'artifacts/scope_rec.xsa') as z:
    ps=[n for n in z.namelist() if n.endswith('ps7_init.c')]
    bits=[n for n in z.namelist() if n.endswith('.bit')]
    assert len(ps)==len(bits)==1
    init=z.read(ps[0]);embedded=z.read(bits[0])
assert init==(root/'arm_rebuild/fsbl/ps7_init.c').read_bytes(),'Rebuilt FSBL differs from new hardware PS initialization'
bit=(root/'artifacts/scope_rec.bit').read_bytes();sync=bytes.fromhex('aa995566')
assert bit[bit.index(sync):]==embedded[embedded.index(sync):]
manifest={}
for folder in ['rtl','board','project_src']:
    for p in sorted((root/folder).glob('*')):
        if p.is_file():manifest[p.relative_to(root).as_posix()]=hashlib.sha256(p.read_bytes()).hexdigest()
for name in ['scope_selftest.c','build_firmware.sh','build_project_rec.tcl','v9_board_rec.xdc']:
    manifest[name]=hashlib.sha256((root/name).read_bytes()).hexdigest()
record={'rules':rules,'timing_pass':True,'system_simulation_pass':True,'fsbl_matches_new_xsa':True,
        'xsa_bit_matches':True,'ps_init_sha256':hashlib.sha256(init).hexdigest(),'source_sha256':manifest}
(root/'checks/release_checks.json').write_text(json.dumps(record,indent=2),encoding='utf-8')
print('REBUILD_TIMING_DRC_SIMULATION_AND_FSBL_PASS')
