'use strict';
const $=s=>document.querySelector(s), csrf=$('meta[name=csrf]').content, dlg=$('#dlg');
const esc=s=>String(s??'').replace(/[&<>"']/g,m=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[m]));
const eur=c=>(c/100).toLocaleString('de-DE',{style:'currency',currency:'EUR'});
const de=d=>d.split('-').reverse().join('.');
const dec=c=>(c/100).toFixed(2).replace('.',',');
const cents=v=>{let s=String(v).replace(/[€\s]/g,'');if(s.includes(','))s=s.replace(/\./g,'').replace(',','.');const n=Number(s);return s!==''&&isFinite(n)?Math.round(n*100):NaN};
const monthName=(m,short)=>new Date(m+'-15').toLocaleDateString('de-DE',short?{month:'short'}:{month:'long',year:'numeric'});
let D=null,view='start',month='',filter={},receipts=[],timer=null;
const DESIGN={'':'Automatisch',light:'Hell',dark:'Dunkel'};
let design='';try{design=localStorage.getItem('design')||'';localStorage.removeItem('theme')}catch{}
if(!DESIGN[design])design='';document.documentElement.className=design;

async function api(a,body,params){
  const url='?'+new URLSearchParams({a,...params});
  const opt=body===undefined?{}:{method:'POST',headers:{'X-CSRF':csrf},body:body instanceof FormData?body:JSON.stringify(body)};
  const r=await fetch(url,opt);let j={};try{j=await r.json()}catch(e){j={error:'Serverfehler ('+r.status+')'}}
  if(r.status===401&&a!=='login'){login();throw new Error(j.error)}
  if(!r.ok)throw new Error(j.error||'Fehler');
  return j;
}
const guard=f=>async(...x)=>{try{await f(...x)}catch(e){alert(e.message)}};
function login(){dlg.close?.();$('#root').innerHTML=`<form class="login card" id="login"><h1>Haushaltsbuch</h1><p class="mut">Bitte anmelden</p><label>Name<input name="name" required autocomplete="username"></label><label>Passwort<input name="pass" type="password" required autocomplete="current-password"></label><p class="err" id="lerr"></p><button class="btn p">Anmelden</button></form>`;
  $('#login').onsubmit=async e=>{e.preventDefault();try{await api('login',Object.fromEntries(new FormData(e.target)));location.reload()}catch(x){$('#lerr').textContent=x.message}}}

async function load(shown){const d=await api('data',undefined,month?{month}:{});const rec=view==='scan'?await api('receipts'):receipts;
  const state=JSON.stringify([d,rec]);D=d;month=D.month;receipts=rec;
  if(shown===undefined||state!==shown)render()}
function show(v){const shown=JSON.stringify([D,receipts]);view=v;if(v!=='list')filter={};render();scrollTo(0,0);return load(shown)}
const cat=id=>D.categories.find(c=>c.id==id)||D.categories[0];
const mainCat=id=>{const c=cat(id);return c.parent?cat(c.parent):c};
const user=id=>D.users.find(u=>u.id==id)||{name:'?',avatar:''};
const sum=a=>a.reduce((s,e)=>s+e.total,0);
/* Betrag je Hauptkategorie: Positionen einzeln, Rest zählt zur Kategorie des Einkaufs */
function cats(){const m=new Map(),add=(id,v)=>{const k=mainCat(id);m.set(k,(m.get(k)||0)+v)};
  for(const e of D.expenses){let rest=e.total;for(const i of e.items){add(i.category_id,i.price);rest-=i.price}if(rest)add(e.category_id,rest)}
  return [...m].filter(x=>x[1]>0).sort((a,b)=>b[1]-a[1])}
function ring(){const c=cats(),t=c.reduce((s,x)=>s+x[1],0);let a=0;if(!t)return 'var(--line)';return 'conic-gradient('+c.map(([k,v])=>{const s=a;a+=v/t*100;return `${k.color} ${s}% ${a}%`}).join(',')+')'}
function legend(){const c=cats(),max=Math.max(1,...c.map(x=>x[1]));return '<div class="legend">'+(c.map(([k,v])=>`<button class="row" data-cat="${k.id}"><span><i class="dot" style="background:${esc(k.color)}"></i>${esc(k.icon)} ${esc(k.name)}</span><b>${eur(v)}</b><i class="mbar" style="width:${v/max*100}%;margin-right:${100-v/max*100}%;background:${esc(k.color)}"></i></button>`).join('')||'<p class="mut">Noch keine Ausgaben in diesem Monat.</p>')+'</div>'}
function bars(n){const a=Object.entries(D.history).slice(-n),max=Math.max(1,...a.map(x=>x[1]));return '<div class="bars">'+a.map(([m,v])=>`<button class="${m===month?'on':''}" data-month="${m}" title="${monthName(m)}: ${eur(v)}"><i style="height:${Math.max(2,v/max*180)}px"></i>${monthName(m,true)}</button>`).join('')+'</div>'}
let curveDays=[];
function curve(){const days=new Date(+month.slice(0,4),+month.slice(5),0).getDate(),last=month===D.today.slice(0,7)?+D.today.slice(8):days,t=sum(D.expenses);
  const mm=month.slice(5),x=d=>(d-1)/(days-1)*580+10;let run=0;curveDays=[];
  for(let d=1;d<=days;d++){const v=sum(D.expenses.filter(e=>+e.date.slice(8)===d));run+=v;curveDays.push({x:x(d),y:165-(t?run/t:0)*145,v,run,label:d+'.'+mm+'.'})}
  const show=curveDays.slice(0,Math.max(last,...D.expenses.map(e=>+e.date.slice(8)))),end=show[show.length-1];
  const l=show.map((p,i)=>(i?'L':'M')+p.x+' '+p.y).join(''),spent=show.filter(p=>p.v),sel=spent[spent.length-1];
  return `<p class="mut">So viel war bis zu welchem Tag ausgegeben. Tippe auf die Linie.</p>
  <svg class="curve" viewBox="0 0 600 175" role="img" aria-label="Verlauf der Ausgaben, Stand ${eur(t)}"><path d="${l}L${end.x} 170L10 170Z" fill="var(--soft)" opacity=".55"/><path d="${l}" fill="none" stroke="var(--acc)" stroke-width="4" stroke-linejoin="round"/>${spent.map(p=>`<circle cx="${p.x}" cy="${p.y}" r="6" fill="var(--acc)"/>`).join('')}<line id="cmark" x1="${sel?sel.x:10}" x2="${sel?sel.x:10}" y1="8" y2="170" stroke="var(--mut)" stroke-dasharray="5 5"/><line x1="0" y1="170" x2="600" y2="170" stroke="var(--line)"/></svg>
  <div class="axis"><span>1.${mm}.</span><span>${Math.ceil(days/2)}.${mm}.</span><span>${days}.${mm}.</span></div>
  <p class="cinfo" id="cinfo">${sel?dayText(sel):''}</p>`}
const dayText=p=>`<b>${p.label}</b> ${p.v?'+ '+eur(p.v):'nichts ausgegeben'} · zusammen <b>${eur(p.run)}</b>`;
function pick(ev){const s=ev.target.closest&&ev.target.closest('svg.curve');if(!s||!curveDays.length)return;const r=s.getBoundingClientRect(),px=(ev.clientX-r.left)/r.width*600;
  const p=curveDays.reduce((a,b)=>Math.abs(b.x-px)<Math.abs(a.x-px)?b:a);$('#cmark').setAttribute('x1',p.x);$('#cmark').setAttribute('x2',p.x);$('#cinfo').innerHTML=dayText(p)}
document.addEventListener('pointerdown',pick);document.addEventListener('pointermove',pick);
const expRows=a=>a.map(e=>`<button class="row" data-exp="${e.id}"><span><i class="dot" style="background:${esc(mainCat(e.category_id).color)}"></i>${esc(e.merchant)}${e.title?' · '+esc(e.title):''}<br><span class="mut">${de(e.date)} · ${esc(cat(e.category_id).name)} · ${esc(user(e.paid_by).avatar)} ${esc(user(e.paid_by).name)}</span></span><b>${eur(e.total)}</b></button>`).join('')||'<p class="mut">Nichts gefunden.</p>';

function start(){const t=sum(D.expenses),h=Object.values(D.history),prev=h[h.length-2],diff=t-prev;
  const who=D.users.map(u=>[u,sum(D.expenses.filter(e=>e.paid_by==u.id))]).filter(([u,v])=>u.active||v);
  return `<div class="hero"><div class="donut" style="background:${ring()}"><div class="hole"><span>Alle zusammen</span><b>${eur(t)}</b><span>bezahlt</span></div></div><div style="font-size:14px;text-align:center">${who.map(([u,v])=>`${esc(u.avatar)} ${esc(u.name)} ${eur(v)}`).join(' · ')}</div></div>
  <div class="tiles desk"><div class="card"><div class="mut">Im Monat bezahlt, alle zusammen</div><div class="big">${eur(t)}</div><div class="mut">${prev?eur(Math.abs(diff))+(diff<0?' weniger':' mehr')+' als im Vormonat':'Kein Vormonat zum Vergleich'}</div></div>${who.map(([u,v])=>`<div class="card"><div class="mut"><i class="dot" style="background:${esc(u.color)}"></i>${esc(u.avatar)} ${esc(u.name)} bezahlt</div><div class="big">${eur(v)}</div><div class="mut">${t?Math.round(v/t*100):0} % aller Ausgaben</div></div>`).join('')}</div>
  <div class="two"><section class="card"><h2 class="desk">Wofür</h2><div class="donutwrap"><div class="donut desk" style="background:${ring()}"><div class="hole"></div></div>${legend()}</div></section><section class="card"><h2>Letzte 6 Monate</h2>${bars(6)}</section></div>
  <div class="two">${t?`<section class="card"><h2>Schon bezahlt: ${eur(t)}</h2>${curve()}</section>`:''}<section class="card"><h2>Zuletzt erfasst</h2>${expRows(D.expenses.slice(0,5))}</section></div>`}
function list(){const opt=(v,t,s)=>`<option value="${v}" ${v==s?'selected':''}>${esc(t)}</option>`;
  return `<form class="card" id="search"><label>Suche (Laden, Artikel, Notiz)<input name="q" value="${esc(filter.q)}"></label><details class="filter" ${innerWidth>760||filter.cat||filter.user||filter.from||filter.to?'open':''}><summary>Filter</summary><div class="two"><label>Kategorie<select name="cat">${opt('','Alle',filter.cat)}${D.categories.map(c=>opt(c.id,(c.parent?'– ':'')+c.name,filter.cat)).join('')}</select></label><label>Bezahlt von<select name="user">${opt('','Alle',filter.user)}${D.users.map(u=>opt(u.id,u.name,filter.user)).join('')}</select></label><label>Von<input type="date" name="from" value="${esc(filter.from)}"></label><label>Bis<input type="date" name="to" value="${esc(filter.to)}"></label></div></details></form><div class="card" id="hits"></div>`}
let found=[],seq=0;
async function search(){const n=++seq,p=Object.fromEntries(Object.entries(filter).filter(x=>x[1]));const r=await api('search',undefined,p);if(n!==seq||!$('#hits'))return;found=r;$('#hits').innerHTML=`<h2>${r.length} Einträge · ${eur(sum(r))}</h2>`+expRows(r)}
const STATUS={queued:'wartet',processing:'wird gelesen …',ready:'bitte prüfen',error:'Fehler',saved:'gespeichert'};
function scans(){return `<div class="card drop" id="drop"><h2>Kassenzettel erkennen lassen</h2><p class="mut">Foto oder PDF hierher ziehen oder auswählen. Erkennung: ${D.settings.engine==='ollama'?'Vision-Modell (Ollama)':'Tesseract'}</p><div class="bar" style="justify-content:center"><label class="btn p" style="margin:0">Foto aufnehmen<input type="file" accept="image/*" capture="environment" hidden data-up></label><label class="btn" style="margin:0">Dateien wählen<input type="file" accept="image/jpeg,image/png,image/webp,application/pdf" multiple hidden data-up></label></div></div>
  <div class="card"><h2>Bons</h2>${receipts.map(r=>`<div class="row bon"><span><b>${esc(r.result?.merchant||'Bon '+r.id)}</b><br><span class="mut">${de(r.created.slice(0,10))} · ${STATUS[r.status]}${r.ki?` · KI rechnet seit ${r.ki.since} Min., ${r.ki.usual?`der letzte Bon brauchte etwa ${r.ki.usual} Min.`:'Schätzung gibt es ab dem zweiten Bon'}`:''}${r.error?' · '+esc(r.error):''}</span></span><span class="bar">${r.status==='ready'?`<button class="btn p" data-review="${r.id}">Prüfen</button>`:''}${r.status==='error'?`<button class="btn" data-retry="${r.id}">Nochmal</button><button class="btn" data-manual="${r.id}">Von Hand</button>`:''}<a class="btn" href="?a=receipt_file&id=${r.id}" target="_blank">Bild</a>${r.status!=='saved'?`<button class="btn d" data-rdel="${r.id}">Löschen</button>`:''}</span></div>`).join('')||'<p class="mut">Noch kein Bon hochgeladen.</p>'}</div>`}
function year(){return `<div class="tiles"><div class="card"><div class="mut">${month.slice(0,4)} bezahlt, alle zusammen</div><div class="big">${eur(D.year)}</div></div><div class="card"><div class="mut">Schnitt der letzten Monate mit Ausgaben</div><div class="big">${eur((a=>a.length?sum(a.map(v=>({total:v})))/a.length:0)(Object.values(D.history).filter(v=>v)))}</div></div></div>
  <div class="card"><h2>12 Monate</h2>${bars(12)}</div><div class="card"><h2>Top-Läden ${month.slice(0,4)}</h2>${D.merchants.map(m=>`<button class="row" data-shop="${esc(m.name)}"><span>${esc(m.name)} <span class="mut">${m.n}×</span></span><b>${eur(m.total)}</b></button>`).join('')||'<p class="mut">Noch nichts.</p>'}</div>
  <div class="bar"><a class="btn" href="?a=csv&period=${month}">CSV Monat</a><a class="btn" href="?a=csv&period=${month.slice(0,4)}">CSV Jahr</a><button class="btn" data-print>Drucken / PDF</button></div>`}
function more(){const catOpts=D.categories.map(c=>`<option value="${c.id}">${esc((c.parent?'– ':'')+c.name)}</option>`).join('');
  return `<div class="two"><section class="card"><h2>Wiederkehrende Ausgaben</h2>${D.recurring.map(r=>`<div class="row"><span>${esc(r.merchant)}<br><span class="mut">am ${r.day}. · ${esc(user(r.paid_by).name)}</span></span><span class="bar"><b>${eur(r.total)}</b><button class="btn d" data-recdel="${r.id}">Beenden</button></span></div>`).join('')}
  <form data-form="recurring_save"><label>Empfänger<input name="merchant" required placeholder="Miete"></label><label>Betrag in €<input name="total" required inputmode="decimal"></label><label>Tag im Monat<input name="day" type="number" min="1" max="31" value="1"></label><label>Kategorie<select name="category_id">${catOpts}</select></label><label>Bezahlt von<select name="paid_by">${D.users.filter(u=>u.active).map(u=>`<option value="${u.id}" ${u.id==D.me.id?'selected':''}>${esc(u.name)}</option>`).join('')}</select></label><button class="btn p">Anlegen</button></form></section>
  ${D.me.admin?`<section class="card"><h2>Kategorie anlegen</h2><form data-form="category_save"><label>Name<input name="name" required></label><label>Unterkategorie von<select name="parent"><option value="">– eigene Hauptkategorie –</option>${D.categories.filter(c=>!c.parent).map(c=>`<option value="${c.id}">${esc(c.name)}</option>`).join('')}</select></label><label>Symbol (Emoji)<input name="icon"></label><label>Farbe<input type="color" name="color" value="#0f6b52"></label><button class="btn p">Anlegen</button></form></section>`:''}
  ${D.me.admin?`<section class="card"><h2>Personen</h2>${D.users.filter(u=>!u.deleted).map(u=>`<button class="row" data-user="${u.id}"><span>${esc(u.avatar)} ${esc(u.name)}${u.active?'':' (deaktiviert)'}</span><b class="mut">ändern</b></button>`).join('')}<div class="actions"><button class="btn p" data-user="0">Person hinzufügen</button></div></section>
  <section class="card" id="ki"><h2>Bon-Erkennung</h2><p class="mut">Lädt …</p></section>`:''}
  <section class="card"><h2>Mein Konto</h2><form data-form="password"><label>Neues Passwort<input type="password" name="pass" minlength="8" required autocomplete="new-password"></label><button class="btn">Ändern</button></form>${pushBox()}<div class="actions"><button class="btn" data-theme>Design: ${DESIGN[design]}</button><button class="btn d" data-logout>Abmelden</button></div></section></div>`}

const gb=b=>(b/1e9).toLocaleString('de-DE',{maximumFractionDigits:1})+' GB';
let kiTimer=null;
async function ki(){clearTimeout(kiTimer);const box=$('#ki');if(!box)return;
  const k=await api('ki');if(!box.isConnected)return;
  const loading=k.pull&&!k.pull.done, installing=k.install==='running';
  const active=k.engine==='ollama'?k.model:'';
  const use=(m,label)=>active===m?'<b>aktiv</b>':`<button class="btn" data-kiuse="${esc(m)}">${label}</button>`;
  let h=`<h2>Bon-Erkennung</h2><p class="mut">Arbeitsspeicher ${k.ram} GB · frei auf der Platte ${gb(k.disk)}</p>
    <div class="row"><span>Tesseract<br><span class="mut">schnell, immer dabei</span></span>${use('','Verwenden')}</div>`;
  if(!k.running){
    h+=installing?'<p>KI wird installiert, das dauert ein paar Minuten …</p>'
      :`${k.install==='error'?'<p class="err">Installation fehlgeschlagen. Protokoll: /var/log/haushaltsbuch/ki.log</p>':''}<div class="actions"><button class="btn p" data-kiinstall>KI installieren</button></div><p class="mut">Lädt Ollama herunter (rund 1,5 GB Download).</p>`;
  }else{
    const have=k.models.map(m=>m.name), names=[...new Set([...Object.keys(k.known),...have])];
    for(const n of names){
      const m=k.models.find(x=>x.name===n), info=k.known[n];
      const sub=m?`geladen · ${gb(m.size)}`:`${info[0].toLocaleString('de-DE')} GB Download`;
      const warn=info&&k.ram<info[1]?` · braucht ${info[1]} GB RAM`:'';
      h+=`<div class="row"><span>${esc(n)}<br><span class="mut">${sub}${warn}</span></span><span class="bar">${m
        ?`${use(n,'Verwenden')}<button class="btn d" data-kidel="${esc(n)}">Löschen</button>`
        :`<button class="btn" data-kipull="${esc(n)}" ${loading?'disabled':''}>Laden</button>`}</span></div>`;
    }
    if(loading)h+=`<p>${esc(k.pull.model)}: ${k.pull.percent||0} % <span class="mut">${esc(k.pull.status||'')}</span></p><progress max="100" value="${k.pull.percent||0}" style="width:100%"></progress>`;
    else if(k.pull&&k.pull.error)h+=`<p class="err">${esc(k.pull.model)}: ${esc(k.pull.error)}</p>`;
    h+=`<form id="kiform" class="actions"><input name="model" placeholder="anderes Bild-Modell" aria-label="Modellname"><button class="btn" ${loading?'disabled':''}>Laden</button></form>`;
  }
  const typing=box.querySelector('#kiform input')?.value||'';
  box.innerHTML=h;const inp=box.querySelector('#kiform input');if(inp)inp.value=typing;
  if(loading||installing)kiTimer=setTimeout(()=>ki().catch(()=>{}),2000);
}
document.addEventListener('submit',guard(async ev=>{if(ev.target.id!=='kiform')return;ev.preventDefault();
  const model=ev.target.model.value.trim();if(!model)return;await api('ki_pull',{model});ev.target.reset();await ki()}));

// Benachrichtigung, wenn ein Bon fertig ist (nur über https; am iPhone nur vom Home-Bildschirm aus)
const canPush=isSecureContext&&'serviceWorker' in navigator&&'PushManager' in window&&'Notification' in window;
let pushSub=null;
const keyBytes=k=>Uint8Array.from(atob(k.replace(/-/g,'+').replace(/_/g,'/')),c=>c.charCodeAt(0));
function pushBox(){
  if(!canPush)return `<p class="mut">Benachrichtigung bei fertigem Bon: Seite über die https-Adresse öffnen. Am iPhone zuerst „Zum Home-Bildschirm“ hinzufügen und von dort starten.</p>`;
  return `<p class="mut">Meldung, wenn dein Bon fertig ist, auf diesem Gerät: <b>${pushSub?'an':'aus'}</b></p><div class="bar"><button type="button" class="btn" data-push>${pushSub?'Ausschalten':'Einschalten'}</button>${pushSub?'<button type="button" class="btn" data-pushtest>Test senden</button>':''}</div>`}
async function initPush(){if(!canPush)return;const reg=await navigator.serviceWorker.register('sw.js');
  const s=Notification.permission==='granted'?await reg.pushManager.getSubscription():null;
  if(s){await api('push_subscribe',{endpoint:s.endpoint});pushSub=s;if(view==='more')render()}}
async function togglePush(){
  if(pushSub){await api('push_unsubscribe',{endpoint:pushSub.endpoint});await pushSub.unsubscribe();pushSub=null}
  else{if(await Notification.requestPermission()!=='granted')throw new Error('Benachrichtigungen sind für diese Seite nicht erlaubt. Bitte in den Einstellungen des Geräts erlauben.');
    const reg=await navigator.serviceWorker.ready;
    const s=await reg.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:keyBytes(D.push_key)});
    await api('push_subscribe',{endpoint:s.endpoint});pushSub=s}
  render()}
