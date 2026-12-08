from pathlib import Path
import json
source=Path(r'D:\scope_uart_20261208\checks\io_datapath.vcd')
out=Path(__file__).resolve().parent
if out.name=="scripts":out=out.parent
stack=[];signals={};events={};now=0
keep={'capture_requested','expected_count','rst_n','cpu_rst','con_rx_valid','con_rx_data','rx_pop','adc_en','den','adc_last','adc_stb','sample_valid','do_rd','do_wr','adc_level','adc_cnt','col_wr','col_col','disp_commit','commit_tgl','commit_s1','commit_s2','commit_s3','commit_pend','bank_r','bank_r_s1','bank_r_s2','frame_tick','trig_fired','trig_count','hs','vs','de','led_reg'}
for line in source.open():
 p=line.split()
 if not p:continue
 if p[0]=='$scope':stack.append(p[2])
 elif p[0]=='$upscope':stack.pop()
 elif p[0]=='$var':
  name='.'.join(stack+[p[4]]);signals[name]={'id':p[3],'width':int(p[2]),'range':p[5] if p[5]!='$end' else ''}
  if p[4] in keep:events[p[3]]=[]
 elif line.startswith('#'):now=int(line[1:])
 elif line[0] in '01xz':
  ident=line[1:].strip()
  if ident in events:events[ident].append((now,line[0]))
 elif line[0]=='b' and len(p)==2:
  if p[1] in events:events[p[1]].append((now,p[0][1:]))
byname={n:events[s['id']] for n,s in signals.items() if s['id'] in events}
(out/'signal_index.json').write_text(json.dumps(signals,indent=2),encoding='utf-8')
(out/'events.json').write_text(json.dumps(byname),encoding='utf-8')
for n,ev in byname.items():
 if n.split('.')[-1] in ['capture_requested','disp_commit','bank_r','con_rx_valid','con_rx_data','trig_count','adc_en','cpu_rst','led_reg']:
  print(n,[(t/1e6,v) for t,v in ev[:12]])
print('SIM_TIME_MS',now/1e9,'BYTES',source.stat().st_size)
