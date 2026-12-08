from pathlib import Path
from html import escape
import json,csv,hashlib,shutil,re
from reportlab.pdfgen.canvas import Canvas
from reportlab.lib.pagesizes import landscape,A4
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.cidfonts import UnicodeCIDFont
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import Paragraph,Table,TableStyle
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib import colors
from PIL import Image

root=Path(__file__).resolve().parent
if root.name=="scripts":root=root.parent
project=Path(r'D:\scope_uart_20261208')
figs=json.loads((root/'figures.json').read_text(encoding='utf-8'))
index=json.loads((root/'signal_index.json').read_text())
sources=root/'sources';sources.mkdir(exist_ok=True)
files=['UART_Test_Package/scope_uart_diag.c','sim/tb_scope_uart.sv','project_src/board_top_rec.sv','board/recorder_core.sv','board/board_top.sv','board/soc_bus.sv','board/xadc_sampler.sv','board/rec_mmio.sv','board/uart_rx.sv','board/uart_tx.sv','board/scope_display.sv','board/hdmi_timing.sv','board/meas_unit.sv','board/trigger_unit.sv','board/async_fifo.sv','board/reset_sync.sv','sw/crt0.S','sw/link.ld','UART_Test_Package/ScopeViewer.ps1']
source_index=[]
for rel in files:
 p=project/rel;target=sources/rel;target.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,target)
 source_index.append({'path':rel,'sha256':hashlib.sha256(p.read_bytes()).hexdigest()})
shutil.copy2(root/'tb_io_blocks.sv',sources/'tb_io_blocks.sv')
demo=sources/'scope_uart_diag.c';shutil.copy2(project/'UART_Test_Package/scope_uart_diag.c',demo)

