const fs=require('fs');
const path=require('path');
const sharp=require('C:/Program Files/WindowsApps/OpenAI.CodexPrimaryRuntime.v26-1205-1369-0_26.1205.1369.0_x64__3k8sg7r9htsxt/dependencies/node/node_modules/sharp');
(async()=>{
 for(const n of fs.readdirSync(__dirname).filter(n=>n.endsWith('.svg'))){
  await sharp(path.join(__dirname,n),{density:150}).png().toFile(path.join(__dirname,n.replace(/\.svg$/,'.png')));
  console.log(n);
 }
})();