// Aus der Meldung direkt zum neuesten eigenen Bon, der geprüft werden will
async function openReview(){if(dlg.open)return;await show('scan');
  const r=receipts.filter(x=>x.status==='ready'&&x.user_id==D.me.id).sort((a,b)=>b.id-a.id)[0];
  if(r)$(`[data-review="${r.id}"]`)?.click()}
if('serviceWorker' in navigator)navigator.serviceWorker.addEventListener('message',ev=>{if(ev.data==='bon'&&D)openReview().catch(e=>alert(e.message))});
const ICON={start:'M3 11l9-8 9 8M5 10v10h5v-6h4v6h5V10',list:'M8 6h12M8 12h12M8 18h12M3.5 6h.01M3.5 12h.01M3.5 18h.01',scan:'M6 3h12v18l-3-2-3 2-3-2-3 2zM9 8h6M9 12h6',year:'M5 20v-8M12 20V4M19 20v-11'};
const svg=d=>`<svg viewBox="0 0 24 24" aria-hidden="true"><path d="${d}"/></svg>`;
const V={start:['Übersicht','Start',start],list:['Ausgaben','Ausgaben',list],scan:['Kassenzettel','Bons',scans],year:['Jahr','Jahr',year],more:['Einstellungen','Mehr',more]};
function render(){const m=innerWidth<=760;
  $('#root').innerHTML=`<div class="app"><nav><b>Haushaltsbuch</b>${Object.keys(V).map((k,i)=>(i===2?'<button class="plus" data-add aria-label="Neue Ausgabe"><i>'+svg('M12 5v14M5 12h14')+'</i></button>':'')+`<button data-v="${k}" class="${k===view?'on':''} ${k==='more'&&m?'deskonly':''}">${ICON[k]?svg(ICON[k]):''}<span>${V[k][m?1:0]}${k==='scan'&&D.open?' ('+D.open+')':''}</span></button>`).join('')}</nav>
  <main><header><div class="bar"><button class="btn" data-step="-1" aria-label="Vormonat">‹</button><h1>${view==='start'?monthName(month):view==='year'?'Jahr '+month.slice(0,4):view==='list'?'Ausgaben':V[view][0]}</h1><button class="btn" data-step="1" aria-label="Folgemonat">›</button></div>
  <div class="bar">${m?'<button class="btn" data-v="more">⚙ Mehr</button>':''}<button class="btn desk" data-v="scan">Bon hochladen</button><button class="btn p desk" data-add>+ Ausgabe</button></div></header><div class="stack">${V[view][2]()}</div></main></div>`;
  if(view==='list')guard(search)();if(view==='more'&&D.me.admin)ki().catch(e=>alert(e.message));poll()}
