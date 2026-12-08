from pathlib import Path
import subprocess,sys,json,os
root=Path(sys.argv[1]) if len(sys.argv)>1 else Path(r'D:\scope_zero_ground')
bin=Path(os.environ.get('VIVADO_BIN',r'D:\Xilinx\Vivado\2022.2\bin'))
board=['board_top','reset_sync','sync_mem_dp','soc_bus','uart_rx','uart_tx','boot_loader','axil_slave','dram_shared','ps_ctrl','rec_mmio','i2c_mmio','i2c_master','xadc_sampler','meas_unit','trigger_unit','scope_display','hdmi_timing','hdmi_meas','async_fifo','font5x7','sync_mem','recorder_core']
def run(name,args):
    with (root/'checks'/f'{name}.log').open('w',encoding='utf-8') as f:
        p=subprocess.run([str(bin/args[0])]+args[1:],cwd=root,stdout=f,stderr=subprocess.STDOUT)
    print(name,p.returncode,flush=True)
    if p.returncode:
        print((root/'checks'/f'{name}.log').read_text(errors='replace')[-4000:]);sys.exit(1)
files=sorted((root/'rtl').glob('*.sv'))+[root/'board'/f'{n}.sv' for n in board]+[root/'sim/tb_scope_zero.sv']
run('zero_xvlog',['xvlog.bat','--sv','--define','SCOPE_NO_ILA','--include',str(root/'rtl')]+list(map(str,files)))
run('zero_xelab',['xelab.bat','--debug','typical','--timescale','1ns/1ps','--mt','2','tb_scope_zero','-s','zero_system'])
(root/'run_zero.tcl').write_text('run all\nquit\n')
results={}
for kind in [5,7,1,2,3,0,6]:
    name=f'zero_case_{kind}'
    run(name,['xsim.bat','zero_system','-testplusarg',f'kind{kind}','-tclbatch','run_zero.tcl','-wdb',f'checks/{name}.wdb'])
    log=(root/'checks'/f'{name}.log').read_text(errors='replace')
    tag='ZERO_GROUND_PASS' if kind in [0,6] else 'ZERO_NEGATIVE_PASS'
    assert tag in log and 'Fatal:' not in log,log[-4000:]
    results[str(kind)]=[s for s in log.splitlines() if tag in s][0]
    (root/'checks/zero_results.json').write_text(json.dumps(results,indent=2))
    print(results[str(kind)],flush=True)
print('ZERO_ALL_7_XSIM_CASES_PASS',flush=True)
