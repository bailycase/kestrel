#!/usr/bin/env python3
"""Build a standalone harness report: python3 dashboard/build.py runs.json report.html"""
import argparse
import json
from pathlib import Path


HTML = r'''<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>Kestrel harness trials</title>
<style>
:root{color-scheme:light;--paper:#eff4fa;--panel:white;--ink:#142747;--dim:#52657a;--line:#d1dce8;--key:#174fcc;--peer:#487688;--bad:#a03a28;--good:#157058;--wash:#e7efff;--shadow:#1939600d}
:root[data-theme=dark]{color-scheme:dark;--paper:#122036;--panel:#192a43;--ink:#eef5ff;--dim:#b4c6db;--line:#374e69;--key:#8fbaff;--peer:#8cc5d4;--bad:#ffad91;--good:#82dcc1;--wash:#243f66;--shadow:#0002}
*{box-sizing:border-box}body{margin:0;background:var(--paper);color:var(--ink);font:15px/1.5 'Avenir Next','Segoe UI',system-ui,sans-serif;font-variant-numeric:tabular-nums;overflow-wrap:anywhere}main,header{width:min(1240px,94%);margin:auto}header,.row,.controls,.title,.legend,nav{display:flex;align-items:center;gap:12px;flex-wrap:wrap}header{padding:19px 0;border-bottom:1px solid var(--line)}.brand{display:flex;align-items:center;gap:9px;font-size:18px;font-weight:750;letter-spacing:-.5px}svg{color:var(--key)}nav{margin-left:20px;gap:22px}a,summary{color:var(--key);text-underline-offset:4px}nav a{text-decoration:none;color:var(--dim)}a:hover{text-decoration:underline}.push{margin-left:auto}.intro{padding:32px 0 23px}h1,h2,p,h3{margin:0}h1{font-size:clamp(31px,4vw,56px);line-height:1.1;letter-spacing:-.045em}h2{font-size:23px;letter-spacing:-.035em;line-height:1.25}h3{font-size:17px;margin:20px 0 6px}.meta{margin-top:13px;gap:8px 24px}.meta b{font-weight:600;color:var(--ink);margin-left:5px}.dim,.meta,p,small,.legend,th{color:var(--dim)}small,.legend,th{font-size:13px}p{max-width:80ch;margin-top:7px}section{background:var(--panel);border:1px solid var(--line);border-radius:16px;box-shadow:0 5px 16px var(--shadow);padding:clamp(15px,2.4vw,32px);margin-bottom:22px;scroll-margin-top:14px}button,input,select,summary{font:inherit;cursor:pointer;accent-color:var(--key)}button,select,input[type=search]{max-width:100%;color:var(--ink);background:var(--panel);border:1px solid var(--line);padding:7px 11px;border-radius:8px;min-height:38px}button:hover,select:hover{border-color:var(--key)}:focus-visible{outline:3px solid var(--key);outline-offset:3px}input[type=checkbox]{width:17px;height:17px;margin:0}label{display:flex;align-items:center;gap:8px;min-width:0;cursor:pointer}select{min-width:0;max-width:min(340px,70vw)}.controls{gap:14px 23px;margin-bottom:20px}.title{justify-content:space-between}.segment{display:flex;padding:3px;background:var(--paper);border-radius:10px}.segment button{background:none;border:0;color:var(--dim);min-height:32px;padding:4px 13px}.segment [aria-pressed=true]{background:var(--panel);color:var(--key);font-weight:700;box-shadow:0 1px 5px var(--shadow)}.legend{gap:9px 20px;margin:22px 0 14px}.legend span{display:flex;gap:6px;align-items:center}.swatch{display:inline-block;background:var(--peer);width:23px;height:8px;border-radius:5px}.pin{width:11px;height:11px;background:var(--ink);transform:rotate(45deg)}.tail{height:15px;width:3px;background:var(--peer)}.dash{height:17px;border-left:2px dashed var(--key)}.lane{--color:var(--peer);display:grid;grid-template-columns:minmax(130px,1.45fr) minmax(180px,5fr) 1fr 1fr 1fr;gap:20px;align-items:center;text-align:right;padding:17px 0;border-bottom:1px solid var(--line)}.lane>div:first-child{text-align:left}.lane strong{font-size:18px;letter-spacing:-.03em}.lane small{display:block}.base{--color:var(--key)}.base strong,.key{color:var(--key)}.axis{color:var(--dim);font-size:13px;padding:8px 0}.ticks{display:flex;justify-content:space-between}.track{height:46px;position:relative;background:linear-gradient(to right,var(--line) 1px,transparent 1px) 0 0/25% 100%;border-right:1px solid var(--line)}.track i{position:absolute;top:50%;background:var(--color);transform:translateY(-50%)}.track .ref{height:calc(100% + 35px);border-left:2px dashed var(--key);background:none;opacity:.58}.track .spread{height:2px}.track .box{height:13px;border-radius:4px}.track .cap{height:21px;width:3px;margin-left:-1px}.track .marker{background:var(--ink);width:12px;height:12px;transform:translate(-50%,-50%) rotate(45deg);outline:2px solid var(--panel)}.track .dot{top:89%;height:5px;width:5px;border-radius:50%;opacity:.65;margin-left:-2px}.good{color:var(--good)}.bad{color:var(--bad)}.meter{display:flex;height:6px;background:var(--line);margin:5px 0 2px;border-radius:5px;overflow:hidden}.meter i{background:var(--good)}.meter i+i{background:var(--bad)}details{margin-top:16px}summary{font-weight:600;width:fit-content}.scroll{overflow:auto;margin-top:15px;max-height:560px}table{border-collapse:separate;border-spacing:0;text-align:right;font-size:14px;width:100%;white-space:nowrap}td,th{padding:11px 14px;border-bottom:1px solid var(--line);background:var(--panel)}th{background:var(--paper);font-weight:600;position:sticky;top:0;z-index:2}td:first-child,th:first-child{position:sticky;left:0;text-align:left;z-index:1;max-width:180px;white-space:normal}th:first-child{z-index:3}tbody tr:hover td{background:var(--wash)}td small{display:block}td.wrap{min-width:220px;white-space:pre-wrap;text-align:left}.left{text-align:left}.note{white-space:pre-wrap}ul{padding-left:22px;max-width:85ch}li{margin:6px 0}.empty{padding:23px 0}.foot{margin:15px 0 35px}.filters{margin-top:17px}.filters input[type=search]{cursor:text}.filters label{font-size:14px}.raw th button{font-size:inherit;min-height:0;background:none;padding:0;border:0}.raw td:first-child,.raw th:first-child{min-width:125px}.sub{font-size:14px;color:var(--dim);margin-top:13px}.nowrap{white-space:nowrap}
@media(max-width:850px){nav{display:none}.lane{grid-template-columns:1.25fr 1fr 1fr 1fr;gap:10px 14px;padding:14px 0}.track,.ticks{grid-column:1/-1;grid-row:2}.track .ref{height:100%}.lane strong{font-size:16px}.lane small{font-size:12px}.axis{padding:10px 0}.controls .push{margin-left:0}.title .row{width:100%}.title select{flex:1}.intro{padding:24px 0 18px}.meta{gap:6px 14px}}
@media(max-width:500px){body{font-size:14px}header{gap:8px}.brand{font-size:16px}.brand svg{width:29px}header button{padding:5px 8px}.lane{gap:10px 7px}.lane strong{font-size:14px}.axis{font-size:12px}.legend{gap:7px 12px}.controls{gap:12px}.controls label:first-child{width:100%}.controls select{flex:1}td,th{padding:9px}.title .row{justify-content:space-between}.ticks{font-size:11px}td:first-child,th:first-child{max-width:114px}.raw td:first-child,.raw th:first-child{min-width:100px}.filters label{max-width:100%}}
</style></head><body>
<header><div class="brand"><svg width="38" height="34" viewBox="0 0 48 40" fill="currentColor" aria-hidden="true"><path d="M1 2 30 12 37 8 47 12 40 14 33 24 5 38 18 22 6 18 23 18Z"/><path opacity=".65" d="M17 2 39 4 30 9Z"/></svg>Kestrel trials</div><nav><a href="#compare">Comparison</a><a href="#breakdown">Breakdown</a><a href="#coverage">Harnesses</a><a href="#runs">Run log</a></nav><button class="push" id="theme"></button></header>
<main><noscript>Enable JavaScript to explore the local benchmark data.</noscript>
<div class="intro"><h1 id="model"></h1><div class="row meta" id="meta"></div></div>
<div class="controls"><label>Scenario <select id="scenario"></select></label><label><input type="checkbox" id="warm">Include warmups</label><label><input type="checkbox" id="only" checked>Passed runs only for metrics</label><small class="push" aria-live="polite" id="count"></small></div>
<section id="compare"><div class="title"><h2>Harness comparison</h2><div class="row"><select id="metric" aria-label="Comparison metric"></select><div class="segment" aria-label="Comparison statistic" role="group"><button id="median" aria-pressed="true">Median</button><button id="p90" aria-pressed="false">P90</button></div></div></div>
<p id="readout" aria-live="polite"></p><div class="legend"><span><i class="pin"></i>Median</span><span><i class="swatch"></i>Middle 50%</span><span><i class="tail"></i>P90</span><span>• Individual runs</span><span id="reference"><i class="dash"></i>Kestrel reference</span></div>
<div id="chart"></div><div id="caution" class="sub"></div>
<details><summary>Uncertainty &amp; calculation details</summary><p>Intervals below are distribution-free 95% confidence intervals for the median, using binomial order statistics. They assume independent, identically distributed runs. Fewer than six samples cannot give a finite two-sided interval by this method. P90 is especially sensitive to outliers with few runs.</p><div id="uncertainty"></div><p>Percentiles interpolate linearly between ordered values at (n − 1) × p. Each run has equal weight. All scenarios pools runs, not scenario medians; different scenario mixes can distort comparisons. Select one scenario for a like-for-like view. Deltas are relative to Kestrel’s selected statistic, not paired speedups. A negative delta means a smaller value, not necessarily a better result.</p><p>Only measured harnesses contribute metrics. Missing values are omitted per metric, not counted as zero. Pass counts include all selected attempts even when metrics use passed runs only. Warmups have repetition −1. The log includes every harness status.</p></details></section>
<section id="breakdown"><div class="title"><h2>Scenario breakdown</h2><small id="measure"></small></div><div id="scenarios"></div><h3>Latency &amp; resources</h3><p>Each cell shows the median, then P90 and sample count.</p><div id="resources"></div><h3>Model usage &amp; tools</h3><div id="usage"></div></section>
<section id="coverage"><div class="title"><h2>Harnesses &amp; routes</h2><small id="inventory"></small></div><div id="roster"></div><div id="notes"></div></section>
<section id="runs"><div class="title"><h2>Run log</h2><small id="logCount" aria-live="polite"></small></div><div class="row filters"><label>Harness <select id="harness"></select></label><label><input type="checkbox" id="fail">Failures &amp; errors only</label><input aria-label="Search run log" type="search" id="search" placeholder="Search runs"></div><div id="log"></div></section>
<p class="foot">Standalone report. All filtering and calculations run locally.</p></main>
<script type="application/json" id="payload">@@DATA@@</script>
<script>
'use strict';
const $=id=>document.getElementById(id), data=JSON.parse($('payload').textContent);
const esc=x=>String(x??'—').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const metrics={total_ms:'Total time (ms)',sent_ms:'Launch to request (ms)',first_ms:'First text (ms)',cpu_ms:'CPU time (ms)',rss_mb:'RSS (MB)',input_tokens:'Input tokens',cached_tokens:'Cached tokens',output_tokens:'Output tokens',tool_calls:'Tool calls',requests:'Requests'};
const keys=Object.keys(metrics), measured=data.harnesses.filter(h=>h.status==='measured').map(h=>h.name);
const baseline=measured.find(n=>/^kestrel$/i.test(n.trim()))??measured.find(n=>/^kestrel\b/i.test(n.trim()));
const unique=a=>[...new Set(a)], names=unique([...data.harnesses.map(h=>h.name),...data.rows.map(r=>r.harness)]);
const scenarios=unique(data.rows.map(r=>r.scenario));
const fmt=x=>!Number.isFinite(x)?'—':x!==0&&Math.abs(x)<.01?x.toPrecision(2):x.toLocaleString('en-US',{maximumFractionDigits:2});
const options=(el,labels)=>el.innerHTML=labels.map((v,i)=>`<option value="${i}">${esc(v)}</option>`).join('');
const table=(head,rows,label,cls='')=>`<div class="scroll" tabindex="0" role="region" aria-label="${esc(label)}"><table class="${cls}" aria-label="${esc(label)}"><thead><tr>${head.map(h=>`<th scope="col">${h}</th>`).join('')}</tr></thead><tbody>${rows.join('')}</tbody></table>${rows.length?'':'<p class="empty">No matching data.</p>'}</div>`;
const cell=x=>`<td>${x}</td>`, wrap=x=>`<td class="wrap">${esc(x)}</td>`;
function theme(dark){document.documentElement.dataset.theme=dark?'dark':'light';$('theme').textContent=dark?'☀ Light mode':'☾ Dark mode'}
theme(matchMedia('(prefers-color-scheme: dark)').matches);$('theme').onclick=()=>theme(document.documentElement.dataset.theme!=='dark');
$('model').textContent=data.model||'Harness benchmark';
$('meta').innerHTML=['reasoning','speed','machine','date'].map(k=>`<span>${k[0].toUpperCase()+k.slice(1)} <b>${esc(data[k])}</b></span>`).join('');
options($('scenario'),['All scenarios',...scenarios]);options($('metric'),Object.values(metrics));options($('harness'),['All harnesses',...names]);
$('inventory').textContent=['measured','excluded','failed'].map(s=>`${data.harnesses.filter(h=>h.status===s).length} ${s}`).join(' / ');
$('roster').innerHTML=table(['Harness','Status','Version','<span>Route</span>','Reason'],data.harnesses.map(h=>`<tr>${cell(esc(h.name))}<td class="${h.status==='measured'?'good':h.status==='failed'?'bad':'dim'}">${esc(h.status)}</td>${cell(esc(h.version))}${wrap(h.route)}${wrap(h.reason)}</tr>`),'Harness coverage');
if(!data.rows.some(r=>r.rep===-1))$('warm').parentElement.removeAttribute('class'),$('warm').parentElement.style.display='none';
if(data.notes.length)$('notes').innerHTML='<h3>Benchmark notes</h3><ul>'+data.notes.map(n=>`<li class="note">${esc(n)}</li>`).join('')+'</ul>';
let percentile=.5, selected=[], sortKey=null, direction=1;
function quantile(a,p){if(!a.length)return null;const x=(a.length-1)*p,i=Math.floor(x);return a[i]+(a[Math.ceil(x)]-a[i])*(x-i)}
function interval(a){
 // Log-space binomial probabilities avoid underflow for large samples.
 const n=a.length;let logP=-n*Math.LN2,tail=0,k=0;
 while(k<n/2 && tail+Math.exp(logP)<=.025){tail+=Math.exp(logP);logP+=Math.log((n-k)/(k+1));k++}
 return k?`${fmt(a[k-1])} – ${fmt(a[n-k])}`:'Too few runs';
}
function sample(rows,key){return rows.filter(r=>!$('only').checked||r.pass===true).map(r=>r[key]).filter(Number.isFinite).sort((a,b)=>a-b)}
function stats(name,rows,key){const a=sample(rows,key),pass=rows.filter(r=>r.pass===true).length,fail=rows.filter(r=>r.pass===false).length;
 return {name,a,pass,fail,total:rows.length,med:quantile(a,.5),p90:quantile(a,.9),val:quantile(a,percentile)}}
function delta(x,b){if(x==null||!b)return '—';const v=100*(x-b)/b;return (v>0?'+':'')+fmt(v)+'%'}
function correctness(s){if(!s.total)return '—';const unknown=s.total-s.pass-s.fail;return `<b>${s.pass}/${s.total}</b><div class="meter"><i style="width:${100*s.pass/s.total}%"></i><i style="width:${100*s.fail/s.total}%"></i></div><small class="${s.fail?'bad':''}">${s.fail} failed${unknown?`, ${unknown} unknown`:''}</small>`}
function drawChart(groups,key,stat){
 const ref=groups.find(s=>s.name===baseline)?.val, top=Math.max(0,...groups.map(s=>s.a.at(-1)||0))||1;
 const unit=10**Math.floor(Math.log10(top/4)),max=Math.ceil(top/4/unit)*unit*4;
 const pos=v=>100*v/max, band=(c,v,w=0)=>`<i class="${c}" style="left:${pos(v)}%;${w?'width:'+pos(w)+'%':''}"></i>`;
 $('reference').style.display=ref==null?'none':'flex';
 $('readout').textContent=`${stat}: ${metrics[key]}. `+(ref==null?'No Kestrel reference for this selection.':`Kestrel: ${fmt(ref)}. `+(ref===0?'Relative change is undefined at zero.':'Deltas show change from Kestrel.'));
 const head=`<div class="lane axis"><div>Harness</div><div class="ticks">${[0,1,2,3,4].map(i=>`<span>${fmt(max*i/4)}</span>`).join('')}</div><div>${stat}</div><div>vs Kestrel</div><div>Passed</div></div>`;
 $('chart').innerHTML=head+groups.map(s=>{
 const {a,name,val,med,p90}=s,q1=quantile(a,.25),q3=quantile(a,.75);
 const marks=a.length?band('spread',a[0],a.at(-1)-a[0])+band('box',q1,q3-q1)+band('cap',p90)+band('marker',med)+a.map(x=>band('dot',x)).join(''):'';
 const alt=a.length?`Range ${fmt(a[0])} to ${fmt(a.at(-1))}, middle 50% ${fmt(q1)} to ${fmt(q3)}, median ${fmt(med)}, P90 ${fmt(p90)}`:'No metric samples';
 return `<div class="lane ${name===baseline?'base':''}"><div><strong>${esc(name)}</strong><small>n = ${a.length}</small></div><div class="track" role="img" aria-label="${alt}" title="${alt}">${ref==null?'':band('ref',ref)}${marks}</div><div><strong>${fmt(val)}</strong><small>${percentile===.5?'P90 '+fmt(p90):'Med '+fmt(med)}</small></div><div>${name===baseline&&ref!=null?'<small>Reference</small>':delta(val,ref)}</div><div>${correctness(s)}</div></div>`}).join('');
 const warning=[];if(!groups.some(s=>s.a.length))warning.push('No metric samples. Try another metric or change the filters.');else if(groups.some(s=>s.a.length<6))warning.push('Some harnesses have fewer than six samples. Treat differences as descriptive.');
 if(+$('scenario').value===0&&scenarios.length>1)warning.push('Pooled across scenarios. Compare individual scenarios below.');
 $('caution').textContent=warning.join(' ');
 $('uncertainty').innerHTML=table(['Harness','Samples','Min','P25','Median','P75','P90','Max','95% median interval'],groups.map(s=>`<tr>${cell(esc(s.name))}${cell(s.a.length)}${[0,.25,.5,.75,.9,1].map(p=>cell(fmt(quantile(s.a,p)))).join('')}${cell(interval(s.a))}</tr>`),'Distribution and median uncertainty');
}
function render(){
 const i=+$('scenario').value, key=keys[+$('metric').value], stat=percentile===.5?'Median':'P90';
 selected=data.rows.filter(r=>(!i||r.scenario===scenarios[i-1])&&($('warm').checked||r.rep!==-1));
 const byName=new Map(measured.map(n=>[n,selected.filter(r=>r.harness===n)]));
 const groups=measured.map(n=>stats(n,byName.get(n),key));
 $('count').textContent=`${groups.reduce((v,s)=>v+s.total,0)} measured attempts / ${groups.reduce((v,s)=>v+s.fail,0)} failed`;
 drawChart(groups,key,stat);
 $('measure').textContent=metrics[key];
 $('scenarios').innerHTML=table(['Scenario','Harness','Passed','Samples','Median','P90',`${stat} vs Kestrel`],(i?[scenarios[i-1]]:scenarios).flatMap(sc=>{
 const sub=measured.map(n=>stats(n,byName.get(n).filter(r=>r.scenario===sc),key)),ref=sub.find(s=>s.name===baseline)?.val;
 return sub.map(s=>`<tr>${cell(esc(sc))}${cell(esc(s.name))}<td class="${s.fail?'bad':''}">${s.total?`${s.pass}/${s.total}`:'—'}</td>${cell(s.a.length)}${cell(fmt(s.med))}${cell(fmt(s.p90))}${cell(s.name===baseline?'—':delta(s.val,ref))}</tr>`)}),'Metrics by scenario');
 function matrix(ks){return table(['Harness',...ks.map(k=>metrics[k])],measured.map(n=>matrixRow(n,ks)),'Metric breakdown')}
 function matrixRow(n,ks){return `<tr>${cell(esc(n))}${ks.map(k=>{const a=sample(byName.get(n),k);return cell(a.length?`<b>${fmt(quantile(a,.5))}</b><small>P90 ${fmt(quantile(a,.9))} · n=${a.length}</small>`:'—')}).join('')}</tr>`}
 $('resources').innerHTML=matrix(keys.slice(0,4));$('usage').innerHTML=matrix(keys.slice(4));renderLog();
}
const fields={harness:'Harness',scenario:'Scenario',rep:'Rep',order:'Order',pass:'Pass',error:'Error',...metrics};
function renderLog(){
 const h=+$('harness').value, q=$('search').value.trim().toLowerCase();
 const rows=selected.filter(r=>(!h||r.harness===names[h-1])&&(!$('fail').checked||r.pass===false||r.error)&&(!q||Object.keys(fields).some(k=>String(r[k]??'').toLowerCase().includes(q))));
 if(sortKey)rows.sort((a,b)=>{const x=a[sortKey],y=b[sortKey];return x==null?Number(y!=null):y==null?-1:direction*(x<y?-1:x>y?1:0)});
 $('logCount').textContent=`${rows.length} of ${selected.length} attempts`;
 $('log').innerHTML=table(Object.keys(fields).map(k=>`<button data-key="${k}">${fields[k]} ${sortKey===k?(direction===1?'↑':'↓'):'↕'}</button>`),rows.map(r=>`<tr>${Object.keys(fields).map(k=>k==='error'?wrap(r[k]):k==='pass'?`<td class="${r.pass===true?'good':'bad'}">${r.pass===true?'Yes':r.pass===false?'No':'—'}</td>`:cell(k==='rep'&&r.rep===-1?'Warmup':esc(r[k]))).join('')}</tr>`),'Individual attempts','raw');
}
$('log').onclick=e=>{const k=e.target.dataset.key;if(!k)return;direction=sortKey===k?-direction:1;sortKey=k;renderLog();$('log').querySelector(`[data-key="${k}"]`).focus()};
for(const id of ['scenario','metric','only','warm'])$(id).onchange=render;
for(const id of ['fail','harness'])$(id).onchange=renderLog;$('search').oninput=renderLog;
for(const id of ['median','p90'])$(id).onclick=()=>{percentile=id==='median'?.5:.9;for(const s of ['median','p90'])$(s).setAttribute('aria-pressed',String(id===s));render()};
render();
</script></body></html>'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('input', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    if args.input.resolve() == args.output.resolve():
        parser.error('Input and output must differ')
    try:
        data = json.loads(args.input.read_text(encoding='utf-8'))
        if not isinstance(data, dict) or not all(isinstance(data.get(k), list) for k in ('notes', 'rows', 'harnesses')):
            parser.error('Expected an object with notes, rows and harnesses arrays')
        for h in data['harnesses']:
            if not isinstance(h, dict) or not isinstance(h.get('name'), str):
                parser.error('Every harness needs a name')
        # Script data is raw text in HTML. Never allow an embedded end tag.
        payload = json.dumps(data, ensure_ascii=True, allow_nan=False, separators=(',', ':')).replace('<', r'\u003c')
        args.output.write_text(HTML.replace('@@DATA@@', payload), encoding='utf-8')
    except (OSError, ValueError) as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
