from pathlib import Path
import json

out=Path(__file__).resolve().parent
if out.name=="scripts":out=out.parent
index=json.loads((out/'signal_index.json').read_text())
events=json.loads((out/'events.json').read_text())
T='tb_scope_uart.';D=T+'dut.';S=D+'u_soc.';V=D+'u_display.';A=D+'u_xadc.'
def ev(name,val=None,after=0):
    return [t for t,v in events[name] if t>=after and (val is None or v==val)]
cap=ev(T+'capture_requested','1')[0]
pop=ev(A+'do_rd','1',cap+20000000)[0]
den=ev(T+'den','1',cap)[0]
rx=ev(S+'con_rx_valid','1')[0]
col=ev(D+'col_wr','1',cap)[0]
trig=ev(D+'trig_count','1',cap)[0]
commit=ev(D+'disp_commit','1')[0]
bank=ev(V+'bank_r','1')[0]
led=ev(S+'led_reg','11111')[0]
hs=ev(T+'hs','0',bank+100000000)[0]
figs=[]
def add(id,title,start,end,rows,boxes,code,read,check):
    figs.append(dict(id=id,title=title,start=int(start),end=int(end),rows=rows,boxes=boxes,code=code,read=read,check=check))
# Row entries: exact full VCD path, category, display radix. No invented signal alias.
def r(name,cat,radix='hex'):return [name,cat,radix]
add('01_reset','复位释放与CPU开始访问',0,1400000,
 [r(T+'rst_n','reset'),r(D+'rst','reset'),r(S+'cpu_rst','reset'),r(S+'perip_wen','bus'),r(S+'perip_addr','bus')],
 [[180000,270000,0,2,'A'],[500000,1000000,3,4,'B']],
 ['tb_scope_uart.sv:#200;rst_n=1','board/reset_sync.sv','sw/crt0.S:_start'],
 'A：rst_n在200ns解除，cpu_rst在同步后解除；B：CPU随后发出数据侧访问，说明已离开复位。',
 '复位解除前无有效软件写；解除后出现确定地址和写选通。本图不包含板级MMCM锁定或SW0同步验证。')
add('02_uart_rx','串口输入p与接收FIFO',rx-10500000,rx+1800000,
 [r(T+'rx','uart'),r(S+'con_rx_valid','uart'),r(S+'con_rx_data','uart'),r(S+'rx_avail','uart'),r(S+'rx_cnt','uart','dec'),r(S+'rx_pop','uart')],
 [[rx-10000000,rx,0,0,'A'],[rx-100000,rx+1500000,1,5,'B']],
 ['scope_uart_diag.c:rx()','board/uart_rx.sv','board/board_top.sv:rx_fifo'],
 'A：rx承载字符p，ASCII=0x70，8位数据按低位先发；B：接收器给出valid、FIFO非空，CPU读出后写RXPOP。',
 '接收字节为0x70，rx_cnt从0到1再到0，rx_pop只在有数据时生效。仿真UART为1Mbaud，实板为115200。')
add('03_uart_mmio','软件读取UART并显式弹出',rx-100000,rx+2200000,
 [r(S+'perip_ren','bus'),r(S+'perip_wen','bus'),r(S+'perip_addr','bus'),r(S+'bus_mmio_idx','bus','dec'),r(S+'mmio_rdata','bus'),r(S+'rx_avail','uart'),r(S+'rx_pop','uart'),r(S+'rx_cnt','uart','dec')],
 [[rx,rx+2100000,0,7,'A']],
 ['scope_uart_diag.c:rx():rd(3),rd(2),R(6)=1','board/soc_bus.sv:mmio_idx','board/board_top.sv:rx_pop'],
 'RXSTAT在0x1000000c、RXDATA在0x10000008；RXPOP写地址0x10000018。读队头只是peek，真正减少rx_cnt的是显式POP。',
 '地址、读写方向、索引3/2/6对应软件；一个接收字节最终只出队一次。重复MMIO读取不应被误认成重复接收。')
add('04_drp','DRP请求、返回与FIFO入队',den-60000,den+440000,
 [r(T+'den','adc'),r(T+'addr','adc'),r(D+'xadc_drdy','adc'),r(A+'st','adc','dec'),r(A+'rx','adc'),r(A+'do_wr','adc'),r(D+'adc_last','adc'),r(D+'adc_stb','adc'),r(D+'sample_valid','adc'),r(D+'adc_level','adc','dec')],
 [[den-10000,den+180000,0,5,'A'],[den+140000,den+300000,6,9,'B']],
 ['board/xadc_sampler.sv:den,cap_now,do_wr','board/recorder_core.sv:sample_valid<=adc_stb','scope_uart_diag.c:capture():R(38)=3'],
 'A：den请求DRP地址0x1b，drdy返回后状态机锁存16位数据；B：入FIFO并更新adc_last，sample_valid比adc_stb晚一拍，与寄存数据对齐。',
 '每次成功DRP返回只入队一次，level增加1；控制有效后数据确定。本图DRP来自数字模型，不是物理XADC转换时序。')
