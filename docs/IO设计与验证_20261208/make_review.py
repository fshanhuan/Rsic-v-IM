from pathlib import Path
from html import escape
from bisect import bisect_right
import json, hashlib

out=Path(__file__).parent
src=Path(r'E:\数微挑战课\SOC\Rsic-v-IM-main(1)\Rsic-v-IM-main')

class SVG:
 def __init__(self,w,h):
  self.w=w;self.h=h;self.parts=[f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">', '<defs><marker id="arrow" markerWidth="9" markerHeight="9" refX="8" refY="4" orient="auto-start-reverse"><path d="M0,0 L8,4 L0,8 Z" fill="white" stroke="black"/></marker></defs>',f'<rect width="{w}" height="{h}" fill="white"/>']
 def text(self,x,y,lines,size=17,bold=False,anchor='middle'):
  if isinstance(lines,str):lines=[lines]
  for i,line in enumerate(lines):self.parts.append(f'<text x="{x}" y="{y+i*(size+6)}" font-family="Arial,Microsoft YaHei,sans-serif" font-size="{size}" font-weight="{700 if bold else 400}" text-anchor="{anchor}">{escape(line)}</text>')
 def box(self,x,y,w,h,lines=None,size=17,fill='white',dash=False):
  self.parts.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" fill="{fill}" stroke="black" stroke-width="1.6"'+(' stroke-dasharray="7 5"' if dash else '')+'/>')
  if lines:self.text(x+w/2,y+(h-len(lines)*(size+6))/2+size,lines,size)
 def line(self,pts,double=False,dash=False,arrow=True):
  self.parts.append('<polyline points="'+' '.join(f'{x},{y}' for x,y in pts)+'" fill="none" stroke="black" stroke-width="1.6"'+(' stroke-dasharray="6 5"' if dash else '')+(' marker-end="url(#arrow)"' if arrow else '')+(' marker-start="url(#arrow)"' if double else '')+'/>')
 def save(self,name):
  (out/name).write_text('\n'.join(self.parts+['</svg>']),encoding='utf-8')

s=SVG(1280,1780)
s.text(640,37,'Figure 1. RISC-V scope: current headless validation top',26,True)
s.text(640,65,'board_top_rec / current RTL + separate zero-test firmware / 2026-12-08',15)
s.box(14,82,1252,1680)
s.box(150,110,980,1555)
s.text(170,140,'xc7z020clg484-1 device: PS boot platform + PL design',19,True,'start')
s.box(205,165,455,130)
s.text(432,192,'u_ps : ps_init_wrapper (PS)',19,True)
s.text(432,222,['BootROM / ARM FSBL / ARM handoff','SD0 + DDR / fixed MIO','No AXI connection to the soft RISC-V'],16)
s.line([(40,225),(205,225)],double=True);s.text(91,178,['TF / SD0','DDR + MIO'],15)
s.box(785,165,310,160)
s.text(940,195,'CLOCK / RESET',21,True)
s.box(807,209,266,51,['ONE MMCME2_BASE + BUFGs','100 MHz -> 50 / 40 MHz'],15,fill='#c5c5c5')
s.box(807,271,266,45,['reset50 / reset40: 3 FF each','SW0: 2 FF + reset-time latch'],14,fill='#dedede')
s.line([(1240,250),(1095,250)]);s.text(1193,190,['SYS_CLK','100 MHz'],15)
s.line([(1240,304),(1095,304)],dash=True);s.text(1190,278,['BTN_RST_N','SW0'],13)
s.box(175,330,930,1290,dash=True)
s.text(195,355,'PL logic: u_adc + source MUX + u_scope (processing blocks)',17,True,'start')
s.box(215,385,450,250)
s.text(440,413,'u_soc : board_top',20,True)
s.box(238,437,200,92,['RV32IM five-stage CPU','DCache; ICache bypass','50 MHz'],17)
s.box(475,437,165,92,['IMEM 64 KiB','data RAM 128 KiB','hex initialization'],16)
s.line([(439,480),(474,480)],double=True)
s.box(238,550,402,48,['soc_bus + base MMIO / UART / LED'],16)
s.line([(335,530),(335,550)],double=True)
s.line([(555,530),(555,550)],double=True)
s.text(440,622,'AXIL_EN=0 / EXT_MMIO=1 / IROM_BOOT=0',15)
s.line([(30,470),(215,470)],double=True);s.text(85,413,['PL UART','A16 RX / A17 TX','115200, 8N1'],14)
s.line([(215,572),(30,572)]);s.text(86,605,['LED[7:1]: software','LED0: clock counter'],14)
s.text(443,674,'RISC-V executes either scope_selftest.c OR zero-test firmware',15)
s.box(655,710,145,125,['u_rec','rec_mmio','data / status','control'],17)
s.line([(640,575),(700,575),(700,710)],double=True)
s.text(748,652,['ext_we / ext_idx','ext_wdata / ext_rdata'],13)
s.box(720,835,20,600,fill='#eeeeee')
s.text(777,1416,['MMIO','fan-out'],13)
s.box(205,735,145,105,['u_adc : XADC','VAUX11 only','DRP read'],17)
s.line([(30,783),(205,783)]);s.text(86,714,['0-1 V nominal','J5-9 P / J5-10 N'],14)
s.box(390,737,160,103,['source MUX','external XADC','or digital DRP'],16)
s.line([(350,782),(390,782)])
s.box(210,871,340,61,['demo_data / demo_delay','0x4000 <-> 0xC000'],16,fill='#eeeeee')
s.line([(470,871),(470,840)])
s.box(210,975,340,135,['u_xadc : xadc_sampler','DRP poll: 20 kHz (50 us)','1024 x 16-bit synchronous FIFO','DRDY watchdog / overflow flag'],17)
s.line([(550,815),(590,815),(590,951),(470,951),(470,975)],double=True)
s.text(638,887,['DRP req','/ response'],12)
s.line([(550,1040),(720,1040)],double=True)
s.text(630,1000,['peek DATA / STATUS','explicit POP command'],13)
s.box(210,1170,340,90,['u_trigger : trigger_unit','threshold / edge / holdoff=64 samples'],17)
s.box(210,1315,340,100,['u_meas : meas_unit','min / max / Vpp / mean','1024-sample windows'],17)
s.line([(260,1110),(260,1145),(190,1145),(190,1360),(210,1360)])
s.line([(190,1215),(210,1215)])
s.text(395,1148,'adc_last + delayed sample_valid',14)
s.line([(550,1215),(720,1215)],double=True)
s.line([(550,1360),(720,1360)],double=True)
s.box(830,915,250,280)
s.text(955,944,'u_display : scope_display',17,True)
s.box(849,968,212,90,['2 banks x 1024 columns','20 bits / column','800 columns used / frame'],15,fill='#eeeeee')
s.box(849,1079,212,94,['commit toggle / bank CDC','text async FIFO + font5x7','40 MHz: 800 x 600','hsync / vsync / de / vdata'],14)
s.line([(740,1013),(830,1013)],double=True)
s.text(785,981,['COL_PUSH','COMMIT / TEXT'],12)
s.box(830,1260,250,155,['u_video_check : hdmi_meas','+ rendered-pixel counters','video_s* / content_s* -> CPU','diag_status idx60','commit_count idx61'],16)
s.line([(955,1195),(955,1260)])
s.line([(830,1340),(740,1340)],double=False)
s.line([(1080,1125),(1235,1125)],dash=True)
s.text(1190,1165,['Internal only','NO HDMI/LCD pins'],13)
s.box(210,1475,870,102,['NOT CONNECTED IN THIS TOP: HDMI ADV7511 / audio I2C / DAC0832 / adc_sweep / ILA-VIO',
 'rec_mmio retains I2C controllers; external return pins are constants, outputs are unconnected.',
 'PS boots the PL; it is not a DMA engine or a live bridge to the RISC-V in this build.'],15,fill='#f1f1f1',dash=True)
s.text(640,1700,['Double arrows: grouped requests / responses. Single arrows: direction. Dashed lines: control or absent output.',
 'Logical RTL hierarchy, not a placed-device floorplan. Zero-test firmware does not write waveform columns.',
 'Current source snapshot; module presence does not imply external I/O or application validation.'],15)
s.save('顶层框图_当前无屏版.svg')

s=SVG(1400,850)
s.text(700,40,'Figure 2. CPU pipeline and memory-mapped I/O boundary',25,True)
s.box(25,75,1350,740)
for x,title,lines in [(70,'IFU',['PC / prediction','sync IMEM response']), (325,'IDU',['decode / register file','CSR / operands']), (580,'EXU',['ALU / branch','MDU multicycle']), (835,'LSU',['memory access','DCache / MMIO']), (1090,'WBU',['architectural writeback','register result'])]:
 s.box(x,170,215,120);s.text(x+107,199,title,23,True);s.text(x+107,236,lines,17)
 if x<1090:s.line([(x+215,228),(x+255,228)])
s.line([(1190,290),(1190,340),(430,340),(430,290)],dash=True);s.text(800,333,'result forwarding / hazards / flush / ready-valid control',16)
s.box(70,390,260,90,['IMEM 64 KiB: sync BRAM','ICache bypass in current RTL'],17)
s.line([(175,290),(175,390)],double=True)
s.box(820,390,300,90,['soc_bus: decode + read MUX','MMIO > code window > data RAM'],17)
s.line([(943,290),(943,390)],double=True)
s.box(590,555,220,95,['data RAM 128 KiB','DRAM is default slave','STRICT_DECODE=0'],16)
s.box(865,555,230,95,['0x1000_0000 MMIO','UART / LED / timer / PLIC','rec_mmio extension'],16)
s.box(1125,555,210,95,['code window','0x0002_0000','IMEM second access'],16)
s.line([(870,480),(700,555)],double=True);s.line([(975,480),(975,555)],double=True);s.line([(1080,480),(1230,555)],double=True)
s.text(700,710,['MMIO is uncached load/store I/O, not an IN/OUT instruction space and not AXI streaming.',
 'Efficiency needs retired-instruction + stall measurements; a moving LED is only a liveness indicator.',
 'AXI-Lite / PS host path disabled; no ADC DMA in the active data path.'],18)
s.save('CPU与MMIO结构.svg')

# Parse the real XSim VCD. All times below are VCD ticks of 1 ps.
vcd=Path(r'D:\scope_e_verify\io_review.vcd')
stack=[];signals={};changes={};now=0
for line in vcd.read_text().splitlines():
 p=line.split()
 if not p:continue
 if p[0]=='$scope':stack.append(p[2])
 elif p[0]=='$upscope':stack.pop()
 elif p[0]=='$var':
  ident=p[3];name='/'.join(stack+[p[4]]);signals[name]=(ident,int(p[2]));changes.setdefault(ident,[])
 elif line.startswith('#'):now=int(line[1:])
 elif line[0] in '01xz' and len(line)>1:changes[line[1:]].append((now,line[0]))
 elif line[0]=='b':
  val,ident=line[1:].split();changes[ident].append((now,val))
def path(short):
 matches=[n for n in signals if n.endswith('/'+short)]
 assert len(matches)==1,(short,matches)
 return matches[0]
def points(short):return changes[signals[path(short)][0]]
def value(short,t):
 p=points(short);i=bisect_right([a for a,b in p],t)-1
 return p[i][1] if i>=0 else 'x'
def integer(v):
 try:return int(v,2)
 except ValueError:return None
def rises(short):return [t for t,v in points(short) if v=='1']
def wave(name,title,subs,start,end,note):
 h=130+len(subs)*63;s=SVG(1450,h)
 s.text(725,30,title,23,True);s.text(725,57,note,14)
 x0=255;x1=1415;scale=(x1-x0)/(end-start)
 for j in range(9):
  t=start+(end-start)*j/8;x=x0+(t-start)*scale
  s.line([(x,92),(x,h-26)],dash=True,arrow=False)
  s.text(x,80,f'{t/1e6:.4f} us',12)
 for row,(short,label) in enumerate(subs):
  y=113+row*63;s.text(239,y+10,label,15,anchor='end')
  n=path(short);width=signals[n][1];pts=[(start,value(short,start))]+[(t,v) for t,v in points(short) if start<t<end]+[(end,value(short,end))]
  if width==1:
   poly=[]
   for k,(t,v) in enumerate(pts):
    xx=x0+(t-start)*scale;yy=y+26-(24 if v=='1' else 0)
    if poly:poly.append((xx,poly[-1][1]))
    poly.append((xx,yy))
   s.line(poly,arrow=False)
  else:
   for k,((ta,va),(tb,vb)) in enumerate(zip(pts,pts[1:])):
    xa=x0+(ta-start)*scale;xb=x0+(tb-start)*scale
    if xb<=xa:continue
    s.line([(xa,y+14),(min(xa+4,xb),y),(max(xa+4,xb-4),y),(xb,y+14),(max(xa+4,xb-4),y+28),(min(xa+4,xb),y+28),(xa,y+14)],arrow=False)
    if xb-xa>(max(47,len(hex(integer(va)))*8+10) if integer(va) is not None else 47):
     v=integer(va);lab=hex(v) if v is not None else va
     s.text((xa+xb)/2,y+19,lab,13)
 s.save(name)
den0=rises('den')[0]
wave('波形1_DRP采样.svg','Figure 3. Actual XSim trace: DRP capture and sample alignment',
 [('clk','CPU clk'),('den','DEN'),('xadc_drdy','DRDY (model)'),('st','sampler state'),('rx','latched DRP rx'),('do_wr','FIFO do_wr'),('adc_last','adc_last'),('adc_stb','sample_stb'),('sample_valid','meas/trigger valid'),('adc_level','FIFO level')],den0-40000,den0+340000,'Digital DRP model / scope_selftest firmware. This is simulation, not a physical XADC or ILA capture.')
pop0=rises('adc_rd_en')[0]
wave('波形2_MMIO读与弹出.svg','Figure 4. Actual XSim trace: status polling, peek, explicit POP',
 [('clk','CPU clk'),('perip_ren','CPU read request'),('perip_addr','byte address'),('bus_mmio_idx','MMIO word index'),('adc_rd_data','FIFO head (peek)'),('perip_wen','CPU write request'),('perip_wdata','CPU write data'),('adc_rd_en','POP pulse'),('do_rd','actual FIFO read'),('adc_level','FIFO level')],pop0-1800000,pop0+160000,'MMIO reads have no pop side effect. ADC_CTL=0x5 writes enable+pop; only do_rd consumes one item.')
start=100000000;end=300000000;edges=[t for t in rises('clk') if start<=t<end]
metrics={'source':'actual XSim short trace, digital self-test, not a board benchmark','interval_us':[100,300],'cpu_cycles':len(edges)}
for short in ['LSU_retire_wb','IFU_stall','load_use_stall','dcache_hold','EXU_mdu_busy']:
 metrics[short+'_high_cycles']=sum(value(short,t-1)=='1' for t in edges)
metrics['short_trace_CPI']=len(edges)/metrics['LSU_retire_wb_high_cycles']
metrics['sample_count_at_end']=integer(value('adc_cnt',end-1))
metrics['fifo_level_at_end']=integer(value('adc_level',end-1))
(out/'短窗口仿真计数.json').write_text(json.dumps(metrics,indent=2),encoding='utf-8')
trans=[(t,integer(v)) for t,v in points('perip_addr') if pop0-1800000<t<pop0+100000]
(out/'波形窗口.json').write_text(json.dumps({'DRP_first_den_ns':den0/1000,'first_pop_ns':pop0/1000,'address_changes_near_pop':trans},indent=2))
print(json.dumps(metrics,indent=2))

# Explicitly schematic CDC waveform, with two clocks in arbitrary display units.
s=SVG(1450,625);s.text(725,32,'Figure 5. Commit and bank handover (RTL timing illustration)',23,True)
s.text(725,60,'Not sampled from VCD. Only one outstanding commit is safe; software waits for bank acknowledgement.',15)
rows=[('CPU commit',[0,0,1,0,0,0,0,0,0,0,0,0]),('commit_tgl',[0,0,1,1,1,1,1,1,1,1,1,1]),('pix commit_s2',[0,0,0,0,1,1,1,1,1,1,1,1]),('pix commit_pend',[0,0,0,0,0,1,1,1,0,0,0,0]),('pix frame_tick',[0,0,0,0,0,0,0,1,0,0,0,0]),('pix bank_r',[0,0,0,0,0,0,0,0,1,1,1,1]),('CPU wr_bank',[1,1,1,1,1,1,1,1,1,1,0,0])]
for r,(label,vals) in enumerate(rows):
 y=100+r*60;s.text(235,y+15,label,16,anchor='end');pts=[]
 for i,v in enumerate(vals):
  x=260+i*95;yy=y+30-25*v
  if pts:pts.append((x,pts[-1][1]))
  pts.append((x,yy))
 pts.append((1400,pts[-1][1]));s.line(pts,arrow=False)
s.text(725,565,['Commit crosses as a toggle; pixel domain waits for frame boundary before changing read bank.',
 'Read bank synchronizes back; CPU writes the opposite bank. Edges here show causal order, not exact clock phase.'],16)
s.save('波形3_换帧握手示意.svg')

s=SVG(1450,360);s.text(725,35,'Figure 6. UART example: 0x55, 115200 baud, 8N1 (illustration)',23,True)
s.text(725,66,'Not a measured J8 waveform; current two test applications do not transmit diagnostic text.',16)
bits=[1,0,1,0,1,0,1,0,1,0,1,1];labels=['idle','start','D0=1','D1=0','D2=1','D3=0','D4=1','D5=0','D6=1','D7=0','stop','idle']
pts=[]
for i,(v,label) in enumerate(zip(bits,labels)):
 x=80+i*108;yy=180-55*v
 if pts:pts.append((x,pts[-1][1]))
 pts.append((x,yy));s.text(x+54,220,label,15)
pts.append((1376,pts[-1][1]));s.line(pts,arrow=False)
s.text(725,285,['TX: parallel byte -> start + 8 LSB-first data bits + stop. CPU must poll busy before send.',
 '50 MHz / 115200 = 434 integer cycles per bit; 10 bits per byte, about 86.8 us/byte.'],17)
s.save('波形4_UART帧示意.svg')

# Evidence file hashes, relative paths and line locators.
names=['project_src/board_top_rec.sv','board/recorder_core.sv','board/board_top.sv','board/soc_bus.sv','rtl/soc_map.sv','rtl/myCPU.sv','rtl/CSR.sv','board/xadc_sampler.sv','board/rec_mmio.sv','board/scope_display.sv','board/async_fifo.sv','board/uart_tx.sv','board/uart_rx.sv','scope_selftest.c','scope_zero_ground_test/scope_zero_test.c','v9_board_rec.xdc']
record=[]
for name in names:
 p=src/name;record.append({'path':name,'sha256':hashlib.sha256(p.read_bytes()).hexdigest()})
(out/'源码核对清单.json').write_text(json.dumps(record,indent=2),encoding='utf-8')
print('DIAGRAMS_AND_TRACE_PLOTS_CREATED')