function poll(){clearTimeout(timer);if(view!=='scan'||!receipts.some(r=>r.status==='queued'||r.status==='processing'))return;
  timer=setTimeout(guard(async()=>{const r=await api('receipts');if(JSON.stringify(r)!==JSON.stringify(receipts)){receipts=r;if(!dlg.open)render();else poll()}else poll()}),2500)}

/* Erfassen und Prüfen: ein Formular für Handeingabe, Bearbeiten und Bon */
function editor(e,receipt){
  const isNew=!e.id,defDate=month===D.today.slice(0,7)?D.today:month+'-01';
  e={date:defDate,merchant:'',title:'',total:0,paid_by:D.me.id,category_id:D.categories.find(c=>c.name==='Sonstiges')?.id,payment:'',note:'',items:[],...e};
  const catSel=(name,v)=>`<select name="${name}">${D.categories.map(c=>`<option value="${c.id}" ${c.id==v?'selected':''}>${esc((c.parent?'– ':'')+c.name)}</option>`).join('')}</select>`;
  const item=i=>`<div class="item ${i.unsure?'unsure':''}"><input class="in" aria-label="Artikel" value="${esc(i.name)}" placeholder="Artikel"><input class="iq" aria-label="Menge" inputmode="decimal" value="${String(i.qty??1).replace('.',',')}"><input class="ip" aria-label="Preis" inputmode="decimal" value="${i.price!=null?dec(i.price):''}" placeholder="0,00"><button type="button" class="btn" data-idel aria-label="Position entfernen">×</button>${catSel('ic',i.category_id??e.category_id)}${i.unsure?'<small>bitte prüfen</small>':''}</div>`;
  const form=`<form id="ed" novalidate><h2>${receipt?'Bon prüfen':isNew?'Neue Ausgabe':'Ausgabe'}</h2>${e.note_ocr?`<p class="mut">${esc(e.note_ocr)}</p>`:''}
   <label>Wo gekauft? *<input name="merchant" value="${esc(e.merchant)}" autocomplete="off"></label>
   <label>Gesamtbetrag in € *<input name="total" inputmode="decimal" value="${e.total?dec(e.total):''}" placeholder="23,45"></label>
   <label>Datum<input type="date" name="date" value="${esc(e.date)}"></label>
   <label>Bezahlt von<select name="paid_by">${D.users.filter(u=>u.active||u.id==e.paid_by).map(u=>`<option value="${u.id}" ${u.id==e.paid_by?'selected':''}>${esc(u.name)}</option>`).join('')}</select></label>
   <label>Kategorie${catSel('category_id',e.category_id)}</label>
   <details ${e.items.length?'open':''}><summary>Einzelne Artikel (freiwillig)</summary><div id="items">${e.items.map(item).join('')}</div><button type="button" class="btn" id="iadd">+ Artikel</button></details>
   <p id="sum" class="mut"></p>
   <details ${e.title||e.note||e.payment?'open':''}><summary>Weitere Angaben</summary><label>Titel<input name="title" value="${esc(e.title)}"></label><label>Zahlungsart<select name="payment">${['','Bar','Karte','Überweisung','Lastschrift','PayPal'].map(p=>`<option ${p===e.payment?'selected':''}>${p}</option>`).join('')}</select></label><label>Notiz<textarea name="note">${esc(e.note)}</textarea></label></details>
   ${isNew&&!receipt?'<label><input type="checkbox" name="monthly">Jeden Monat wiederholen</label>':''}
   ${e.receipt_id&&!receipt?`<p><a class="btn" target="_blank" href="?a=receipt_file&id=${e.receipt_id}">Bon ansehen</a></p>`:''}
   <p class="err" id="ferr" role="alert"></p><div class="actions">${isNew?'':'<button type="button" class="btn d" id="del">Löschen</button><button type="button" class="btn" id="prices">Preisverlauf</button>'}<button type="button" class="btn" data-close>Abbrechen</button><button class="btn p">Speichern</button></div></form>`;
  dlg.className=receipt?'wide':'';
  dlg.innerHTML=receipt?`<div class="review"><div>${receipt.mime==='application/pdf'?`<a class="btn" target="_blank" href="?a=receipt_file&id=${receipt.id}">PDF öffnen</a>`:`<a target="_blank" href="?a=receipt_file&id=${receipt.id}"><img alt="Kassenzettel" src="?a=receipt_file&id=${receipt.id}"></a>`}</div>${form}</div>`:form;
  dlg.showModal();
  const f=$('#ed'),collect=()=>[...f.querySelectorAll('.item')].map(r=>({name:r.querySelector('.in').value.trim(),qty:Number(r.querySelector('.iq').value.replace(',','.'))||1,price:cents(r.querySelector('.ip').value),category_id:+r.querySelector('select').value})).filter(i=>i.name);
  const check=()=>{const it=collect(),t=cents(f.total.value),s=it.reduce((a,i)=>a+(i.price||0),0);const el=$('#sum');el.className=it.length&&s!==t?'err':'mut';el.textContent=!it.length?'':s===t?`Artikel = Summe ${eur(t)}`:`Artikel ${eur(s)}, Summe ${eur(t||0)}: Abweichung ${eur((t||0)-s)}`};
  check();f.oninput=check;
  $('#iadd').onclick=()=>{$('#items').insertAdjacentHTML('beforeend',item({name:'',category_id:+f.category_id.value}));check()};
  $('#items').onclick=ev=>{if(ev.target.closest('[data-idel]')){ev.target.closest('.item').remove();check()}};
  f.merchant.onchange=guard(async()=>{if(isNew&&!receipt&&f.merchant.value)f.category_id.value=(await api('guess',undefined,{name:f.merchant.value})).category_id});
  if(!isNew){$('#del').onclick=guard(async()=>{if(confirm('Diese Ausgabe löschen?')){await api('delete',{id:e.id});dlg.close();await load()}});
    $('#prices').onclick=guard(async()=>{const names=collect().map(i=>i.name);if(!names.length)return alert('Keine Artikel erfasst.');let h='<h2>Preisverlauf</h2>';for(const n of [...new Set(names)].slice(0,30)){const r=await api('prices',undefined,{name:n});h+=`<h2>${esc(n)}</h2>`+r.map(x=>`<div class="row"><span>${de(x.date)} · ${esc(x.merchant)}</span><b>${eur(Math.round(x.price/(x.qty||1)))}</b></div>`).join('')}dlg.innerHTML=h+'<div class="actions"><button class="btn p" data-close>Schließen</button></div>'})}
  let busy=false;
  f.onsubmit=async ev=>{ev.preventDefault();if(busy)return;const err=m=>$('#ferr').textContent=m;
    const items=collect(),total=cents(f.total.value);
    if(!f.merchant.value.trim())return err('Bitte angeben, wo gekauft wurde');
    if(!total)return err('Bitte den Gesamtbetrag eingeben');
    if(items.some(i=>!isFinite(i.price)))return err('Bei einem Artikel fehlt der Preis');
    if(items.length&&items.reduce((a,i)=>a+i.price,0)!==total&&!confirm('Die Artikel ergeben nicht die Gesamtsumme. Trotzdem speichern?'))return;
    const body={id:e.id,receipt_id:e.receipt_id,date:f.date.value,merchant:f.merchant.value,total,paid_by:+f.paid_by.value,category_id:+f.category_id.value,title:f.title.value,payment:f.payment.value,note:f.note.value,monthly:f.monthly?.checked,items};
    busy=true;
    try{let r=await api('save',body);if(r.duplicate){if(!confirm('Gleicher Laden, Betrag und Datum gibt es schon. Trotzdem speichern?'))return;await api('save',{...body,force:true})}
      dlg.close();month=body.date.slice(0,7);await load()}catch(x){err(x.message)}finally{busy=false}};
}
function userForm(id){const u=D.users.find(x=>x.id==id)||{id:0,name:'',color:'#2f6fb0',avatar:'🙂',active:1};
  dlg.className='';dlg.innerHTML=`<form data-form="user_save"><h2>${u.id?'Person ändern':'Neue Person'}</h2><input type="hidden" name="id" value="${u.id}"><label>Name<input name="name" value="${esc(u.name)}" required></label><label>Passwort ${u.id?'(leer = unverändert)':''}<input type="password" name="pass" autocomplete="new-password"></label><label>Avatar (Emoji)<input name="avatar" value="${esc(u.avatar)}"></label><label>Farbe<input type="color" name="color" value="${esc(u.color)}"></label><label><input type="checkbox" name="active" ${u.active?'checked':''}>Aktiv</label><div class="actions">${u.id&&u.id!=D.me.id?`<button type="button" class="btn d" data-udel="${u.id}">Löschen</button>`:''}<button type="button" class="btn" data-close>Abbrechen</button><button class="btn p">Speichern</button></div></form>`;dlg.showModal()}
