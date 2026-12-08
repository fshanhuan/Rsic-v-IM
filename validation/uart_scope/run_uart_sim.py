from pathlib import Path
import subprocess, sys, os
root=Path(sys.argv[1]) if len(sys.argv)>1 else Path(r'D:\scope_uart_20261208')
tools=Path(os.environ.get('VIVADO_BIN',r'D:\Xilinx\Vivado\2022.2\bin'))
names='board_top reset_sync sync_mem_dp soc_bus uart_rx uart_tx boot_loader axil_slave dram_shared ps_ctrl rec_mmio i2c_mmio i2c_master xadc_sampler meas_unit trigger_unit scope_display hdmi_timing hdmi_meas async_fifo font5x7 sync_mem recorder_core'.split()
def run(name,args):
    with (root/'checks'/f'{name}.log').open('w') as f:
        p=subprocess.run([str(tools/args[0]),*args[1:]],cwd=root,stdout=f,stderr=subprocess.STDOUT)
    print(name,p.returncode,flush=True)
    if p.returncode:
        print((root/'checks'/f'{name}.log').read_text(errors='replace')[-5000:]);sys.exit(1)
files=sorted((root/'rtl').glob('*.sv'))+[root/'board'/f'{n}.sv' for n in names]+[root/'sim/tb_scope_uart.sv']
run('uart_xvlog',['xvlog.bat','--sv','--define','SCOPE_NO_ILA','--include',str(root/'rtl'),*map(str,files)])
run('uart_xelab',['xelab.bat','--debug','typical','--timescale','1ns/1ps','--mt','2','tb_scope_uart','-s','uart_system'])
(root/'run_uart.tcl').write_text('run all\nquit\n')
run('uart_xsim',['xsim.bat','uart_system','-tclbatch','run_uart.tcl','-wdb','checks/uart.wdb'])
log=(root/'checks/uart_xsim.log').read_text(errors='replace')
assert 'UART_DIAG_SYSTEM_PASS' in log and 'Fatal:' not in log,log[-5000:]
print('UART_DIAG_ALL_PASS',flush=True)
