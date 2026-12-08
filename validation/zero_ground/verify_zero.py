from pathlib import Path
from zipfile import ZipFile
import json,re,hashlib,sys
root=Path(sys.argv[1]) if len(sys.argv)>1 else Path(r'D:\scope_zero_ground')
results=json.loads((root/'checks/zero_results.json').read_text())
assert set(results)=={'0','1','2','3','5','6','7'},results
timing=(root/'artifacts/timing_summary.rpt').read_text(errors='replace')
assert 'All user specified timing constraints are met.' in timing
drc=(root/'artifacts/drc.rpt').read_text(errors='replace')
assert not re.search(r'^\|[^\n]*\|\s*(?:Error|Critical Warning)\s*\|',drc,re.M)
rules={m[0]:int(m[1]) for m in re.findall(r'^\|\s*([A-Z][A-Z0-9_-]+)\s*\|\s*Warning\s*\|[^\n]*?\|\s*(\d+)\s*\|',drc,re.M)}
assert set(rules).issubset({'DPIP-1','DPOP-1','DPOP-2'}),rules
with ZipFile(root/'artifacts/scope_rec.xsa') as z:
    ps=[n for n in z.namelist() if n.endswith('ps7_init.c')]
    bits=[n for n in z.namelist() if n.endswith('.bit')]
    assert len(ps)==len(bits)==1
    init=z.read(ps[0]);embedded=z.read(bits[0])
ps_init=Path(sys.argv[2]) if len(sys.argv)>2 else Path(r'D:\scope_tf_rebuild_20261206\arm_rebuild\fsbl\ps7_init.c')
assert init==ps_init.read_bytes()
bit=(root/'artifacts/scope_rec.bit').read_bytes();sync=bytes.fromhex('aa995566')
assert bit[bit.index(sync):]==embedded[embedded.index(sync):]
src=root/'scope_selftest.c'
assert src.read_bytes()==(Path(__file__).parent/'scope_zero_test.c').read_bytes()
record={'xsim_cases':results,'drc_warnings':rules,'timing_pass':True,'fsbl_ps_init_match':True,
        'bit_xsa_payload_match':True,'firmware_source_sha256':hashlib.sha256(src.read_bytes()).hexdigest()}
(root/'checks/zero_release.json').write_text(json.dumps(record,indent=2))
print('ZERO_RELEASE_CHECKS_PASS')
