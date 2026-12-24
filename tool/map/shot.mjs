import http from 'http';import fs from 'fs';import {chromium} from 'playwright-core';
const [,,pm,out,lon,lat,z,b,mode='day',w='390',h='420']=process.argv;
const A='../assets/map/';
let st=fs.readFileSync(A+`style_${mode}.json`,'utf8').replaceAll('"__NAME__"','["get","name"]').replaceAll('"__SHOP__"','["coalesce",["get","brand"],["get","name"],["match",["get","kind"],"fuel","加油站","supermarket","超市","便利商店"]]').replace('__PMTILES__','http://localhost:8199/m.pmtiles').replace('asset://flutter_assets/assets/map/','http://localhost:8199/a/');
const srv=http.createServer((q,r)=>{let u=decodeURIComponent(q.url.split('?')[0]);let f=u=='/m.pmtiles'?pm:u.startsWith('/a/')?A+u.slice(3):u.startsWith('/n/')?'node_modules/'+u.slice(3):null;
 if(u=='/'){r.setHeader('content-type','text/html');return r.end(`<html><head><meta charset=utf-8><link rel=stylesheet href=/n/maplibre-gl/dist/maplibre-gl.css><script src=/n/maplibre-gl/dist/maplibre-gl.js></script><script src=/n/pmtiles/dist/pmtiles.js></script></head><body style="margin:0"><div id=m style="width:${w}px;height:${h}px"></div><script>const p=new pmtiles.Protocol();maplibregl.addProtocol('pmtiles',p.tile);const m=new maplibregl.Map({container:'m',style:${st},center:[${lon},${lat}],zoom:${z},bearing:${b},attributionControl:false,localIdeographFontFamily:'sans-serif',fadeDuration:0});m.on('error',e=>console.log('ERR',e.error&&e.error.message));m.once('idle',()=>window.done=1)</script></body></html>`)}
 if(!f||!fs.existsSync(f)){r.statusCode=404;return r.end()}
 const s=fs.statSync(f).size,rg=q.headers.range;if(rg){let [a,e]=rg.slice(6).split('-').map(Number);e=Math.min(e,s-1);const b=Buffer.alloc(e-a+1);const fd=fs.openSync(f);fs.readSync(fd,b,0,b.length,a);fs.closeSync(fd);r.writeHead(206,{'content-range':`bytes ${a}-${e}/${s}`,'content-length':b.length});return r.end(b)}
 r.end(fs.readFileSync(f))}).listen(8199);
const br=await chromium.launch({executablePath:'/usr/bin/google-chrome',args:['--no-sandbox','--use-gl=angle','--use-angle=swiftshader','--enable-unsafe-swiftshader']});
const pg=await br.newPage({viewport:{width:+w,height:+h},deviceScaleFactor:2});pg.on('console',m=>console.log(m.text().slice(0,300)));
await pg.goto('http://localhost:8199/');await pg.waitForFunction('window.done',null,{timeout:60000}).catch(e=>console.log('timeout'));await pg.screenshot({path:out});await br.close();srv.close();process.exit(0)