roles={
'rst_n':'测试台低有效复位；200ns释放','rst':'核心/模块高有效复位','cpu_rst':'CPU同步复位输出','clk':'50MHz CPU时钟；周期20ns','pix_clk':'40MHz像素时钟；周期25ns',
'rx':'电脑→FPGA的UART串行输入','tx':'FPGA→电脑的UART串行输出','con_rx_valid':'UART收到完整字节的单拍有效','con_rx_data':'接收字节；p=0x70','rx_avail':'接收FIFO非空','rx_cnt':'接收FIFO已占用条目数','rx_pop':'CPU写RXPOP产生的出队请求','uart_busy':'发送器忙；软件必须等待清零',
'perip_ren':'CPU数据侧读使能','perip_wen':'CPU数据侧写使能','perip_addr':'CPU字节地址','perip_wdata':'CPU写数据','perip_rdata':'总线回给CPU的读数据','perip_mask':'CPU访存尺寸编码；不是4位WSTRB','bus_mmio_idx':'MMIO字索引addr[7:2]','mmio_rdata':'基础外设/扩展读数据回选','bus_hit_dram':'地址命中数据RAM','bus_we_dram':'经RAM片选门控的写使能','bus_hit_mmio':'地址命中MMIO窗口','bus_re_dram':'经RAM片选门控的读使能','irom_en':'独立取指口读使能','irom_addr':'取指字节地址','irom_data':'同步指令RAM返回指令',
'den':'DRP读请求；当前20kHz轮询','addr':'7位DRP地址；VAUX11=0x1b','xadc_drdy':'DRP返回有效；本次来自数字模型','adc_en':'采样器使能；发送期间暂停','adc_last':'最近一次16位左对齐ADC值','adc_stb':'采样器捕获事件','sample_valid':'延迟一拍的数据处理有效','do_wr':'实际FIFO入队条件','do_rd':'实际FIFO出队条件','adc_level':'采样FIFO水位0～1024','adc_rd_data':'FIFO当前队头；空时无效','adc_rd_en':'软件POP命令转成的单拍请求','adc_ovf':'粘滞采样FIFO溢出标志','adc_full':'采样FIFO满标志','adc_cnt':'成功入队样本累计数',
'ext_we':'SoC→rec_mmio扩展写选通','ext_idx':'扩展MMIO寄存器索引','ext_wdata':'扩展MMIO写数据','ext_rdata':'扩展MMIO返回数据',
'col_wr':'列摘要RAM写选通','col_col':'列号0～799有效','col_min':'列起始y坐标','col_max':'列结束y坐标','col_wr_bank':'CPU当前写bank','disp_commit':'CPU提交一帧的单拍事件','commit_count':'CPU域提交计数','commit_tgl':'CPU提交事件转toggle','commit_s1':'像素域第1同步级','commit_s2':'像素域第2同步级','commit_s3':'像素域事件检测延迟级','commit_pend':'待帧边界处理的提交','frame_tick':'像素扫描帧边界脉冲','bank_r':'像素域当前读bank','bank_r_s1':'读bank回传CPU第1同步级','bank_r_s2':'读bank回传CPU第2同步级',
'trig_en':'触发检测使能','trig_th':'16位左对齐触发阈值','trig_above':'当前有效样本>=阈值','trig_fired':'触发过的粘滞标志','trig_count':'触发累计次数','hs':'内部低有效行同步','vs':'内部低有效场同步','de':'内部输出像素有效','pixels':'内部16位渲染像素数据','de_d':'列RAM读延迟对齐的有效位','trace_on':'波形比较命中；无效像素期不作验收',
'led_reg':'软件LED状态寄存器7位','led':'recorder_core的7位软件LED；实板映射LED[7:1]',
'sample':'补充测试的16位采样输入','sample_stb':'补充测试样本有效','cnt':'统计窗口内部计数0～1023','acc':'统计窗口累加器','min_v':'1024点硬件最小值','max_v':'1024点硬件最大值','mean_v':'1024点硬件平均值','vpp':'1024点硬件峰峰值','win_cnt':'硬件完成窗口数',
'text_we':'文本写入请求','text_addr':'6位文本单元地址','text_data':'5位字形索引；不是ASCII','fifo_wfull':'文本异步FIFO写满','fifo_rempty':'文本异步FIFO读空','text_pop':'像素域文本出队','fifo_rdata':'文本FIFO的地址6+字形5','text_cell0':'测试台观察text_mem[0]的辅助线',
}
catnames={'reset':'复位/时钟（红）','bus':'CPU/总线（黄）','uart':'UART（橙）','adc':'采样/触发（绿）','display':'显示/CDC（紫）'}
locations={
'reset':'board/reset_sync.sv；tb_scope_uart.sv',
'bus':'board/board_top.sv；board/soc_bus.sv',
'uart':'board/board_top.sv；board/uart_rx.sv；board/uart_tx.sv',
'adc':'board/recorder_core.sv；board/xadc_sampler.sv；board/trigger_unit.sv',
'display':'board/recorder_core.sv；board/scope_display.sv',
}
sigrows=[];seen=set()
for fig in figs:
 for n,cat,rad in fig['rows']:
  if n in seen:continue
  seen.add(n);leaf=n.split('.')[-1]
  loc=locations[cat]
  if '.u_meas.' in n or n.startswith('tb_io_blocks.') and leaf in ['sample','sample_stb','min_v','max_v','mean_v','vpp','win_cnt']:loc='board/meas_unit.sv；tb_io_blocks.sv'
  if '.u_display.' in n:loc='board/scope_display.sv'
  if leaf=='rx' and '.u_xadc.' in n:loc='board/xadc_sampler.sv'
  sigrows.append({'name':n,'short':n.replace('tb_scope_uart.dut.u_soc.','S.').replace('tb_scope_uart.dut.u_xadc.','A.').replace('tb_scope_uart.dut.u_display.','V.').replace('tb_scope_uart.dut.','D.').replace('tb_scope_uart.','T.').replace('tb_io_blocks.u_display.','BV.').replace('tb_io_blocks.u_meas.','BM.').replace('tb_io_blocks.','B.'),'width':index[n]['width'],'category':cat,'meaning':('DRP返回数据的16位锁存寄存器' if '.u_xadc.' in n and leaf=='rx' else roles.get(leaf,leaf)),'source':loc,'figures':','.join(f['id'][:2] for f in figs if any(row[0]==n for row in f['rows']))})
