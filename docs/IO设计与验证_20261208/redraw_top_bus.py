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
 def line(self,pts,double=False,dash=False,arrow=True,bus=None,at=None):
  self.parts.append('<polyline points="'+' '.join(f'{x},{y}' for x,y in pts)+'" fill="none" stroke="black" stroke-width="1.6"'+(' stroke-dasharray="6 5"' if dash else '')+(' marker-end="url(#arrow)"' if arrow else '')+(' marker-start="url(#arrow)"' if double else '')+'/>')
  if bus is not None:
   geometry=' '.join(f'{x},{y}' for x,y in pts)
   self.parts.append(f'<polyline points="{geometry}" fill="none" stroke="black" stroke-width="5"/>')
   self.parts.append(f'<polyline points="{geometry}" fill="none" stroke="white" stroke-width="2" marker-end="url(#arrow)"'+(' marker-start="url(#arrow)"' if double else '')+'/>')
   if at is None:
    a,b=max(zip(pts,pts[1:]),key=lambda ab:(ab[1][0]-ab[0][0])**2+(ab[1][1]-ab[0][1])**2)
    x=(a[0]+b[0])/2;y=(a[1]+b[1])/2
   else:x,y=at
   self.parts.append(f'<path d="M{x-5},{y+7} L{x+5},{y-7}" stroke="black" stroke-width="1.7"/>')
   self.text(x+10,y-9,str(bus),12,anchor='start')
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
s.line([(40,225),(205,225)],double=True,bus='DQ32 / MIO54',at=(115,225));s.text(91,163,['TF / SD0','DDR / fixed MIO'],15)
s.box(785,165,310,160)
s.text(940,195,'CLOCK / RESET',21,True)
s.box(807,209,266,51,['ONE MMCME2_BASE + BUFGs','100 MHz -> 50 / 40 MHz'],15,fill='#c5c5c5')
s.box(807,271,266,45,['reset50 / reset40: 3 FF each','SW0: 2 FF + reset-time latch'],14,fill='#dedede')
s.line([(1240,250),(1095,250)]);s.text(1193,190,['SYS_CLK','100 MHz'],15)
s.line([(1240,292),(1095,292)]);s.text(1170,318,'BTN_RST_N (1)',11);s.line([(1240,337),(1116,337),(1116,313),(1095,313)]);s.text(1170,357,'SW0 (1)',11);
s.box(175,330,930,1290,dash=True)
s.text(195,355,'PL logic: u_adc + source MUX + u_scope (processing blocks)',17,True,'start')
s.box(215,385,450,250)
s.text(440,413,'u_soc : board_top',20,True)
s.box(238,437,200,92,['RV32IM five-stage CPU','DCache; ICache bypass','50 MHz'],17)
s.box(475,437,165,92,['IMEM 64 KiB','data RAM 128 KiB','hex initialization'],16)
s.line([(439,480),(474,480)],double=True,bus=65,at=(456,480))
s.box(238,550,402,48,['soc_bus + base MMIO / UART / LED'],16)
s.line([(335,530),(335,550)],double=True,bus=100,at=(335,540))
s.line([(555,530),(555,550)],double=True,bus=200,at=(555,540))
s.text(440,622,'AXIL_EN=0 / EXT_MMIO=1 / IROM_BOOT=0',15)
s.line([(30,459),(215,459)]);s.text(115,450,'A16 RX (1)',11);s.line([(215,487),(30,487)]);s.text(115,510,'A17 TX (1)',11);s.text(85,413,['PL UART','115200, 8N1'],14)
s.line([(215,572),(30,572)],bus=8);s.text(86,605,['LED[7:1]: software','LED0: clock counter'],14)
s.text(443,674,'RISC-V executes either scope_selftest.c OR zero-test firmware',15)
s.box(655,710,145,125,['u_rec','rec_mmio','data / status','control'],17)
s.line([(640,575),(700,575),(700,710)],double=True,bus=71,at=(700,684))
s.text(775,635,['we1 / idx6','wdata32 / rdata32'],13)
s.box(720,835,20,600,fill='#eeeeee')
s.text(777,1416,['MMIO','fan-out'],13)
s.box(205,735,145,105,['u_adc : XADC','VAUX11 only','DRP read'],17)
s.line([(30,770),(205,770)]);s.line([(30,805),(205,805)]);s.text(95,755,'analog_p (1)',11);s.text(95,826,'analog_n (1)',11);s.text(86,714,['0-1 V nominal','J5-9 P / J5-10 N'],14)
s.box(390,737,160,103,['source MUX','external XADC','or digital DRP'],16)
s.line([(350,782),(390,782)],double=True,bus=25,at=(371,782))
s.box(210,871,340,61,['demo_data / demo_delay','0x4000 <-> 0xC000'],16,fill='#eeeeee')
s.line([(470,871),(470,840)],double=True,bus=25,at=(470,855))
s.box(210,975,340,135,['u_xadc : xadc_sampler','DRP poll: 20 kHz (50 us)','1024 x 16-bit synchronous FIFO','DRDY watchdog / overflow flag'],17)
s.line([(550,815),(590,815),(590,951),(470,951),(470,975)],double=True,bus=42,at=(590,915))
s.text(654,872,['DRP req','/ response'],12)
s.line([(550,1040),(720,1040)],double=True,bus=95)
s.text(630,1000,['peek DATA / STATUS','explicit POP command'],13)
s.box(210,1170,340,90,['u_trigger : trigger_unit','threshold / edge / holdoff=64 samples'],17)
s.box(210,1315,340,100,['u_meas : meas_unit','min / max / Vpp / mean','1024-sample windows'],17)
s.line([(260,1110),(260,1145),(190,1145),(190,1360),(210,1360)],bus=17,at=(190,1280))
s.line([(190,1215),(210,1215)])
s.text(395,1148,'adc_last + delayed sample_valid',14)
s.line([(550,1215),(720,1215)],double=True,bus=54)
s.line([(550,1360),(720,1360)],bus=80)
s.box(830,915,250,280)
s.text(955,944,'u_display : scope_display',17,True)
s.box(849,968,212,90,['2 banks x 1024 columns','20 bits / column','800 columns used / frame'],15,fill='#eeeeee')
s.box(849,1079,212,94,['commit toggle / bank CDC','text async FIFO + font5x7','40 MHz: 800 x 600','hsync / vsync / de / vdata'],14)
s.line([(740,1013),(830,1013)],double=True,bus=45)
s.text(785,981,['COL_PUSH','COMMIT / TEXT'],12)
s.box(830,1260,250,155,['u_video_check : hdmi_meas','+ rendered-pixel counters','video_s* / content_s* -> CPU','diag_status idx60','commit_count idx61'],16)
s.line([(955,1195),(955,1260)],bus=20)
s.line([(830,1340),(740,1340)],double=False,bus=2)

s.text(1190,1165,['Internal only','NO HDMI/LCD pins','(no external wire)'],13)
s.box(210,1475,870,102,['NOT CONNECTED IN THIS TOP: HDMI ADV7511 / audio I2C / DAC0832 / adc_sweep / ILA-VIO',
 'rec_mmio retains I2C controllers; external return pins are constants, outputs are unconnected.',
 'PS boots the PL; it is not a DMA engine or a live bridge to the RISC-V in this build.'],15,fill='#f1f1f1',dash=True)
s.text(640,1700,['Double arrows: both directions; single arrows: one direction. Slash + number: grouped signal width.',
 'UART RX/TX and analog P/N are individual wires. See signal-width table for every grouped link.',
 'PS boundary groups DDR + fixed MIO; memory ports have different widths (see table). No physical HDMI output.'],15)
s.save('顶层框图_当前无屏版.svg')

