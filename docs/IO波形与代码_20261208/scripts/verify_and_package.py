from pathlib import Path
from bisect import bisect_right
import json,hashlib,gzip,shutil,re
root=Path(__file__).resolve().parent
if root.name=="scripts":root=root.parent;project=Path(r'D:\scope_uart_20261208')
figs=json.loads((root/'figures.json').read_text(encoding='utf-8'))
index=json.loads((root/'signal_index.json').read_text())
tx_id=index['tb_scope_uart.tx']['id'];tx=[];time=0
vcd=project/'checks/io_datapath.vcd'
for line in vcd.open():
 if line.startswith('#'):time=int(line[1:])
 elif line and line[0] in '01xz' and line[1:].strip()==tx_id:tx.append((time,line[0]))
times=[t for t,v in tx]
def val(t):return tx[bisect_right(times,t)-1][1]
decoded=[];next_idle=0
for i,(t,v) in enumerate(tx):
 if v!='0' or i==0 or tx[i-1][1]!='1' or t<next_idle:continue
 byte=0
 for b in range(8):
  bit=val(t+1500000+b*1000000);assert bit in '01'
  byte|=int(bit)<<b
 assert val(t+9500000)=='1','Invalid stop bit'
 decoded.append(chr(byte));next_idle=t+10000000
text=''.join(decoded)
assert 'PONG\r\n' in text and 'UART_TEST\r\n' in text
samples=[tuple(map(int,m)) for m in re.findall(r'^D,(\d+),(\d+)\r?$',text,re.M)]
assert len(samples)==800 and [i for i,v in samples]==list(range(800))
assert all(v in [1024,3072] for i,v in samples)
end=re.search(r'^END,([^\r\n]+)',text,re.M);assert end
fields=list(map(int,end[1].split(',')));assert len(fields)==8
values=[v for i,v in samples]
assert fields[:3]==[min(values),max(values),sum(values)//800]
assert fields[-2:]==[0,1]
logs=root/'checks';logs.mkdir(exist_ok=True)
(logs/'decoded_io_uart.txt').write_bytes(text.encode('ascii'))
for rel,target in [('checks/io_datapath_xsim.log','io_datapath_xsim.log'),('checks/io_memory_xsim.log','io_memory_xsim.log'),('io_block_sim/io_blocks_xsim.log','io_blocks_xsim.log')]:
 shutil.copy2(project/rel,logs/target)
assert 'UART_DIAG_SYSTEM_PASS' in (logs/'io_datapath_xsim.log').read_text()
assert 'IO_BLOCKS_PASS' in (logs/'io_blocks_xsim.log').read_text()
raw=root/'raw';raw.mkdir(exist_ok=True)
for name in ['io_datapath','io_memory','io_blocks']:
 with (project/f'checks/{name}.vcd').open('rb') as s,gzip.open(raw/f'{name}.vcd.gz','wb') as d:shutil.copyfileobj(s,d)
scripts=root/'scripts';scripts.mkdir(exist_ok=True)
for name in ['capture_io_uart.tcl','capture_memory.tcl','capture_io_blocks.tcl','tb_io_blocks.sv','analyze_vcd.py','prepare_figures.py','add_supplement_figures.py','annotate_screenshots.py','build_report.py','verify_and_package.py']:
 shutil.copy2(root/name,scripts/name)
for fig in figs:
 id=fig['id']
 for n,cat,rad in fig['rows']:assert n in index
 (root/'waves'/f'{id}.cmd').write_bytes(('@echo off\r\nstart "" "C:\\iverilog\\bin\\gtkwave.exe" -f "%~dp0'+id+'.vcd" -a "%~dp0'+id+'.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp0'+id+'.tcl"\r\n').encode('ascii'))
 # Save a useful zoom even if a user opens .gtkw directly without the Tcl entry.
 # .cmd remains the canonical viewer entry, which restores exact window limits.
readme='''# I/O波形与代码验证

先打开：示波器IO波形与代码说明.html（可放大、检索）或同名PDF。

- 文档前置86个信号说明表；15张真实GTKWave截图，颜色分类、红框A/B和代码行号对应。
- sources/scope_uart_diag.c：代表性demo完整源码，与当前串口诊断固件一致；文档重点说明rx/capture/tx。
- waves/01～15的.cmd：双击恢复GTKWave对应信号、颜色和时间范围。用现有C:/iverilog/bin/gtkwave.exe。
- images：红框标注后的图；screenshots：原始GTKWave窗口截图，保留时间轴和真实数值。
- 信号说明表.csv：完整层次路径、位宽、用途、关联图号。
- raw/*.vcd.gz：原始VCD压缩存档，GTKWave支持gzip；完整时间148.263010ms。
- sources：本次使用的C/SV/汇编源码快照；source_hashes.json记录原项目来源文件SHA-256。
- checks：仿真通过日志、从本次完整VCD的真实tx逐位解码得到的全文、解析校验结果。
- scripts：捕获、裁剪、补充测试和文档生成脚本。

本次系统仿真使用数字DRP源、真实RISC-V程序，UART为缩短仿真改为1Mbaud，实板仍115200；图14～15为模块直接刺激，不能误认成CPU软件测试。核心不含物理XADC模拟前端、MMCM、SW0、PS/DDR引脚模型；外部HDMI/LCD/DAC未接入，不编造其波形。

复现主捕获（在D:/scope_uart_20261208执行，需保留已编译的uart_system快照）：

    D:/Xilinx/Vivado/2022.2/bin/xsim.bat uart_system -tclbatch IO_Waveforms/scripts/capture_io_uart.tcl -wdb checks/io_datapath.wdb -log checks/io_datapath_xsim.log

如果改过RTL/C，先用UART_Test_Package/run_uart_sim.py重新编译快照再捕获。补充测试用scripts/tb_io_blocks.sv和capture_io_blocks.tcl，可在io_block_sim目录重跑。

本次工作只增加仿真、图和文档；未修改已下载位流，未写TF卡。800点采集与发送分时，不能当连续无间断采样；触发仅检测，未作触发位置帧对齐。源代码中的旧200kHz注释不代表当前配置，recorder_core实际POLL_HZ=20000。
'''
(root/'README.md').write_text(readme,encoding='utf-8')
report={'system_test':'PASS','block_test':'PASS','actual_tx_decode':'PASS','decoded_bytes':len(decoded),'samples':len(samples),'end_fields':fields,'figures':len(figs),'signals':len({r[0] for f in figs for r in f['rows']}),'vcd_bytes':vcd.stat().st_size,'vcd_sha256':hashlib.sha256(vcd.read_bytes()).hexdigest(),'firmware_modified':False,'hardware_programmed':False}
(logs/'verification.json').write_text(json.dumps(report,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(report,indent=2))