with (root/'信号说明表.csv').open('w',encoding='utf-8-sig',newline='') as f:
 w=csv.DictWriter(f,fieldnames=list(sigrows[0]));w.writeheader();w.writerows(sigrows)
(root/'source_hashes.json').write_text(json.dumps(source_index,indent=2),encoding='utf-8')

def excerpt(rel,start,end):
 lines=(sources/rel).read_text(encoding='utf-8').splitlines()
 return '\n'.join(f'{i+1:3} {lines[i]}' for i in range(start-1,min(end,len(lines))))
def findline(rel,needle):
 lines=(sources/rel).read_text(encoding='utf-8').splitlines()
 return next(i+1 for i,s in enumerate(lines) if needle in s)
def snip(rel,needle,count=4):
 line=findline(rel,needle)
 return {'path':rel,'line':line,'text':excerpt(rel,line,line+count-1)}
snippets={
'01_reset':[snip('board/reset_sync.sv','always_ff @(posedge clk) begin',4)],
'02_uart_rx':[snip('scope_uart_diag.c','static int rx',1)],
'03_uart_mmio':[snip('scope_uart_diag.c','static int rx',1),snip('board/board_top.sv','assign rx_pop',1)],
'04_drp':[snip('board/recorder_core.sv','always @(posedge clk) if(rst) sample_valid',1)],
'05_adc_mmio':[snip('scope_uart_diag.c','unsigned raw=',1),snip('board/rec_mmio.sv','if (!wdata[2]) adc_en_r',3)],
'06_column':[snip('scope_uart_diag.c','unsigned y=',1),snip('board/rec_mmio.sv',"if (we && (idx == 6'd32))",5)],
'07_trigger':[snip('scope_uart_diag.c','R(43)=',1),snip('board/trigger_unit.sv','if (enable && cond && hold_ok)',5)],
'08_commit':[snip('board/scope_display.sv',"else if (commit) commit_tgl",1),snip('board/scope_display.sv','commit_s1 <=',4)],
'09_bank':[snip('board/scope_display.sv','if (frame_tick && commit_pend)',4),snip('board/scope_display.sv','assign wr_bank',1)],
'10_video':[snip('board/scope_display.sv','de_o    <= de_d',1)],
'11_uart_tx':[snip('scope_uart_diag.c','static void tx',1),snip('scope_uart_diag.c',"if(c=='p')",1)],
'12_led':[snip('scope_uart_diag.c','R(4)=ovf?',1),snip('board/board_top.sv','led_reg <= perip_wdata',1)],
'13_memory':[snip('sw/crt0.S','sw      zero',4)],
'14_meas':[snip('board/meas_unit.sv','min_v  <=',7)],
'15_text':[snip('board/scope_display.sv','assign text_pop',1),snip('board/scope_display.sv','end else if (text_pop)',3)],
}
for fig in figs:fig['snippets']=snippets[fig['id']]
(root/'report_data.json').write_text(json.dumps({'figures':figs,'signals':sigrows},ensure_ascii=False,indent=2),encoding='utf-8')

