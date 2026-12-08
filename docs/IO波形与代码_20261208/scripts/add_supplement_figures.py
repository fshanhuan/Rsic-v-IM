from pathlib import Path
import json
out=Path(__file__).resolve().parent
if out.name=="scripts":out=out.parent;wave=out/'waves'
figs=json.loads((out/'figures.json').read_text(encoding='utf-8'))
index=json.loads((out/'signal_index.json').read_text())
def read(path):
    stack=[];sig={};changes={};header=[];time=0;head=True
    for line in path.open():
        if head:header.append(line)
        p=line.split()
        if not p:continue
        if p[0]=='$scope':stack.append(p[2])
        elif p[0]=='$upscope':stack.pop()
        elif p[0]=='$var':
            sig['.'.join(stack+[p[4]])]={'id':p[3],'width':int(p[2]),'range':p[5] if p[5]!='$end' else ''};changes[p[3]]=[]
        elif '$enddefinitions' in line:head=False
        elif line[0]=='#':time=int(line[1:])
        elif line[0] in '01xz':changes[line[1:].strip()].append((time,line[0],line))
        elif line[0]=='b' and len(p)==2:changes[p[1]].append((time,p[0][1:],line))
    return sig,changes,header
def add(id,title,source,start,end,rows,boxes,code,read_text,check):
    sig,ch,header=read(source);index.update(sig)
    vals={};lines=[]
    for ident,ev in ch.items():
        for t,v,line in ev:
            if t<start:vals[ident]=line
            elif t<=end:lines.append((t,line))
    with (wave/f'{id}.vcd').open('w') as f:
        f.writelines(header);f.write(f'#{start}\n');f.writelines(vals.values())
        last=start
        for t,line in sorted(lines,key=lambda q:q[0]):
            if t!=last:f.write(f'#{t}\n');last=t
            f.write(line)
        f.write(f'#{end}\n')
    colors={'reset':0,'uart':2,'bus':3,'adc':4,'display':7}
    save=['[*]',f'[dumpfile] "D:/scope_uart_20261208/IO_Waveforms/waves/{id}.vcd"','[size] 1500 800','[pos] 0 0','[signals_width] 360','[sst_expanded] 0']
    for n,cat,radix in rows:
        save+=['@28' if sig[n]['width']==1 else ('@24' if radix=='dec' else '@22'),f'[color] {colors[cat]}',n+sig[n]['range']]
    (wave/f'{id}.gtkw').write_text('\n'.join(save)+'\n')
    (wave/f'{id}.tcl').write_text(f'gtkwave::/Edit/Set_Trace_Max_Hier 2\ngtkwave::setZoomRangeTimes {start} {end}\ngtkwave::setMarker {start}\n')
    figs.append(dict(id=id,title=title,start=start,end=end,rows=rows,boxes=boxes,code=code,read=read_text,check=check))
def r(n,c,rad='hex'):return[n,c,rad]
S='tb_scope_uart.dut.u_soc.'
add('13_memory','CPU取指与数据RAM写入',Path(r'D:\scope_uart_20261208\checks\io_memory.vcd'),200000,2000000,
 [r('tb_scope_uart.clk','reset'),r(S+'cpu_rst','reset'),r(S+'irom_en','bus'),r(S+'irom_addr','bus'),r(S+'irom_data','bus'),r(S+'perip_wen','bus'),r(S+'perip_addr','bus'),r(S+'perip_wdata','bus'),r(S+'bus_hit_dram','bus'),r(S+'bus_we_dram','bus')],
 [[230000,680000,2,4,'A'],[550000,1450000,5,9,'B']],
 ['sw/crt0.S:_start,clear .bss loop','board/board_top.sv:irom_inst,g_dram_single.dram_inst','board/soc_bus.sv'],
 'A：同步指令RAM按irom_en和地址提供指令；B：启动汇编清零.bss，数据侧store命中RAM并产生bus_we_dram。',
 '取指与数据侧是两组独立接口；bus_hit_dram与bus_hit_mmio不能同时命中，写使能必须与片选一致。本图只证明所示访问，非完整存储器压力测试。')
B='tb_io_blocks.'
sig,ch,_=read(Path(r'D:\scope_uart_20261208\checks\io_blocks.vcd'))
win=next(t for t,v,_ in ch[sig[B+'win_cnt']['id']] if v=='1')
add('14_meas','补充仿真：第1024个样本锁存统计',Path(r'D:\scope_uart_20261208\checks\io_blocks.vcd'),win-240000,win+120000,
 [r(B+'clk','reset'),r(B+'sample','adc'),r(B+'sample_stb','adc'),r(B+'u_meas.cnt','adc','dec'),r(B+'u_meas.acc','adc'),r(B+'min_v','adc'),r(B+'max_v','adc'),r(B+'mean_v','adc'),r(B+'vpp','adc'),r(B+'win_cnt','adc','dec')],
 [[win-40000,win+40000,2,9,'A']],
 ['board/meas_unit.sv:if(cnt == WIN[...] - 1)','tb_io_blocks.sv:1024-sample stimulus and assertion'],
 '计数到1023后接收第1024点，结果寄存器一次性更新，win_cnt加1，窗口内部计数和累加器清零。',
 'min=0x4000、max=0xc000、mean=0x8000、vpp=0x8000、win_cnt=1。此图是直接模块刺激，样本节拍被加快；当前C单帧800点并未填满这个硬件窗口。')
add('15_text','补充仿真：文本异步FIFO跨域写入',Path(r'D:\scope_uart_20261208\checks\io_blocks.vcd'),200000,800000,
 [r(B+'clk','reset'),r(B+'pix_clk','reset'),r(B+'text_we','display'),r(B+'text_addr','display','dec'),r(B+'text_data','display','dec'),r(B+'u_display.fifo_wfull','display'),r(B+'u_display.fifo_rempty','display'),r(B+'u_display.text_pop','display'),r(B+'u_display.fifo_rdata','display'),r(B+'text_cell0','display','dec')],
 [[260000,520000,2,9,'A']],
 ['board/scope_display.sv:u_text_fifo,text_pop,text_mem','tb_io_blocks.sv:text stimulus'],
 'CPU域text_we推入{地址,字形索引}，像素域同步后发现非空，text_pop出队并更新text_mem[0]。text_cell0是测试台对该单元的观察线。',
 'fifo_wfull=0时一次写入得到一次有效读取，text_cell0最终为1。这里只覆盖单字符非满场景；当前诊断C未写TEXT，不能据此声称软件文本命令已实现。')
(out/'figures.json').write_text(json.dumps(figs,ensure_ascii=False,indent=2),encoding='utf-8')
(out/'signal_index.json').write_text(json.dumps(index,indent=2),encoding='utf-8')
print('TOTAL_FIGURES',len(figs))
