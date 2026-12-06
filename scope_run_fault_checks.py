from pathlib import Path
import subprocess,sys,os,shutil
if hasattr(sys.stdout,'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8',errors='replace')
root=Path(__file__).resolve().parent
vvp=os.environ.get('VVP') or shutil.which('vvp') or r'C:\iverilog\bin\vvp.exe'
for fault,tag in [('corrupt','NEGATIVE_CORRUPT_SAMPLE_DETECTED'),('mute','NEGATIVE_NO_ADC_DETECTED')]:
    log=root/'checks'/f'fault_{fault}.log'
    with log.open('w') as f:
        result=subprocess.run([vvp,'-i',str(root/'checks/tb_scope_system.vvp'),'+'+fault],cwd=root,stdout=f,stderr=subprocess.STDOUT)
    text=log.read_text(errors='replace')
    print(fault,result.returncode,text[-1000:],flush=True)
    if result.returncode or tag not in text:sys.exit(1)
print('FAULT_CHECKS_PASS')