prefix='T.=tb_scope_uart.；D.=T.dut.；S.=D.u_soc.；A.=D.u_xadc.；V.=D.u_display.；B.=tb_io_blocks.；BM.=B.u_meas.；BV.=B.u_display.。这些只是表格前缀缩写，不改变代码信号名；截图显示末两级层次，完整路径见CSV。'
scope='依据D:/scope_uart_20261208当前源码和实际XSim VCD。图01～13来自同一诊断固件/核心的系统仿真（图13为同一快照启动段补采）；图14～15是明确标注的模块定向仿真。GTKWave截图只裁剪空白并添加红框，没有手绘或改写波形。'
bound='边界：物理XADC模拟转换、MMCM锁定、SW0同步锁存、PS/DDR/TF启动和JTAG链路不在此核心测试台中；当前顶层无外部HDMI/LCD/DAC。不能为未接入接口伪造正常波形。'
demo='''代表性demo即当前完整固件scope_uart_diag.c，不另写不一致示例。测试台按p→s→e/回显→ESC→c发送命令，实际CPU执行MMIO；串行TX逐位解码并核对结果。
数据路径：PC命令→UART RX FIFO→CPU/MMIO→使能采样→DRP/FIFO→软件读样本并POP→samples[]数据RAM与列RAM→提交/换帧→UART TX→PC解析/画图。
800点窗口按20kHz轮询约40ms；采完后停采再发送，帧间有间断。完整C附在sources/scope_uart_diag.c，与本次使用的scope_selftest.c逐字节相同。'''
course=[['课件重点','本项目设计与怎么看'],['存储器映射I/O','R(i)=*(0x10000000+4*i)。CPU用load/store访问外设，不是独立IN/OUT端口；地址/数据/读写控制三组线分工。'],['数据/状态/控制端口','UART RXDATA/TXDATA是数据端口；RXSTAT/TXSTAT是状态；RXPOP是控制。ADC DATA/STATUS/CTL采用同样结构。'],['查询方式','软件先轮询非空/忙，再读写数据。图03、05、11能看到查询和随后操作；当前不是ADC DMA传输。'],['缓冲和握手','采样FIFO吸收短时速率差；显示双bank避免同时读写同一帧；提交toggle与回传bank完成跨域通知。'],['串行与并行','UART是低位先发的8N1串行接口；LED、DRP、MMIO为不同宽度的并行接口。物理PL UART为3.3V逻辑，经板载USB桥连接电脑。'],['中断与DMA','工程保留相关模块/接口，但本demo用轮询；不把模块存在当作中断/DMA已验收。']]
inactive=[['接口','当前状态与验证边界'],['板级sys_clk、btn_rst_n、sw_external','顶层实际端口存在；本次核心TB使用clk/pix/rst_n替代。图01不能证明MMCM/SW0实际电路。'],['analog_p / analog_n','顶层连接VAUX11；本次DRP来自数字模型。实板非零电压与误差须另测，不能用DEMO图证明。'],['UART uart_rx / uart_tx','板级A16/A17接recorder_core同名端口；测试台rx/tx是连到这两个端口的线，图中使用真实TB线名。'],['板级led[7:0]','核心7位软件led映射到板级[7:1]；板级LED0是硬件心跳，不在本次核心波形内。'],['DDR_*、FIXED_IO_*、PS SD0','属于u_ps启动平台，不是RISC-V数据RAM；核心仿真不包含PS DDR引脚模型。'],['HDMI/LCD、DAC、I2C外部脚','当前顶层没有这些物理输出。I2C控制器保留但外部返回被常量替代；不提供假想总线波形。'],['TEXT路径','当前C未写TEXT。图15仅直接模块激励验证一次非满跨域传输，不覆盖溢出/背压或软件命令。']]

