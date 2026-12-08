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
s.text(640,37,'图1  RISC-V 示波器：当前无屏验证顶层',26,True)
s.text(640,65,'board_top_rec / 当前硬件设计；数字自检、零点检测、串口诊断使用独立固件',15)
s.box(14,82,1252,1680)
s.box(150,110,980,1555)
s.text(170,140,'xc7z020clg484-1 芯片：PS 启动平台 + PL 硬件设计',19,True,'start')
s.box(205,165,455,130)
s.text(432,192,'u_ps : ps_init_wrapper (PS)',19,True)
s.text(432,222,['BootROM / ARM 一级引导 / ARM 交接程序','SD0 + DDR / 固定 MIO 引脚','与 RISC-V 软核之间无 AXI 连接'],16)
s.line([(40,225),(205,225)],double=True,bus='DQ32 / MIO54',at=(115,225));s.text(91,163,['TF 卡 / SD0','DDR / 固定 MIO 引脚'],15)
s.box(785,165,310,160)
s.text(940,195,'时钟与复位',21,True)
s.box(807,209,266,51,['单个 MMCME2_BASE + BUFG 缓冲','100 MHz → 50 / 40 MHz'],15,fill='#c5c5c5')
s.box(807,271,266,45,['reset50 / reset40：各三级同步','SW0：两级同步 + 复位时锁存'],14,fill='#dedede')
s.line([(1240,250),(1095,250)]);s.text(1193,190,['SYS_CLK','100 MHz'],15)
s.line([(1240,292),(1095,292)]);s.text(1170,318,'BTN_RST_N (1)',11);s.line([(1240,337),(1116,337),(1116,313),(1095,313)]);s.text(1170,357,'SW0 (1)',11);
s.box(175,330,930,1290,dash=True)
s.text(195,355,'PL 逻辑：u_adc + 输入选择器 + u_scope（处理模块）',17,True,'start')
s.box(215,385,450,250)
s.text(440,413,'u_soc : board_top',20,True)
s.box(238,437,200,92,['RV32IM 五级流水 CPU','DCache；ICache 旁路','50 MHz'],17)
s.box(475,437,165,92,['指令存储器 64 KiB','数据存储器 128 KiB','hex 文件初始化'],16)
s.line([(439,480),(474,480)],double=True,bus=65,at=(456,480))
s.box(238,550,402,48,['soc_bus + 基础 MMIO / 串口 / 指示灯'],16)
s.line([(335,530),(335,550)],double=True,bus=100,at=(335,540))
s.line([(555,530),(555,550)],double=True,bus=200,at=(555,540))
s.text(440,622,'AXIL_EN=0 / EXT_MMIO=1 / IROM_BOOT=0',15)
s.line([(30,459),(215,459)]);s.text(115,450,'A16 RX (1)',11);s.line([(215,487),(30,487)]);s.text(115,510,'A17 TX (1)',11);s.text(85,413,['PL 串口','115200, 8N1'],14)
s.line([(215,572),(30,572)],bus=8);s.text(86,605,['LED[7:1]：软件控制','LED0：时钟计数'],14)
s.text(443,674,'RISC-V：运行 scope_selftest.c 或零点检测、串口诊断固件',15)
s.box(655,710,145,125,['u_rec','rec_mmio','数据 / 状态','控制'],17)
s.line([(640,575),(700,575),(700,710)],double=True,bus=71,at=(700,684))
s.text(775,635,['we1 / idx6','wdata32 / rdata32'],13)
s.box(720,835,20,600,fill='#eeeeee')
s.text(777,1416,['MMIO','地址译码分发'],13)
s.box(205,735,145,105,['u_adc : XADC','仅使用 VAUX11','DRP 读取'],17)
s.line([(30,770),(205,770)]);s.line([(30,805),(205,805)]);s.text(95,755,'analog_p (1)',11);s.text(95,826,'analog_n (1)',11);s.text(86,714,['标称输入范围 0～1 V','J5-9 正端 / J5-10 负端'],14)
s.box(390,737,160,103,['输入源选择器','外部 XADC 采样','或数字 DRP 仿真源'],16)
s.line([(350,782),(390,782)],double=True,bus=25,at=(371,782))
s.box(210,871,340,61,['demo_data / demo_delay','0x4000 <-> 0xC000'],16,fill='#eeeeee')
s.line([(470,871),(470,840)],double=True,bus=25,at=(470,855))
s.box(210,975,340,135,['u_xadc : xadc_sampler','DRP 轮询：20 kHz（50 μs）','1024 × 16 位同步 FIFO','DRDY 超时监测 / 溢出标志'],17)
s.line([(550,815),(590,815),(590,951),(470,951),(470,975)],double=True,bus=42,at=(590,915))
s.text(654,872,['DRP 请求','/ 响应'],12)
s.line([(550,1040),(720,1040)],double=True,bus=95)
s.text(630,1000,['读取 DATA / STATUS','显式 POP 弹出命令'],13)
s.box(210,1170,340,90,['u_trigger : trigger_unit','阈值 / 边沿 / 保持间隔 64 点'],17)
s.box(210,1315,340,100,['u_meas : meas_unit','最小值 / 最大值 / 峰峰值 / 均值','每个统计窗口 1024 点'],17)
s.line([(260,1110),(260,1145),(190,1145),(190,1360),(210,1360)],bus=17,at=(190,1280))
s.line([(190,1215),(210,1215)])
s.text(395,1148,'adc_last + 延迟后的 sample_valid',14)
s.line([(550,1215),(720,1215)],double=True,bus=54)
s.line([(550,1360),(720,1360)],bus=80)
s.box(830,915,250,280)
s.text(955,944,'u_display : scope_display',17,True)
s.box(849,968,212,90,['双缓冲：每组 1024 列','每列 20 位','每帧使用 800 列'],15,fill='#eeeeee')
s.box(849,1079,212,94,['提交翻转握手 / 缓冲组跨时钟域','文本异步 FIFO + font5x7 字库','40 MHz：800 × 600','hsync / vsync / de / vdata'],14)
s.line([(740,1013),(830,1013)],double=True,bus=45)
s.text(785,981,['COL_PUSH','COMMIT / TEXT'],12)
s.box(830,1260,250,155,['u_video_check : hdmi_meas','+ 渲染像素计数器','video_s* / content_s* → CPU','diag_status idx60','commit_count idx61'],16)
s.line([(955,1195),(955,1260)],bus=20)
s.line([(830,1340),(740,1340)],double=False,bus=2)

s.text(1190,1165,['仅内部验证','未引出 HDMI/LCD 引脚','（无外部连线）'],13)
s.box(210,1475,870,102,['本顶层未连接：HDMI ADV7511 / 音频 I2C / DAC0832 / adc_sweep / ILA-VIO',
 'rec_mmio 保留 I2C 控制器；外部返回信号接常量，输出未连接。',
 'PS 负责启动和配置 PL；当前设计未用 PS 实现 DMA 或与 RISC-V 的实时通信。'],15,fill='#f1f1f1',dash=True)
s.text(640,1700,['双箭头：双向传输；单箭头：单向传输；斜杠 + 数字：成组信号位宽。',
 'UART RX/TX、模拟输入 P/N 各为单根线；成组连线的位宽含义见信号位宽说明表。',
 'PS 边界合并绘制 DDR 与固定 MIO；存储器各端口位宽见说明表。当前无物理 HDMI 输出。'],15)
s.save('顶层框图_当前无屏版_中文.svg')

