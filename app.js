"use strict";
const q = (selector) => document.querySelector(selector);
const svgNS = 'http://www.w3.org/2000/svg';
function svg(tag, attrs = {}) {
  const e = document.createElementNS(svgNS, tag);
  for (const [k,v] of Object.entries(attrs)) e.setAttribute(k, v);
  return e;
}
const finite = v => typeof v === 'number' && Number.isFinite(v);
const percent = v => finite(v) ? Math.round(v) + '%' : '—';
const degrees = v => finite(v) ? v.toFixed(1) + ' °C' : '—';
function bytes(n, places = 1) {
  if (!finite(n) || n < 0) return '—';
  if (!n) return '0 B';
  const units = ['B','KB','MB','GB','TB','PB'];
  const i = Math.max(0, Math.min(units.length - 1, Math.floor(Math.log(n) / Math.log(1000))));
  return Number((n / 1000 ** i).toFixed(i ? places : 0)) + ' ' + units[i];
}
const pair = (a,b) => [a,b].every(finite) ? bytes(a) + ' of ' + bytes(b) : 'Unavailable';
function uptime(seconds) {
  if (!finite(seconds)) return '—';
  const m = Math.floor(seconds/60), days = Math.floor(m/1440), hours = Math.floor(m/60)%24;
  return days ? days+'d '+hours+'h' : hours ? hours+'h '+m%60+'m' : m+' min';
}
const rate = v => finite(v) ? bytes(v) + '/s' : '—';
const fmtFan = v => finite(v) ? Math.round(v).toLocaleString() + ' RPM' :
  Array.isArray(v) && v.some(finite) ? v.filter(finite).map(x=>Math.round(x).toLocaleString()).join(' / ') + ' RPM' : '—';