# Editable, searchable HTML with original images and exact code line locators.
css="""body{font:16px/1.65 'Microsoft YaHei',sans-serif;color:#222;max-width:1440px;margin:30px auto;padding:0 26px}h1{font-size:27px}h2{margin-top:30px}table{border-collapse:collapse;width:100%;font-size:14px}td,th{border:1px solid #bbb;padding:6px;vertical-align:top;overflow-wrap:anywhere}th{background:#eee;text-align:left}pre{background:#f4f5f7;padding:12px;font:14px/1.55 Consolas,monospace;white-space:pre-wrap;overflow-wrap:anywhere}img{width:100%;height:auto;border:1px solid #aaa}figure{margin:14px 0}figcaption{font-size:14px}.note{color:#555}.key{color:#ba1515;font-weight:bold}section{page-break-before:always}@media print{body{margin:0;font-size:11px}a{color:#222}h2{margin-top:8px}pre{font-size:9px}table{font-size:9px}section{break-before:page}}"""
def table_html(rows):return '<table>'+''.join('<tr>'+''.join(('<th>' if i==0 else '<td>')+escape(str(x))+('</th>' if i==0 else '</td>') for x in row)+'</tr>' for i,row in enumerate(rows))+'</table>'
html=['<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>示波器I/O数据通路与GTKWave验证</title><style>'+css+'</style><h1>示波器I/O数据通路与GTKWave验证</h1><p>2026-12-08｜当前串口诊断版｜15幅实际GTKWave截图</p><h2>信号说明表</h2><p>'+escape(prefix)+'</p><p>颜色：红=时钟/复位；橙=UART；黄=CPU/总线；绿=采样/触发；紫=显示/跨域。红色矩形为解释标注，A/B对应图中文字。</p>']
html.append(table_html([['类别','信号（层次前缀见上）','位宽','作用','图号']]+[[catnames[s['category']],s['short'],s['width'],s['meaning'],s['figures']] for s in sigrows]))
html+=['<h2>读取范围</h2><p>'+escape(scope)+'</p><p>'+escape(bound)+'</p><p>位宽多于1且未注明十进制的值按十六进制读取；计数/列坐标图中已设置十进制。左侧“=值”停在主游标处，不能代替右侧红框时刻的值。clk=50MHz，pix=40MHz；系统仿真UART加速为1Mbaud，实板115200，不能按本图1us/位去配置实板。</p><h2>代表性demo代码与执行顺序</h2><p>'+escape(demo).replace('\n','</p><p>')+'</p><pre>'+escape(excerpt('scope_uart_diag.c',6,18))+'</pre><pre>'+escape(excerpt('scope_uart_diag.c',25,46))+'</pre><p>主循环：p调用text("PONG\\r\\n")；c调用capture()。rd()双读是本CPU现有MMIO时序规避，不是通用驱动写法；RXSTAT读清overflow，不能将双读后的结果当作可靠溢出快照。</p>']
order=['01_reset','13_memory','02_uart_rx','03_uart_mmio','04_drp','05_adc_mmio','06_column','07_trigger','08_commit','09_bank','10_video','11_uart_tx','12_led','14_meas','15_text']
byid={f['id']:f for f in figs}
for id in order:
 f=byid[id];html+=['<section><h2>图'+id[:2]+' '+escape(f['title'])+'</h2><p>时间范围：'+f"{f['start']/1e6:.6f}～{f['end']/1e6:.6f} us"+'。<a href="waves/'+id+'.gtkw">GTKWave配置</a></p><figure><a href="images/'+id+'.png"><img src="images/'+id+'.png" alt="'+escape(f['title'])+'"></a></figure><p><span class="key">红框解读：</span>'+escape(f['read'])+'</p><p><b>正常判据：</b>'+escape(f['check'])+'</p>']
 if id=='05_adc_mmio':html.append('<p>FIFO空时adc_rd_data显示X是尚未初始化/无有效队头，不是读到了坏数据；只有非空且软件执行读操作的时刻才应判定。地址线上没有读写选通的瞬态值不算一次外设访问。</p>')
 if id=='10_video':html.append('<p>消隐期trace_on可因未初始化的未用列而为X；必须在de有效时判断像素。当前图显示正常行周期，但没有独立覆盖所有像素与HS/VS相位。</p>')
 for sn in f['snippets']:html+=['<p><a href="sources/'+sn['path']+'">'+escape(sn['path'])+'</a>，第'+str(sn['line'])+'行起：</p><pre>'+escape(sn['text'])+'</pre>']
 html.append('</section>')