add('05_adc_mmio','ADC队头读取、POP与FIFO水位',pop-2000000,pop+700000,
 [r(S+'perip_ren','bus'),r(S+'perip_wen','bus'),r(S+'perip_addr','bus'),r(S+'bus_mmio_idx','bus','dec'),r(S+'perip_wdata','bus'),r(D+'adc_rd_data','adc'),r(D+'adc_rd_en','adc'),r(A+'do_rd','adc'),r(D+'adc_level','adc','dec'),r(D+'adc_ovf','adc')],
 [[pop-1900000,pop+120000,0,8,'A']],
 ['scope_uart_diag.c:capture():rd(36),rd(37),rd(35),R(38)=5','board/rec_mmio.sv:idx38','board/xadc_sampler.sv:do_rd'],
 '状态索引36判断非空，索引35读取队头；写索引38、数据5产生adc_rd_en，FIFO在do_rd时真正出队。',
 '读ADC_DATA时水位不变；成功POP时水位减1且adc_ovf保持0。若同时入队，应按入队减出队检查水位。')
add('06_column','采样值转换为列摘要并写显示RAM',col-1200000,col+500000,
 [r(S+'perip_wen','bus'),r(S+'perip_addr','bus'),r(S+'perip_wdata','bus'),r(D+'ext_we','bus'),r(D+'ext_idx','bus','dec'),r(D+'col_wr','display'),r(D+'col_col','display','dec'),r(D+'col_min','display','dec'),r(D+'col_max','display','dec'),r(D+'col_wr_bank','display')],
 [[col-250000,col+160000,0,9,'A']],
 ['scope_uart_diag.c:capture():y=568-((v*536)>>12);R(32)=...','board/rec_mmio.sv:idx32','board/scope_display.sv:mem[{wr_bank,wr_col}]'],
 '软件把12位码转换成纵坐标，写0x10000080；rec_mmio在下一拍产生col_wr并拆出列号和min/max，显示RAM随后在写时钟沿接收。',
 '列号0到799顺序写入；min=max表示单点列。1024码对应y=434，3072码对应y=166；地址必须落在当前写bank。')
add('07_trigger','对齐样本越过阈值后触发',trig-180000,trig+180000,
 [r(D+'adc_last','adc'),r(D+'adc_stb','adc'),r(D+'sample_valid','adc'),r(D+'trig_en','adc'),r(D+'trig_th','adc'),r(D+'trig_above','adc'),r(D+'trig_fired','adc'),r(D+'trig_count','adc','dec')],
 [[trig-120000,trig+40000,0,7,'A']],
 ['scope_uart_diag.c:capture():R(43)=0x8000;R(44)=3;R(44)=1','board/trigger_unit.sv:rise,cond,sample_valid'],
 'adc_last由0x4000变为0xc000，高于0x8000；在sample_valid有效的时钟沿，above和fired置1，trig_count递增。',
 '只有有效样本触发判断；计数变化与上升沿一致。这里只验证触发检测，采集帧并没有按触发位置重新对齐。')
add('08_commit','提交请求跨入像素域',commit-100000,commit+300000,
 [r(D+'disp_commit','display'),r(D+'commit_count','display','dec'),r(V+'commit_tgl','display'),r(V+'commit_s1','display'),r(V+'commit_s2','display'),r(V+'commit_s3','display'),r(V+'commit_pend','display'),r(V+'bank_r','display')],
 [[commit-10000,commit+220000,0,6,'A']],
 ['scope_uart_diag.c:capture():R(42)=1','board/scope_display.sv:commit_tgl,commit_s1/s2/s3,commit_pend'],
 'CPU提交单拍变为toggle；像素域分级同步后检测变化并置commit_pend。此时bank_r尚不翻转。',
 '一次提交仅形成一次待处理事件；不能把同步级延迟误判成丢请求。该协议只支持一个未确认提交，不是请求队列。')
add('09_bank','帧边界翻转读bank并回传确认',bank-160000,bank+300000,
 [r(V+'commit_pend','display'),r(D+'frame_tick','display'),r(V+'bank_r','display'),r(V+'bank_r_s1','display'),r(V+'bank_r_s2','display'),r(D+'col_wr_bank','display'),r(D+'disp_commit','display')],
 [[bank-50000,bank+180000,0,5,'A']],
 ['scope_uart_diag.c:capture():while((rd(33)&1)==bank)','board/scope_display.sv:if(frame_tick && commit_pend)','board/scope_display.sv:wr_bank=~bank_r_s2'],
 'frame_tick遇到待提交事件时bank_r翻转；bank_r经两级回到CPU域后，col_wr_bank切换到相反bank，软件轮询得到确认。',
 '读bank只在帧边界变化；写bank在同步后与读bank相反。单次ack仅证明这次换帧，不是所有CDC场景的证明。')