const stats = [
  ['CPU load','◴','#a5baff',m=>percent(m.cpu),m=>finite(m.cpu)?'All cores combined':'Unavailable',m=>m.cpu,100],
  ['GPU load','✳','#bbabff',m=>percent(m.gpu),m=>finite(m.gpu)?'GPU activity':'Unavailable',m=>m.gpu,100],
  ['Memory','▤','#84ddf0',m=>[m.memory_used,m.memory_total].every(finite)&&m.memory_total>0?percent(m.memory_used/m.memory_total*100):'—',m=>pair(m.memory_used,m.memory_total)+(finite(m.swap_used)?' · '+bytes(m.swap_used)+' swap':''),m=>m.memory_total>0?m.memory_used/m.memory_total*100:null,100],
  ['Disk used','◉','#ebb4ff',m=>bytes(m.disk_used),m=>finite(m.disk_total)?'of '+bytes(m.disk_total)+' total':'Capacity unavailable'],
  ['Battery','▰','#82e7b9',m=>percent(m.battery),m=>[m.battery_state, finite(m.battery_temp)?degrees(m.battery_temp):null, finite(m.battery_cycles)?m.battery_cycles+' cycles':null].filter(Boolean).join(' · ')||'Unavailable'],
  ['Chip temperature','♨','#ffac8c',m=>degrees(m.soc_temp),m=>m.thermal?'Thermal state: '+m.thermal:'Thermal state unavailable',m=>m.soc_temp,110],
  ['Fans','✣','#91c9ff',m=>fmtFan(m.fan_rpm),m=>fmtFan(m.fan_rpm)==='—'?'Sensor unavailable':'Fan speed',m=>Array.isArray(m.fan_rpm)?Math.max(...m.fan_rpm.filter(finite)):m.fan_rpm,7000],
  ['Uptime','◷','#adc3f9',m=>uptime(m.uptime),m=>finite(m.uptime)?'Since last boot':'Unavailable'],
  ['Download','↓','#91e4bf',m=>rate(m.rx),m=>m.network_interface||'Network rate',m=>m.rx],
  ['Upload','↑','#f8c492',m=>rate(m.tx),m=>m.network_interface||'Network rate',m=>m.tx],
  ['Disk read','↧','#b4bbf7',m=>rate(m.disk_read),m=>finite(m.disk_read)?'Storage throughput':'Unavailable',m=>m.disk_read],
  ['Disk write','↥','#e1b4f7',m=>rate(m.disk_write),m=>finite(m.disk_write)?'Storage throughput':'Unavailable',m=>m.disk_write],
];
const renderers = stats.map(([label, icon, color, value, detail, series, limit])=>{
  const card=document.createElement('article');
  card.className='metric-card';
  card.style.setProperty('--metric',color);
  card.innerHTML='<div class="metric-label"><span></span><i class="metric-icon" aria-hidden="true"></i></div><div class="metric-value">—</div><div class="metric-detail">Waiting for sample</div>';
  card.querySelector('.metric-label span').textContent=label;
  card.querySelector('.metric-icon').textContent=icon;
  const val=card.querySelector('.metric-value'), desc=card.querySelector('.metric-detail');
  const graph=svg('svg',{class:'spark',viewBox:'0 0 180 72',preserveAspectRatio:'none','aria-hidden':'true'});
  const area=svg('path',{fill:color,'fill-opacity':'.12'});
  const line=svg('path',{fill:'none',stroke:color,'stroke-width':'1.4','vector-effect':'non-scaling-stroke'});
  graph.append(area,line); if(series)card.append(graph);
  q('#metrics').append(card);
  const values=[];
  return m=>{
    const v=value(m);
    val.textContent=v;
    val.classList.toggle('compact',v.length>8);
    desc.textContent=detail(m);
    if (!series) return;
    const point=series(m);
    if(!finite(point)) return;
    values.push(point);
    if(values.length>32)values.shift();
    const max=limit||Math.max(5000,...values);
    if(values.length<2)return;
    const points=values.map((p,i)=>[i/(values.length-1)*180, 62-Math.min(1,Math.max(0,p/max))*51]);
    const d='M'+points.map(([x,y])=>x.toFixed(1)+' '+y.toFixed(1)).join('L');
    line.setAttribute('d',d);
    area.setAttribute('d',d+'L180 72L0 72Z');
  };
});
async function fetchWithTimeout(path, ms = 7500, options = {}) {
  const controller = new AbortController();
  const id = setTimeout(()=>controller.abort(),ms);
  try { return await fetch(path,{...options,cache:'no-store',signal:controller.signal}); }
  finally {clearTimeout(id);}
}
const sampleTime = new Intl.DateTimeFormat(undefined,{hour:'numeric',minute:'2-digit',second:'2-digit'});
async function live() {
  const badge=q('#connection'), note=q('#sample-note');
  try {
    const res=await fetchWithTimeout('/api/metrics');
    if(!res.ok)throw Error('Metrics unavailable');
    const m=await res.json();
    q('#hardware').textContent=[m.chip,m.model,m.os].filter(Boolean).join(' · ')||'Live macOS telemetry';
    renderers.forEach(render=>render(m));
    badge.dataset.state='live';
    badge.lastElementChild.textContent='Live';
    note.textContent='Updated '+sampleTime.format(new Date())+' · Refreshes every few seconds';
  }catch{
    badge.dataset.state='error';
    badge.lastElementChild.textContent='Offline';
    note.textContent='Can’t reach the local monitor. Values shown are from the last successful update.';
  }finally{setTimeout(live,2200);}
}