html+=['<section><h2>按I/O课件归纳</h2>'+table_html(course)+'<h2>未覆盖或当前未接入的接口</h2>'+table_html(inactive)+'<h2>验收证据</h2><pre>UART_DIAG_SYSTEM_PASS samples=800 min=1024 max=3072 mean=2007 commits=1 serialized_bytes=9837\nIO_BLOCKS_PASS text_cell0=1 win_cnt=1 min=4000 max=c000 mean=8000 vpp=8000</pre><p>第1行是实际CPU系统仿真；第2行是模块定向补充。800点均值2007来自不完整周期窗口，不应误判为必须等于2048。1024点定向窗口恰好四周期，硬件16位左对齐均值为0x8000。</p><h2>重开与复现</h2><p>双击waves目录中对应编号的.cmd，在GTKWave打开同一组信号、颜色和时间范围。完整波形raw/io_datapath.vcd.gz；捕获脚本scripts/capture_io_uart.tcl；完整demo：sources/scope_uart_diag.c；信号完整路径表：信号说明表.csv。源码SHA-256见source_hashes.json。</p><p>本次仅新增测试与文档，不改实板位流、不下载FPGA、不写TF卡。对外部模拟精度、附加屏、所有CDC工况、流水线最优效率不作超出波形的结论。</p></section></html>']
(root/'示波器IO波形与代码说明.html').write_text('\n'.join(html),encoding='utf-8')

# Landscape PDF: one event per page, source table appears before all figures.
pdfmetrics.registerFont(TTFont('IOFont','C:/Windows/Fonts/simhei.ttf'))
W,H=landscape(A4);margin=34;usable=W-2*margin
style=ParagraphStyle('body',fontName='IOFont',fontSize=10,leading=15,spaceAfter=5)
small=ParagraphStyle('small',parent=style,fontSize=8,leading=11)
title_style=ParagraphStyle('title',parent=style,fontSize=18,leading=24)
c=Canvas(str(root/'示波器IO波形与代码说明.pdf'),pagesize=(W,H));page=0;y=H-margin
def begin(title):
 global page,y
 if page:c.showPage()
 page+=1;y=H-margin
 c.setFont('IOFont',8);c.setFillColor(colors.HexColor('#666666'));c.drawString(margin,18,'RISC-V示波器 I/O验证 | 2026-12-08');c.drawRightString(W-margin,18,str(page));c.setFillColor(colors.black)
 para(title,title_style);y-=7
def para(text,sty=style):
 global y
 p=Paragraph(escape(text).replace('\n','<br/>'),sty);_,h=p.wrap(usable,1000);p.drawOn(c,margin,y-h);y-=h+6
def table(rows,widths):
 global y
 data=[[Paragraph(escape(str(x)),small) for x in row] for row in rows]
 t=Table(data,colWidths=widths,hAlign='LEFT');t.setStyle(TableStyle([('GRID',(0,0),(-1,-1),.4,colors.HexColor('#b5b5b5')),('BACKGROUND',(0,0),(-1,0),colors.HexColor('#eeeeee')),('VALIGN',(0,0),(-1,-1),'TOP'),('LEFTPADDING',(0,0),(-1,-1),5),('RIGHTPADDING',(0,0),(-1,-1),5),('TOPPADDING',(0,0),(-1,-1),4),('BOTTOMPADDING',(0,0),(-1,-1),4)]))
 _,h=t.wrap(usable,1000)
 if y-h<35:raise RuntimeError(f'Table exceeds page {page}: {y-h}')
 t.drawOn(c,margin,y-h);y-=h+8
def code(text):
 global y
 # Wrap long physical source lines visually; numbered first segment stays exact.
 for raw in text.splitlines():
  if '//' in raw and any(ord(ch)>127 for ch in raw.split('//',1)[1]):raw=raw.split('//',1)[0].rstrip()
  if '/*' in raw and any(ord(ch)>127 for ch in raw):continue
  chunks=[raw[i:i+128] for i in range(0,len(raw),128)] or ['']
  for j,s in enumerate(chunks):
   c.setFillColor(colors.HexColor('#f3f4f6'));c.rect(margin,y-11,usable,13,fill=1,stroke=0);c.setFillColor(colors.black);c.setFont('Courier',8.2);c.drawString(margin+4,y-8,('    '+s if j else s));y-=12
 y-=5
