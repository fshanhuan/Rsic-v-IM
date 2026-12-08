from pathlib import Path
import re,html,shutil
root=Path(__file__).parent
source=(root/'示波器IO设计与验证分析.md').read_text(encoding='utf-8')
def inline(t):
 t=html.escape(t)
 t=re.sub(r'`([^`]+)`',r'<code>\1</code>',t)
 t=re.sub(r'\*\*([^*]+)\*\*',r'<strong>\1</strong>',t)
 return t
lines=source.splitlines();parts=[];toc=[];i=0
while i<len(lines):
 line=lines[i]
 if not line.strip():i+=1;continue
 m=re.match(r'^(#{1,4}) (.*)',line)
 if m:
  level=len(m[1]);anchor=f's{len(toc)}';title=m[2];parts.append(f'<h{level} id="{anchor}">{inline(title)}</h{level}>')
  toc.append((level,anchor,title));i+=1;continue
 m=re.fullmatch(r'!\[(.*?)\]\((.*?)\)',line)
 if m:
  parts.append(f'<figure><a href="{html.escape(m[2],quote=True)}" target="_blank"><img src="{html.escape(m[2],quote=True)}" alt="{html.escape(m[1],quote=True)}"></a><figcaption>{inline(m[1])}（点击查看矢量原图）</figcaption></figure>');i+=1;continue
 if line.startswith('|'):
  rows=[]
  while i<len(lines) and lines[i].startswith('|'):
   row=[v.strip() for v in lines[i].strip('|').split('|')]
   if not all(re.fullmatch(r':?-+:?',x) for x in row):rows.append(row)
   i+=1
  parts.append('<div class="table"><table>')
  for j,row in enumerate(rows):
   tag='th' if j==0 else 'td';parts.append('<tr>'+''.join(f'<{tag}>{inline(c)}</{tag}>' for c in row)+'</tr>')
  parts.append('</table></div>');continue
 if line.startswith('- '):
  parts.append('<ul>')
  while i<len(lines) and lines[i].startswith('- '):parts.append('<li>'+inline(lines[i][2:])+'</li>');i+=1
  parts.append('</ul>');continue
 parts.append('<p>'+inline(line)+'</p>');i+=1
nav=''.join(f'<a href="#{a}">{inline(t)}</a>' for l,a,t in toc if l==2)
css='''body{font-family:"Microsoft YaHei","Segoe UI",sans-serif;color:#161616;background:#f5f5f5;margin:0;line-height:1.85}header{background:#fff;border-bottom:1px solid #ccc;padding:20px 5vw}main{max-width:1180px;margin:25px auto;background:white;padding:35px 48px}nav{display:flex;flex-wrap:wrap;gap:5px 20px;font-size:14px}nav a{color:#333}h1{font-size:29px}h2{font-size:24px;border-bottom:2px solid #333;padding-top:26px}h3{font-size:20px}p,li{font-size:16px}code{background:#eee;padding:2px 4px}figure{margin:25px 0;border:1px solid #bbb;padding:10px}figure img{width:100%;height:auto}figcaption{font-size:14px;text-align:center;color:#555}.table{overflow:auto}table{border-collapse:collapse;width:100%;font-size:14px;margin:18px 0}td,th{border:1px solid #aaa;padding:9px 12px;vertical-align:top;text-align:left}th{background:#eee}tr:nth-child(even){background:#fafafa}@media(max-width:800px){main{padding:18px}h1{font-size:24px}}@media print{body{background:white}header{display:none}main{padding:0;max-width:none}h2{break-after:avoid}tr,figure{break-inside:avoid}}'''
(root/'示波器IO设计与验证分析.html').write_text('<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>RISC-V示波器 I/O设计与验证分析</title><style>'+css+'</style><header><strong>当前硬件结构、I/O课件对照与测试计划</strong><nav>'+nav+'</nav></header><main>'+''.join(parts)+'</main></html>',encoding='utf-8')
shutil.copyfile(r'D:\scope_e_verify\io_review.vcd',root/'io_review.vcd')
shutil.copyfile(r'D:\scope_e_verify\io_review_capture.log',root/'io_review_capture.log')
print('HTML_AND_EVIDENCE_READY',len(toc),'headings')
