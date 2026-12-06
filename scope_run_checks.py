from pathlib import Path
import subprocess,sys,os,shutil
if hasattr(sys.stdout,'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8',errors='replace')
root=Path(__file__).resolve().parent
iv=os.environ.get('IVERILOG') or shutil.which('iverilog') or r'C:\iverilog\bin\iverilog.exe'
vvp=os.environ.get('VVP') or shutil.which('vvp') or r'C:\iverilog\bin\vvp.exe'
board=root/'board';sim=root/'sim';checks=root/'checks'
checks.mkdir(exist_ok=True)
tests={
 'tb_reset_modes':['reset_sync'],
 'tb_trigger_unit':['trigger_unit'],
 'tb_meas_unit':['meas_unit'],
 'tb_xadc_sampler':['xadc_sampler'],
 'tb_scope_display':['scope_display','hdmi_timing','async_fifo','font5x7'],
 'tb_hdmi_meas':['hdmi_timing','hdmi_meas','scope_display','async_fifo','font5x7'],
 'tb_scope_system':['board_top','reset_sync','sync_mem_dp','soc_bus','uart_rx','uart_tx',
     'boot_loader','axil_slave','dram_shared','ps_ctrl','rec_mmio','i2c_mmio','i2c_master',
     'xadc_sampler','meas_unit','trigger_unit','scope_display','hdmi_timing','hdmi_meas',
     'async_fifo','font5x7','sync_mem','recorder_core'],
}
selected=sys.argv[1:] or list(tests)
for name in selected:
    files=list((root/'rtl').glob('*.sv')) if name=='tb_scope_system' else []
    files += [board/f'{n}.sv' for n in tests[name]]+[sim/f'{name}.sv']
    compiled=subprocess.run([iv,'-g2012','-DSCOPE_NO_ILA','-s',name,'-I',str(root/'rtl'),'-o',str(checks/f'{name}.vvp')]+list(map(str,files)),cwd=root,capture_output=True,text=True,encoding='utf-8',errors='replace')
    (checks/f'{name}_compile.log').write_text(compiled.stdout+compiled.stderr,encoding='utf-8')
    if compiled.returncode: print(name,'COMPILE_FAIL',compiled.stderr[-2000:]);sys.exit(1)
    with (checks/f'{name}.log').open('w',encoding='utf-8') as log:
        run=subprocess.run([vvp,'-i',str(checks/f'{name}.vvp')],cwd=root,stdout=log,stderr=subprocess.STDOUT)
    output=(checks/f'{name}.log').read_text(encoding='utf-8',errors='replace')
    print(name,'exit',run.returncode,output[-1500:],flush=True)
    if run.returncode or 'FAIL' in output or ('PASS' not in output):sys.exit(1)
print('SELECTED_CHECKS_PASS')