for i in range(0,len(sigrows),15):
 begin('信号说明表'+('（续）' if i else ' / I/O数据通路'))
 para(prefix,small)
 para('红=时钟/复位；橙=UART；黄=CPU/总线；绿=采样/触发；紫=显示/CDC。红框A/B标注关键变化。',small)
 table([['分类','准确名称（前缀见上）','位宽','作用','图号']]+[[catnames[s['category']],s['short'],s['width'],s['meaning'],s['figures']] for s in sigrows[i:i+15]],[95,190,35,usable-365,45])
begin('代表性demo与阅读方法')
para(scope);para(bound);para(demo)
para('图中总线默认十六进制，水位/列号明确设置十进制。左侧值是游标时刻值，不是整段恒定值。无选通的地址变化不算有效访问；FIFO空时队头X不作数据验收。')
para('系统仿真UART为1Mbaud，CPU50MHz与采样20kHz未改；实板UART为115200。测试台rx/tx分别连核心uart_rx/uart_tx，命名不能互换。')
para('代表性命令：p → PONG；c → 配置采样 → 读800点并写列摘要 → 停采 → 提交换帧 → 输出BEGIN/D/END。完整固件在sources/scope_uart_diag.c。')
code(excerpt('scope_uart_diag.c',6,18))
begin('demo采集主体：软件如何驱动I/O')
code(excerpt('scope_uart_diag.c',25,46))
para('读状态→窥视队头→显式POP→写列摘要→提交→等待bank确认→发串口。rd()保留当前CPU的双读规避；不是通用MMIO编码建议。RXSTAT读清溢出，因此本demo不据双读返回诊断接收溢出。')
for id in order:
 f=byid[id];begin('图'+id[:2]+' '+f['title'])
 para(f"时间：{f['start']/1e6:.6f}～{f['end']/1e6:.6f} us。GTKWave实际截图；完整信号前缀见前表。",small)
 p=root/'images'/f'{id}.png';im=Image.open(p);ih=usable*im.height/im.width
 c.drawImage(str(p),margin,y-ih,width=usable,height=ih);y-=ih+12
 para('红框：'+f['read']);para('正常判据：'+f['check'])
 if id=='05_adc_mmio':para('空FIFO队头为X无效，不是有效采样错误；只有非空数据被读取后再POP才计一次消费。',small)
 if id=='10_video':para('trace_on在消隐区可能为X；应只在de有效时检查。图示周期不替代完整像素/同步相位验收。',small)
 for sn in f['snippets']:
  para(sn['path']+'，第'+str(sn['line'])+'行起：',small);code(sn['text'])
 if y<33:raise RuntimeError(f'Figure page overflow {id}: y={y}')
begin('按I/O课件解释设计')
table(course,[130,usable-130])
para('基础MMIO索引：TXDATA=0，TXSTAT=1，RXDATA=2，RXSTAT=3，LED=4，RXPOP=6；示波器COL=32、BANK=33、ADC_DATA=35、STATUS=36、LEVEL=37、CTL=38、COMMIT=42。地址=0x10000000+4×索引。')
begin('接口覆盖边界与验收结果')
table(inactive,[155,usable-155])
para('实测波形来源与结果：系统仿真UART_DIAG_SYSTEM_PASS；800点min=1024、max=3072、mean=2007、无FIFO溢出、一次换帧。定向测试IO_BLOCKS_PASS：1024点min=0x4000、max=0xc000、mean/vpp=0x8000，文本单元0写入1。',small)
para('已提供源文件快照、行号、SHA-256、完整路径CSV、VCD和GTKWave保存配置；仿真通过只支持所覆盖场景。本次不改硬件/固件，不下载实板，不写TF卡。',small)
if y<33:raise RuntimeError(f'Final page overflow: {y}')
c.save()
print('REPORT_CREATED pages=',page,'signals=',len(sigrows))