const upload=guard(async files=>{if(!files.length)return;const fd=new FormData();for(const f of files)fd.append('files[]',f);const r=await api('upload',fd);if(r.problems.length)alert(r.problems.join('\n'));view='scan';await load()});

document.addEventListener('click',guard(async ev=>{const b=ev.target.closest('button');if(!b)return;const d=b.dataset;
  if('close' in d)dlg.close();
  else if(d.v)await show(d.v);
  else if('push' in d)await togglePush();
  else if('pushtest' in d){const r=await api('push_test',{});if(!r.sent)throw new Error('Der Push-Dienst hat die Meldung nicht angenommen. Bitte aus- und wieder einschalten.')}
  else if('add' in d)editor({});
  else if(d.step){const x=new Date(month+'-15');x.setMonth(x.getMonth()+ +d.step);month=x.toISOString().slice(0,7);if(view==='list'){filter.from=month+'-01';filter.to=month+'-'+new Date(+month.slice(0,4),+month.slice(5),0).getDate()}await load()}
  else if(d.month){month=d.month;view='start';await load()}
  else if(d.cat){view='list';filter={cat:d.cat,from:month+'-01',to:month+'-31'.replace('31',String(new Date(+month.slice(0,4),+month.slice(5),0).getDate()))};render()}
  else if(d.shop){view='list';filter={q:d.shop};render()}
  else if(d.exp){const e=[...found,...D.expenses].find(x=>x.id==d.exp);editor(structuredClone(e))}
  else if(d.review){const r=receipts.find(x=>x.id==d.review),x=r.result;editor({merchant:x.merchant,date:x.date||D.today,total:x.total,category_id:x.category_id,items:x.items,receipt_id:r.id,paid_by:r.user_id,note_ocr:`Erkannt mit ${x.engine}. ${x.note||''} Bitte alles prüfen.`},r)}
  else if(d.manual){const r=receipts.find(x=>x.id==d.manual);editor({receipt_id:r.id},r)}
  else if(d.retry){await api('receipt_retry',{id:+d.retry});await load()}
  else if(d.rdel){if(confirm('Bon löschen?')){await api('receipt_delete',{id:+d.rdel});await load()}}
  else if(d.udel){if(confirm(user(d.udel).name+' löschen?\n\nBisherige Ausgaben bleiben erhalten, wiederkehrende Ausgaben dieser Person werden beendet.')){await api('user_delete',{id:+d.udel});dlg.close();await load()}}
  else if(d.recdel){if(confirm('Diese wiederkehrende Ausgabe beenden?')){await api('recurring_delete',{id:+d.recdel});await load()}}
  else if(d.user!==undefined)userForm(d.user);
  else if('kiinstall' in d){await api('ki_install',{});await ki()}
  else if(d.kipull){await api('ki_pull',{model:d.kipull});await ki()}
  else if(d.kiuse!==undefined){await api('ki_use',{model:d.kiuse});await load()}
  else if(d.kidel){if(confirm('Modell '+d.kidel+' löschen?')){await api('ki_delete',{model:d.kidel});await load()}}
  else if('print' in d)print();
  else if('theme' in d){design={'':'light',light:'dark',dark:''}[design];document.documentElement.className=design;try{localStorage.setItem('design',design)}catch{}render()}
  else if('logout' in d){if(pushSub)await api('push_unsubscribe',{endpoint:pushSub.endpoint});await api('logout',{});location.reload()}
}));
let wait;
document.addEventListener('input',ev=>{const f=ev.target.closest('#search');if(!f)return;filter=Object.fromEntries(new FormData(f));clearTimeout(wait);wait=setTimeout(guard(search),250)});
document.addEventListener('change',ev=>{if('up' in ev.target.dataset)upload(ev.target.files)});
for(const t of ['dragover','dragleave','drop'])document.addEventListener(t,ev=>{const z=ev.target.closest?.('#drop');ev.preventDefault();if(!z)return;z.classList.toggle('over',t==='dragover');if(t==='drop')upload(ev.dataTransfer.files)});
document.addEventListener('submit',guard(async ev=>{const f=ev.target,a=f.dataset.form;if(f.id==='search'){ev.preventDefault();return}if(!a)return;ev.preventDefault();
  const b=Object.fromEntries(new FormData(f));if('total' in b){b.total=cents(b.total);if(!b.total)throw new Error('Bitte einen Betrag eingeben')}
  await api(a,b);dlg.close();await load();if(a==='password')alert('Passwort geändert')}));
matchMedia('(max-width:760px)').addEventListener('change',()=>D&&render());
load().then(async()=>{initPush().catch(()=>{});
  if(new URLSearchParams(location.search).get('open')==='bon'){history.replaceState(null,'','/');await openReview()}}).catch(e=>{if(!$('#login'))$('#root').innerHTML=`<p class="login err">${esc(e.message)}</p>`});
// iOS ignoriert user-scalable=no, deshalb Zweifinger-Zoom hier abfangen
document.addEventListener('gesturestart',e=>e.preventDefault(),{passive:false});
