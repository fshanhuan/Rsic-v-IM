from pathlib import Path
from PIL import Image,ImageDraw,ImageFont
import json
root=Path(__file__).resolve().parent
if root.name=="scripts":root=root.parent
figs=json.loads((root/'figures.json').read_text(encoding='utf-8'))
dest=root/'images';dest.mkdir(exist_ok=True)
font=ImageFont.truetype('C:/Windows/Fonts/arialbd.ttf',17)
for fig in figs:
    image=Image.open(root/'screenshots'/f"{fig['id']}.jpg").convert('RGB')
    draw=ImageDraw.Draw(image)
    for t1,t2,r1,r2,label in fig['boxes']:
        t1=max(t1,fig['start']);t2=min(t2,fig['end'])
        x1=391+(t1-fig['start'])/(fig['end']-fig['start'])*1116
        x2=391+(t2-fig['start'])/(fig['end']-fig['start'])*1116
        y1=157+r1*24;y2=185+r2*24
        draw.rectangle((x1,y1,x2,y2),outline='#ff3030',width=4)
        draw.rectangle((max(393,x1-23),y1,max(393,x1-23)+20,y1+22),fill='#dc2020')
        draw.text((max(393,x1-23)+3,y1+1),label,font=font,fill='white')
    # Crop only unused GTKWave space and surrounding windows; leave signal names,
    # value column and genuine GTKWave time axis intact. Do not redraw traces.
    bottom=190+24*(len(fig['rows'])-1)+13
    image=image.crop((28,119,1510,bottom))
    image.save(dest/f"{fig['id']}.png")
thumbs=[]
for f in figs:
    im=Image.open(dest/f"{f['id']}.png");im.thumbnail((720,240))
    tile=Image.new('RGB',(750,280),'white');d=ImageDraw.Draw(tile)
    d.text((12,5),f['id'],font=font,fill='black');tile.paste(im,(12,32));thumbs.append(tile)
sheet=Image.new('RGB',(1500,280*((len(thumbs)+1)//2)),'#dddddd')
for i,im in enumerate(thumbs):sheet.paste(im,((i%2)*750,(i//2)*280))
sheet.save(root/'截图总览.png')
print('ANNOTATED',len(figs),'real GTKWave screenshots')