add('10_video','内部视频行同步、有效区与像素',hs-6000000,hs+55000000,
 [r(T+'hs','display'),r(T+'vs','display'),r(T+'de','display'),r(T+'pixels','display'),r(V+'de_d','display'),r(V+'trace_on','display')],
 [[hs-100000,hs+3400000,0,2,'A'],[hs+5000000,hs+25000000,2,5,'B']],
 ['board/hdmi_timing.sv','board/scope_display.sv:de_o<=de_d,vdata_o','board/recorder_core.sv:u_video_check'],
 'A：低有效hs为行同步脉冲；B：de标识有效像素区，pixels是渲染结果。800x600、40MHz像素时钟，每行1056像素，约26.4us。',
 '检查行周期、hs脉宽及de有效宽度；仅看计数通过不能保证所有像素/同步相位。当前hs/vs/de/pixels仅内部连接，没有外部HDMI引脚。')
txstart=rx+3000000
add('11_uart_tx','CPU发送PONG的串行输出',rx+1800000,rx+14800000,
 [r(S+'perip_wen','bus'),r(S+'perip_addr','bus'),r(S+'perip_wdata','bus'),r(S+'uart_busy','uart'),r(T+'tx','uart')],
 [[rx+1800000,rx+13500000,0,4,'A']],
 ['scope_uart_diag.c:tx():while(rd(1)&1);R(0)=c','scope_uart_diag.c:main():text("PONG\\r\\n")','board/uart_tx.sv'],
 'CPU向TXDATA索引0写字符，uart_busy置1，tx输出起始位、8个数据位和停止位；软件等待busy解除才发下一字节。',
 '解码得到PONG，停止位为1；busy期间没有丢失软件连续字符。仿真1us/位，实板约8.68us/位。')
add('12_led','软件状态写入LED寄存器',led-600000,led+300000,
 [r(S+'perip_wen','bus'),r(S+'perip_addr','bus'),r(S+'perip_wdata','bus'),r(S+'led_reg','bus'),r(T+'led','bus'),r(D+'adc_ovf','adc')],
 [[led-200000,led+120000,0,4,'A']],
 ['scope_uart_diag.c:capture():R(4)=ovf?0x40:0x1f','board/board_top.sv:led_reg','project_src/board_top_rec.sv:assign led={software_led,clock_counter[24]}'],
 '软件写LED索引4、地址0x10000010，数据0x1f；led_reg锁存后传到recorder_core的7位led端口。',
 '本次ovf=0走0x1f分支。实板这7位映射到LED[7:1]，LED0来自另一个硬件计数器，不能直接按TB位号解释实板LED0。')
(out/'figures.json').write_text(json.dumps(figs,ensure_ascii=False,indent=2),encoding='utf-8')
wave=out/'waves';wave.mkdir(exist_ok=True)
colors={'reset':0,'uart':2,'bus':3,'adc':4,'display':7}
rc='hide_sst 1\nhier_max_level 2\nfontname_signals Monospace 14\nfontname_waves Monospace 13\ncolor_0 e0e0e0\ncolor_1 e0e0e0\ncolor_grid 303030\ncolor_time e0e0e0\nsplash_disable 1\n'
(wave/'io.gtkwaverc').write_text(rc)
for fig in figs:
    gtkw=['[*]',f'[dumpfile] "D:/scope_uart_20261208/IO_Waveforms/waves/{fig["id"]}.vcd"','[size] 1500 800','[pos] 0 0','[signals_width] 360','[sst_expanded] 0']
    for name,cat,radix in fig['rows']:
        assert name in index,name
        gtkw += ['@28' if index[name]['width']==1 else ('@24' if radix=='dec' else '@22'),f'[color] {colors[cat]}',name+index[name]['range']]
    (wave/f'{fig["id"]}.gtkw').write_text('\n'.join(gtkw)+'\n')
    (wave/f'{fig["id"]}.tcl').write_text(f'gtkwave::/Edit/Set_Trace_Max_Hier 2\ngtkwave::setZoomRangeTimes {fig["start"]} {fig["end"]}\ngtkwave::setMarker {fig["start"]}\n')

# Clip the real VCD without resampling or inventing values; retain absolute times.
source=Path(r'D:\scope_uart_20261208\checks\io_datapath.vcd')
handles={};values={};now=0;header=[];in_header=True;active=[];pending=sorted(figs,key=lambda f:f['start'])
def start(fig):
    f=(wave/f'{fig["id"]}.vcd').open('w');f.writelines(header);f.write(f'#{fig["start"]}\n')
    for val in values.values():f.write(val)
    handles[fig['id']]=f;active.append(fig)
with source.open() as f:
    for line in f:
        if in_header:
            header.append(line)
            if '$enddefinitions' in line:in_header=False
            continue
        if line.startswith('#'):
            now=int(line[1:])
            while pending and pending[0]['start']<=now:start(pending.pop(0))
            for fig in active[:]:
                if now>fig['end']:
                    handles[fig['id']].write(f'#{fig["end"]}\n');handles[fig['id']].close();active.remove(fig)
            if not pending and not active:break
            for fig in active:handles[fig['id']].write(line)
        elif line and line[0] in '01xzbr':
            p=line.split();ident=p[1] if line[0] in 'br' else line[1:].strip();values[ident]=line
            for fig in active:handles[fig['id']].write(line)
for fig in active:handles[fig['id']].close()
assert not pending and not active,'Trace did not reach all requested windows'
print('PREPARED',len(figs),'GTKWave views')