const palette=['#8cafff','#a296f3','#6adbb9','#72cceb','#ffc78d','#f798bd','#c7d986','#d39cf0','#84a4cd','#ff9d87','#a5deee'];
const disk=q('#disk-chart'), legend=q('#legend'), crumbs=q('#crumbs'), status=q('#storage-status');
const cx=320, cy=193, major=229, ratio=.63, minor=major*ratio, hole=.51, thick=37;
const TAU=Math.PI*2;
let currentPath='', requestId=0, storageLoaded=false;
function pt(t,r=1,z=0){return [cx+major*r*Math.cos(t),cy+minor*r*Math.sin(t)+z];}
function arc(a,b,r=1,z=0){
  const n=Math.max(2,Math.ceil(Math.abs(b-a)/.055));
  return Array.from({length:n+1},(_,i)=>pt(a+(b-a)*i/n,r,z));
}
function path(points){return 'M'+points.map(p=>p.map(x=>x.toFixed(2)).join(' ')).join('L')+'Z';}
function shade(hex,k) {
  return '#'+[1,3,5].map(i=>Math.max(0,Math.min(255,Math.round(parseInt(hex.slice(i,i+2),16)*k))).toString(16).padStart(2,'0')).join('');
}
function visibleParts(a,b,back) {
  const list=[];
  for(let k=-2;k<=2;k++){
    const l=Math.max(a,k*TAU+(back?Math.PI:0)), r=Math.min(b,k*TAU+(back?TAU:Math.PI));
    if(r>l+1e-5)list.push([l,r]);
  }
  return list;
}
function setActive(i){
  disk.querySelectorAll('.slice').forEach(e=>e.classList.toggle('active',e.dataset.i===String(i)));
  legend.querySelectorAll('.legend-row').forEach(e=>e.classList.toggle('active',e.dataset.i===String(i)));
}
function renderChart(entries,total) {
  disk.replaceChildren();
  const sum=entries.reduce((s,e)=>s+(e.bytes>0?e.bytes:0),0);
  q('#chart-empty').hidden=!!sum;
  if(!sum)return;
  const defs=svg('defs');
  const shadow=svg('radialGradient',{id:'chart-shadow'});
  shadow.append(svg('stop',{offset:'0%','stop-color':'#05070d','stop-opacity':'.73'}),svg('stop',{offset:'100%','stop-color':'#05070d','stop-opacity':'0'}));
  defs.append(shadow);
  disk.append(defs,svg('ellipse',{cx,cy:cy+minor+24,rx:260,ry:58,fill:'url(#chart-shadow)'}));
  let start=-Math.PI*.61;
  const slices=[];
  entries.forEach((e,i)=>{
    const angle=e.bytes/sum*TAU;
    if(!(angle>0))return;
    const end=start+angle, gap=Math.min(.012,angle*.18);
    slices.push({a:start+gap,b:end-gap,e,i});
    start=end;
  });
  const color=i=>palette[i%palette.length];
  const walls=[];
  const onClick=(el,e,i)=>{
    if(e.kind==='folder')el.addEventListener('click',()=>loadStorage(e.path));
    el.addEventListener('pointerenter',()=>setActive(i));
    el.addEventListener('pointerleave',()=>setActive(-1));
  };
  slices.forEach(({a,b,e,i})=>{
    for(const [back,r] of [[true,hole],[false,1]]) {
      for(const [l,u] of visibleParts(a,b,back)){
        const d=path([...arc(l,u,r,0),...arc(u,l,r,thick)]);
        walls.push({y:pt((l+u)/2,r)[1],d,fill:shade(color(i),back?.54:.64),e,i});
      }
    }
    for(const t of [a,b]){
      const d=path([pt(t,hole),pt(t,1),pt(t,1,thick),pt(t,hole,thick)]);
      walls.push({y:pt(t,.76)[1],d,fill:shade(color(i),.55),e,i});
    }
  });
  walls.sort((a,b)=>a.y-b.y).forEach(({d,fill,e,i})=>{
    const p=svg('path',{d,fill,class:'slice','data-i':i,'aria-hidden':'true'});
    onClick(p,e,i); disk.append(p);
  });
  slices.forEach(({a,b,e,i})=>{
    const id='fill-'+i, grad=svg('linearGradient',{id,x1:'10%',y1:'4%',x2:'90%',y2:'100%'});
    grad.append(svg('stop',{offset:'0%','stop-color':shade(color(i),1.13)}),svg('stop',{offset:'100%','stop-color':shade(color(i),.85)}));
    defs.append(grad);
    const label=e.name+': '+bytes(e.bytes)+(e.kind==='folder'?', open folder':'');
    const p=svg('path',{d:path([...arc(a,b),...arc(b,a,hole)]), fill:'url(#'+id+')',stroke:'#e2ecff','stroke-opacity':'.24','stroke-width':'.8',class:'slice','data-i':i,'aria-label':label});
    const title=svg('title');title.textContent=label;p.append(title);
    onClick(p,e,i);
    if(e.kind==='folder'){
      p.setAttribute('role','button');
      p.setAttribute('tabindex','0');
      p.addEventListener('focus',()=>setActive(i));
      p.addEventListener('blur',()=>setActive(-1));
      p.addEventListener('keydown',evt=>{if(evt.key==='Enter'||evt.key===' '){evt.preventDefault();loadStorage(e.path);}});
    }
    disk.append(p);
  });
  const label=svg('text',{x:cx,y:cy+18,class:'disk-text'}); label.textContent=bytes(total);
  const caption=svg('text',{x:cx,y:cy+45,class:'disk-caption'});caption.textContent='SCANNED SIZE';
  disk.append(label,caption);
}
function formatBreadcrumbs(list){
  crumbs.replaceChildren();
  list.forEach((c,i)=>{
    const end=i===list.length-1;
    const el=document.createElement(end?'span':'button');
    if(i>0){const sep=document.createElement('span');sep.className='separator';sep.textContent='›';sep.setAttribute('aria-hidden','true');crumbs.append(sep);}
    el.textContent=c.name;
    if(end){el.className='current';el.setAttribute('aria-current','location');}
    else{el.type='button';el.addEventListener('click',()=>loadStorage(c.path));}
    crumbs.append(el);
  });
}
const trashDialog=q('#trash-dialog'), trashForm=q('#trash-form');
const trashCancel=q('#trash-cancel'), trashConfirm=q('#trash-confirm'), trashError=q('#trash-dialog-error');
let trashTarget=null, trashBusy=false;
function offerTrash(entry, trigger) {
  if(entry.can_trash!==true||typeof entry.path!=='string'||!entry.path||trashBusy)return;
  trashTarget={entry,trigger,parent:currentPath};
  q('#trash-item-name').textContent=entry.name;
  q('#trash-dialog-description').textContent=entry.kind==='folder'
    ?'This moves the entire folder and everything in it to your Mac’s Trash. It may contain app data, settings or saves. This does not empty the Trash.'
    :'This moves the file to your Mac’s Trash. This does not empty the Trash.';
  trashError.textContent='';
  trashDialog.showModal();
  trashCancel.focus();
}
trashDialog.addEventListener('cancel',e=>{if(trashBusy)e.preventDefault();});
trashDialog.addEventListener('close',()=>{
  if(trashTarget?.trigger.isConnected)trashTarget.trigger.focus();
  trashTarget=null;
});
trashForm.addEventListener('submit',async e=>{
  e.preventDefault();
  if(trashBusy)return;
  if(e.submitter!==trashConfirm){trashDialog.close();return;}
  if(!trashTarget)return;
  const {entry,parent}=trashTarget;
  trashBusy=true;
  trashCancel.disabled=true;
  trashConfirm.disabled=true;
  trashConfirm.textContent='Moving…';
  trashError.textContent='';
  q('#trash-status').textContent='';
  try {
    const res=await fetchWithTimeout('/api/trash',30000,{
      method:'POST',headers:{'Content-Type':'application/json'},
      body:JSON.stringify({path:entry.path,trash_id:entry.trash_id})
    });
    let payload;
    try{payload=await res.json();}catch{payload={};}
    if(!res.ok)throw Error(typeof payload.error==='string'?payload.error:'The item could not be moved to Trash.');
    trashDialog.close();
    q('#trash-status').textContent='Moved “'+entry.name+'” to Trash.';
    if(parent===currentPath) loadStorage(parent,true);
  }catch(error){
    trashError.textContent=error.name==='AbortError'||error instanceof TypeError
      ?'The result could not be verified. Cancel and rescan before trying again.'
      :(error.message||'The item could not be moved to Trash.');
  }finally{
    trashBusy=false;
    trashCancel.disabled=false;
    trashConfirm.disabled=false;
    trashConfirm.textContent='Move to Trash';
    if(trashDialog.open)trashCancel.focus();
  }
});
function trashButton(entry){
  const button=document.createElement('button');
  button.type='button';button.className='trash-button';
  button.title='Move to Trash';
  button.setAttribute('aria-label','Move '+entry.name+' to Trash');
  const icon=svg('svg',{viewBox:'0 0 24 24',width:'16',height:'16','aria-hidden':'true'});
  icon.append(svg('path',{d:'M4 7h16m-14 0 1 13h10l1-13M9 7V4h6v3m-5 3v7m4-7v7',stroke:'currentColor','stroke-width':'1.65','stroke-linecap':'round','stroke-linejoin':'round',fill:'none'}));
  button.append(icon);
  button.addEventListener('click',()=>offerTrash(entry,button));
  return button;
}
function renderStorage(data){
  const entries = Array.isArray(data.entries) ? data.entries : [];
  const total = finite(data.total) ? data.total : entries.reduce((a,e)=>a+(Number(e.bytes)||0),0);
  q('#storage-total').textContent=data.scanning?'Measuring…':bytes(total);
  formatBreadcrumbs(data.crumbs?.length?data.crumbs:[{name:'Macintosh HD · Data',path:''}]);
  legend.replaceChildren();
  entries.forEach((e,i)=>{
    const li=document.createElement('li'), el=document.createElement(e.kind==='folder'?'button':'div');
    el.className='legend-row';el.dataset.i=i;
    const pct=total>0&&finite(e.bytes)?e.bytes/total*100:0;
    el.title=e.name+' · '+bytes(e.bytes)+' · '+(pct>0&&pct<.1?'<0.1':pct.toFixed(1))+'%';
    const sw=document.createElement('span');sw.className='swatch';sw.style.background=palette[i%palette.length];
    const name=document.createElement('span');name.className='legend-name';name.textContent=e.name;
    const size=document.createElement('span');size.className='legend-size';size.textContent=bytes(e.bytes);
    const arr=document.createElement('span');arr.className='legend-arrow';arr.setAttribute('aria-hidden','true');arr.textContent=e.kind==='folder'?'›':'';
    if(e.kind==='folder'){el.type='button';el.addEventListener('click',()=>loadStorage(e.path));}
    el.addEventListener('pointerenter',()=>setActive(i));
    el.addEventListener('pointerleave',()=>setActive(-1));
    el.addEventListener('focus',()=>setActive(i));el.addEventListener('blur',()=>setActive(-1));
    el.append(sw,name,size,arr);li.append(el);
    if(e.can_trash===true){li.className='with-trash';li.append(trashButton(e));}
    else if(['Users/Shared/Battle.net','Users/Shared/Library/Application Support/BlueStacks'].includes(e.path)){
      const finder=document.createElement('button');
      finder.type='button';finder.className='quiet-button';
      finder.textContent='Copy Finder path';
      finder.title='Administrator-owned. Move this item to Trash in Finder.';
      finder.addEventListener('click',async()=>{
        const path='/'+e.path;
        try{
          await navigator.clipboard.writeText(path);
          q('#trash-status').textContent='Path copied. In Finder press ⇧⌘G, paste, and press Return. You decide whether to move it to Trash.';
        }catch{
          q('#trash-status').textContent='In Finder press ⇧⌘G and paste this path: '+path;
        }
      });
      li.className='with-trash';li.append(finder);
    }
    legend.append(li);
  });
  renderChart(entries,total);
  q('#chart-empty').hidden=entries.some(e=>e.bytes>0);
  status.textContent=[!entries.length?'No readable items in this folder.':null,data.incomplete?'Some entries could not be scanned; shown sizes may be incomplete.':null, data.scanned_at?'Last scan: '+new Date(data.scanned_at*1000).toLocaleString()+'.':null].filter(Boolean).join(' ');
}
async function loadStorage(path='', refresh=false){
  const rid=++requestId;
  currentPath=path||'';
  storageLoaded=true;
  const params=new URLSearchParams();
  if(currentPath)params.set('path',currentPath);
  status.removeAttribute('data-error');
  status.textContent='Scanning '+(currentPath.split('/').filter(Boolean).pop()||'the Data volume')+'… You can switch tabs while this runs.';
  if(!crumbs.children.length) formatBreadcrumbs([{name:'Macintosh HD · Data',path:''}]);
  for(let first=true;rid===requestId;first=false){
    try{
      if(first)params.set('preview','1');else params.delete('preview');
      if(first&&refresh)params.set('refresh','1');
      else params.delete('refresh');
      const res=await fetchWithTimeout('/api/storage?'+params,12000);
      const data=await res.json();
      if(rid!==requestId)return;
      if(res.status===202||data.scanning){
        if(first&&Array.isArray(data.entries)&&(!refresh||!legend.children.length))renderStorage(data);
        status.textContent='Measuring folder sizes… You can open a folder now.';
        await new Promise(r=>setTimeout(r,1100));continue;
      }
      if(!res.ok)throw Error(typeof data.error==='string'?data.error:'Storage scan unavailable');
      currentPath=data.path??currentPath;
      renderStorage(data);
    }catch(error){
      if(rid!==requestId)return;
      status.setAttribute('data-error','');
      status.textContent=(error.name==='AbortError'?'Storage request timed out.':(error.message||'Storage scan unavailable')+'.')+' Use Rescan to retry.';
    }
    break;
  }
}
function route(){
  const view=location.hash==='#storage'?'storage':'overview';
  for(const name of ['overview','storage']){
    q('#'+name).hidden=name!==view;
    const tab=q('#nav-'+name);
    if(name===view)tab.setAttribute('aria-current','page');
    else tab.removeAttribute('aria-current');
  }
  if(view==='storage'&&!storageLoaded)loadStorage();
}
q('#refresh').addEventListener('click',()=>loadStorage(currentPath,true));
window.addEventListener('hashchange',route);
route();
live();
