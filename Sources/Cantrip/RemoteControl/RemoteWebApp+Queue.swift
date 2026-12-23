import Foundation

extension RemoteControlServer {
    static let webAppQueueStyles = """
    .waiting-indicator{display:none;flex:none;width:13px;height:13px;margin-right:4px;vertical-align:-2px;color:var(--waiting)}
    [data-waiting=true] .waiting-indicator{display:inline-block}[data-waiting=true] .mascot-thinking-indicator{display:none}
    .tab-indicator{display:inline-flex;align-items:center;margin-right:4px;vertical-align:-2px}.tab-indicator svg{width:12px;height:12px}.tab-indicator.waiting{color:var(--waiting)}.tab-indicator.working{color:var(--orange)}.tab-indicator.input{color:var(--orange);font-weight:800}.tab-indicator.checks{color:var(--orange);font-weight:800}
    [data-checks=true] .session-name::before{content:"";display:inline-block;width:7px;height:7px;margin-right:5px;border-radius:50%;background:var(--orange);vertical-align:1px}
    .section-waiting{display:inline-flex;align-items:center;gap:2px;margin-left:4px;padding:0 5px;border-radius:999px;background:color-mix(in srgb,var(--waiting) 14%,transparent);color:var(--waiting);font-size:10.5px;font-weight:600}.section-waiting svg{width:10px;height:10px}
    .waiting-banner{display:flex;align-items:center;gap:7px;margin:0 14px 8px;padding:6px 10px;border:1px solid color-mix(in srgb,var(--waiting) 28%,transparent);border-radius:9px;background:color-mix(in srgb,var(--waiting) 11%,transparent);color:var(--text);font-size:12px;font-weight:500}.waiting-banner svg{flex:none;width:13px;height:13px;color:var(--waiting)}.waiting-banner span{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .queue-list{display:grid;grid-template-columns:minmax(0,1fr);gap:8px;padding-top:12px;border-top:1px solid var(--line)}
    .queue-headbar{display:flex;flex-wrap:wrap;align-items:center;gap:8px}
    .queue-headbar h3{margin:0;color:var(--secondary);font-size:11.5px;font-weight:700;letter-spacing:.04em;text-transform:uppercase}
    .queue-headbar-actions{display:flex;align-items:center;gap:6px;margin-left:auto}
    .queue-banner{display:flex;flex-wrap:wrap;align-items:center;gap:8px 10px;padding:9px 11px;border:1px solid var(--line);border-left:3px solid var(--accent);border-radius:10px;background:var(--surface);font-size:12.5px}
    .queue-banner.waiting{border-left-color:var(--waiting)}.queue-banner.warning{border-left-color:var(--orange)}.queue-banner.danger{border-left-color:var(--red)}.queue-banner.info{border-left-color:var(--child-lane)}
    .queue-banner-main{flex:1 1 200px;min-width:0;display:grid;gap:2px}
    .queue-banner-title{font-weight:650;color:var(--text)}.queue-banner-sub{color:var(--secondary);font-size:12px;overflow-wrap:anywhere}
    .queue-waits-detail{flex-basis:100%;font-size:12px;color:var(--secondary);padding-top:4px}.queue-waits-detail ul{margin:4px 0 0 18px;padding:0}
    .queue-note{margin:0;color:var(--secondary);font-size:12px}
    .queue-cards{display:grid;gap:8px}
    .queue-card{display:grid;gap:6px;padding:10px 12px;border:1px solid var(--line);border-radius:12px;background:var(--surface);font-size:13px;transition:border-color .12s,background .12s}
    .queue-card.selected{border-color:var(--accent);background:color-mix(in srgb,var(--accent) 8%,var(--surface))}
    .queue-card.dragging{opacity:.55}.queue-card.drag-over{border-color:var(--accent)}
    .queue-card-top{display:flex;align-items:flex-start;gap:8px;min-width:0}
    .queue-select-box{flex:none;width:20px;height:20px;margin-top:2px;accent-color:var(--accent);cursor:pointer}
    .queue-drag-handle{flex:none;display:inline-grid;place-items:center;width:28px;min-height:32px;color:var(--tertiary);cursor:grab;user-select:none;font-size:15px}
    .queue-ordinal{flex:none;padding:2px 7px;border-radius:999px;background:var(--surface-2);color:var(--secondary);font-size:11px;font-weight:700;font-variant-numeric:tabular-nums;margin-top:1px}
    .queue-ordinal.first{background:color-mix(in srgb,var(--accent) 16%,transparent);color:var(--accent)}
    .queue-card-main{flex:1;min-width:0;display:grid;gap:4px;text-align:left;border:0;padding:0;background:transparent;color:inherit;font:inherit;cursor:pointer}
    .queue-card-title{font-weight:650;color:var(--text);line-height:1.35;display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2;overflow:hidden;overflow-wrap:anywhere}
    .queue-card.open .queue-card-title{-webkit-line-clamp:unset}
    .queue-card-excerpt{color:var(--secondary);font-size:12px;line-height:1.35;display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2;overflow:hidden;overflow-wrap:anywhere}
    .queue-pills{display:flex;flex-wrap:wrap;gap:4px 6px}
    .queue-pill{display:inline-flex;align-items:center;gap:4px;max-width:100%;padding:2px 7px;border-radius:999px;background:var(--surface-2);color:var(--secondary);font-size:11px;font-weight:600;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
    .queue-pill.accent{background:color-mix(in srgb,var(--accent) 15%,transparent);color:var(--accent)}
    .queue-pill.info{background:color-mix(in srgb,var(--child-lane) 14%,transparent);color:var(--child-lane)}
    .queue-pill.waiting{background:color-mix(in srgb,var(--waiting) 15%,transparent);color:var(--waiting)}
    .queue-pill.warning{background:color-mix(in srgb,var(--orange) 15%,transparent);color:var(--orange)}
    .queue-pill.danger{background:color-mix(in srgb,var(--red) 15%,transparent);color:var(--red)}
    .queue-card-controls{flex:none;display:flex;align-items:center;gap:4px}
    .queue-menu-wrap{position:relative}
    .queue-menu-btn{min-width:36px;min-height:36px;padding:0 8px;border-radius:8px;font-weight:700}
    @media(pointer:coarse){.queue-menu-btn{min-width:44px;min-height:44px}.queue-action{min-height:44px}}
    .queue-menu{position:absolute;right:0;top:calc(100% + 4px);z-index:20;min-width:190px;display:grid;gap:2px;padding:6px;border:1px solid var(--line);border-radius:10px;background:Canvas;box-shadow:0 8px 24px rgba(0,0,0,.28)}
    .queue-menu button{display:flex;align-items:center;gap:8px;width:100%;min-height:34px;padding:4px 10px;border:0;border-radius:7px;background:transparent;color:var(--text);font:inherit;font-size:12.5px;text-align:left;cursor:pointer}
    .queue-menu button:hover:not(:disabled){background:var(--surface-2)}
    .queue-menu button.destructive{color:var(--red)}
    .queue-card-body{display:grid;gap:8px;padding-top:8px;border-top:1px solid var(--line)}
    .queue-card-full{margin:0;white-space:pre-wrap;overflow-wrap:anywhere;font-size:12.5px;line-height:1.45;color:var(--text)}
    .queue-card-meta{margin:0;font-size:12px;color:var(--secondary)}
    .queue-card-meta.warn{color:var(--orange)}
    .queue-card-footer{display:flex;flex-wrap:wrap;gap:8px}
    .queue-merge-bar{position:sticky;bottom:8px;z-index:5;display:flex;align-items:center;gap:8px;padding:9px 12px;border:1px solid var(--line);border-radius:12px;background:var(--chrome);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px)}
    .queue-merge-bar strong{font-size:13px}.queue-merge-bar .grow{flex:1}
    .queue-action{min-height:34px;color:var(--accent);font-weight:600}
    #queueEditModal{width:min(calc(100% - 24px),640px);padding:0;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text);overflow:hidden}
    #queueEditModal::backdrop{background:rgba(0,0,0,.45)}
    .queue-edit-head{display:flex;align-items:center;justify-content:space-between;padding:12px 16px;border-bottom:1px solid var(--line)}
    .queue-edit-body{padding:14px 16px;display:grid;gap:12px}
    .queue-edit-body textarea{width:100%;min-height:220px;box-sizing:border-box;padding:10px;border:1px solid var(--line);border-radius:10px;background:var(--surface);color:var(--text);font:inherit;resize:vertical}
    .queue-edit-foot{display:flex;justify-content:flex-end;gap:8px}
    .tab-ctrl-bar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;padding:8px 11px;margin:0 0 10px;border:1px solid var(--line);border-radius:11px;background:var(--surface)}
    .tab-ctrl-pill{display:inline-flex;align-items:center;gap:5px;padding:3px 9px;border-radius:999px;font-size:12px;font-weight:600}
    .tab-ctrl-pill.paused{background:color-mix(in srgb,#d97706 18%,transparent);color:#f59e0b}
    .tab-ctrl-pill.steered{background:color-mix(in srgb,var(--accent) 18%,transparent);color:var(--accent)}
    .tab-ctrl-bar .grow{flex:1}
    .cd-compare{display:grid;gap:8px;padding:10px 14px}
    .cd-compare-head{display:flex;align-items:center;justify-content:space-between;gap:8px}
    .cd-compare-grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
    @media(max-width:560px){.cd-compare-grid{grid-template-columns:1fr}}
    .cd-compare-pane{display:grid;gap:4px}
    .cd-compare-pane img{width:100%;height:auto;border-radius:8px;display:block;background:var(--surface-2)}
    .cd-compare-label{font-size:11px;font-weight:600;color:var(--secondary)}
    .cd-compare-stage{position:relative;overflow:hidden;border-radius:10px;background:var(--surface-2)}
    .cd-compare-stage img{width:100%;height:auto;display:block}
    .cd-compare-overlay{position:absolute;inset:0;overflow:hidden}
    .cd-compare-slider{width:100%;margin-top:4px}
    @media(pointer:coarse){.tab-ctrl-bar .control,.queue-menu button,.cd-compare .control{min-height:44px;min-width:44px}}
    """

    static let webAppQueueScript = """
    function hourglassIndicator(cls="waiting-indicator"){const icon=document.createElementNS("http://www.w3.org/2000/svg","svg");if(cls)icon.setAttribute("class",cls);icon.setAttribute("viewBox","0 0 24 24");icon.setAttribute("aria-hidden","true");icon.setAttribute("focusable","false");
      for(const d of ["M5 22h14","M5 2h14","M17 22v-4.172a2 2 0 0 0-.586-1.414L12 12l-4.414 4.414A2 2 0 0 0 7 17.828V22","M7 2v4.172a2 2 0 0 0 .586 1.414L12 12l4.414-4.414A2 2 0 0 0 17 6.172V2"]){
        const p=document.createElementNS(icon.namespaceURI,"path");p.setAttribute("d",d);p.setAttribute("fill","none");p.setAttribute("stroke","currentColor");p.setAttribute("stroke-width","1.9");p.setAttribute("stroke-linecap","round");p.setAttribute("stroke-linejoin","round");icon.append(p)}return icon}
    // Checks running (checksRunning): Cantrip's own work for the tab (a merge's gates). Precedence: needs input, working, checks, waiting.
    function isSessionChecking(session){return Boolean(session&&!session.pendingInputCount&&!session.isStreaming&&session.checksRunning===true)}
    function checksText(session){const detail=String(session?.checksDetail||"").trim();return detail||"Checks running"}
    function isSessionWaiting(session){if(!session||session.pendingInputCount||session.isStreaming||isSessionChecking(session))return false;return Boolean(session.isWaiting===true||(Number(session.activeWaitCount)||0)>0||(Array.isArray(session.activeWaits)&&session.activeWaits.length>0)||(Array.isArray(session.activeWaitTitles)&&session.activeWaitTitles.some(Boolean)))}
    function waitDeadlineText(session){const list=Array.isArray(session?.activeWaits)?session.activeWaits.map(w=>Number(w?.until)).filter(v=>Number.isFinite(v)&&v>0):[];
      const sec=list.length?Math.min(...list):(Number.isFinite(Number(session?.activeWaitUntil))&&Number(session.activeWaitUntil)>0?Number(session.activeWaitUntil):null);
      if(sec===null)return "";const d=new Date(sec*1000),now=new Date(),sameDay=d.getFullYear()===now.getFullYear()&&d.getMonth()===now.getMonth()&&d.getDate()===now.getDate();
      return sameDay?d.toLocaleTimeString([],{hour:"numeric",minute:"2-digit"}):d.toLocaleString([],{month:"short",day:"numeric",hour:"numeric",minute:"2-digit"})}
    function waitSummaryText(session){const waits=Array.isArray(session?.activeWaits)?session.activeWaits:[];const titles=waits.map(w=>String(w?.title||"").trim()).filter(Boolean);
      const fallback=(session?.activeWaitTitles||[]).map(t=>String(t||"").trim()).filter(Boolean);const names=titles.length?titles:fallback;
      const count=Math.max(Number(session?.activeWaitCount)||0,waits.length,names.length,session?.isWaiting===true?1:0);
      const until=waitDeadlineText(session),suffix=until?` · until ${until}`:"";
      if(count===1&&names[0])return `Waiting on “${names[0]}”${suffix}`;if(count>1)return `Waiting on ${count} waits${suffix}`;return `Waiting on an active wait${suffix}`}
    function renderWaitingBanner(session){const el=$("waitingBanner");if(!el)return;const waiting=isSessionWaiting(session);el.classList.toggle("hidden",!waiting);
      if(!waiting){el.dataset.summary="";el.replaceChildren();return}const summary=waitSummaryText(session);
      if(el.dataset.summary!==summary){el.dataset.summary=summary;el.replaceChildren(hourglassIndicator(""),Object.assign(document.createElement("span"),{textContent:summary}))}}
    function updateStripTabButton(button,item,waiting){let label=button.querySelector(".session-label");if(!label){button.textContent="";label=document.createElement("span");label.className="session-label";button.append(label)}
      setText(label,item.title);let ind=button.querySelector(".tab-indicator");const stateKey=item.pendingInputCount?"input":item.isStreaming?"working":isSessionChecking(item)?"checks":waiting?"waiting":"";
      if(stateKey){if(!ind||ind.dataset.state!==stateKey){if(ind)ind.remove();ind=document.createElement("span");ind.className=`tab-indicator ${stateKey}`;ind.dataset.state=stateKey;ind.setAttribute("aria-hidden","true");
        if(stateKey==="waiting")ind.append(hourglassIndicator(""));else ind.textContent=stateKey==="input"?"?":stateKey==="checks"?"✓":"•";button.prepend(ind)}}
      else if(ind)ind.remove();
      const summary=progressSummary(item);button.title=stateKey?`${item.title} — ${summary}`:item.title;button.setAttribute("aria-label",button.title)}
    function updateSectionWaitingBadge(toggle,items){const waiting=items.filter(isSessionWaiting).length;let badge=toggle.querySelector(".section-waiting");
      if(waiting>0){if(!badge){badge=document.createElement("span");badge.className="section-waiting";badge.setAttribute("aria-hidden","true");toggle.append(badge)}
        if(badge.dataset.count!==String(waiting)){badge.dataset.count=String(waiting);badge.replaceChildren(hourglassIndicator(""),document.createTextNode(`${waiting} waiting`))}}
      else if(badge)badge.remove()}
    const queueUIState={mode:"browse",sessionID:null,selected:new Set(),expanded:new Set(),dragID:null};
    if(typeof window!=="undefined"&&typeof window.matchMedia==="function"){
      const mq=window.matchMedia("(max-width:560px)");
      const onFoldChange=()=>{if(typeof renderedPayload!=="undefined")renderedPayload="";if(typeof refresh==="function")refresh()};
      if(typeof mq.addEventListener==="function")mq.addEventListener("change",onFoldChange);
    }
    function resetQueueModeIfSessionChanged(sessionID){if(queueUIState.sessionID!==sessionID){queueUIState.sessionID=sessionID;queueUIState.mode="browse";queueUIState.selected.clear();queueUIState.expanded.clear()}}
    function queuePlainText(item){return plainMentions(String(item.displayText??item.text??"")).replace(/\\r\\n/g,"\\n").trim()}
    function queueDeps(item,plain){if(Array.isArray(item.dependsOn)&&item.dependsOn.length)return item.dependsOn;
      const out=[],seen=new Set();for(const p of plain.split("\\n\\n")){const t=p.trim();if(!t.startsWith("Depends on:"))continue;const b=t.slice(11).trim();if(b&&!seen.has(b.toLowerCase())){seen.add(b.toLowerCase());out.push(b)}}return out}
    function queueCleanedBody(plain){const paras=plain.split("\\n\\n").map(p=>p.trim()).filter(Boolean);
      if(paras[0]?.startsWith("(Handed off by"))paras.shift();
      const kept=paras.filter(p=>!p.startsWith("Depends on:")&&!p.startsWith("The user's message in Cantrip Home")&&!p.startsWith("When you finish, end your final reply")&&!p.startsWith("(Coding Specialist Agents")&&!p.startsWith("(Persistent memory"));
      if(!kept.length)return plain;
      if(kept[0].startsWith("Goal:"))kept[0]=kept[0].slice(5).trim();
      return kept.join("\\n\\n")}
    function queueStripMd(line){return line.trim().replace(/^>+\\s*/,"").replace(/^#{1,6}\\s+/,"").replace(/^([-*+]|\\d+[.)])\\s+/,"").trim()}
    function queueShort(text,max){const s=String(text||"").replace(/\\s+/g," ").trim();return s.length<=max?s:s.slice(0,Math.max(1,max-1)).trim()+"…"}
    function queueItemSummary(item){const plain=queuePlainText(item),isHandoff=Boolean(item.handoffID||plain.startsWith("(Handed off by")),isWaitNotice=Boolean(item.isWaitNotice||plain.startsWith("(Automated: your wait "));
      const deps=queueDeps(item,plain),body=queueCleanedBody(plain),mergedMatch=plain.match(/merged from (\\d+) queued items/),mergedCount=item.mergedCount??(mergedMatch?Number(mergedMatch[1]):null);
      const autoNotice=typeof parseAutomatedNotice==="function"?parseAutomatedNotice(plain):null;
      let title="";if(isWaitNotice&&item.waitNoticeTitle)title=item.waitNoticeTitle.trim();else if(autoNotice&&autoNotice.title)title=queueShort(autoNotice.title,96);else if(item.handoffSummary)title=queueShort(item.handoffSummary,96);else if(item.plan?.title)title=queueShort(item.plan.title,96);
      else{const first=body.split("\\n").map(queueStripMd).find(Boolean)||"";title=queueShort(first,96)||(item.images?.length?`${item.images.length} attached image${item.images.length===1?"":"s"}`:"Queued prompt")}
      const condensed=autoNotice?(autoNotice.detail||autoNotice.compactPreview):body.split("\\n").map(queueStripMd).filter(Boolean).slice(0,4).join(" ").replace(/\\s+/g," ").trim();
      let excerpt=null;const normT=title.replace(/[….]+$/,"").toLowerCase(),normC=condensed.replace(/[….]+$/,"").toLowerCase();
      if(condensed&&normC!==normT){if(normC.startsWith(normT)){const rest=condensed.slice(normT.length).replace(/^[\\s.:—-]+/,"").trim();excerpt=rest?queueShort(rest,160):null}else excerpt=queueShort(condensed,160)}
      return {title,excerpt,isHandoff,isWaitNotice,deps,mergedCount:mergedCount&&mergedCount>=2?mergedCount:null,batchedWithCount:item.batchedWithCount&&item.batchedWithCount>=2?item.batchedWithCount:null,plain}}
    function queueForkEligible(session,item,summary){const reason=session.supportsChildTabs?session.childTabsUnavailableReason:null;
      if(!session.supportsChildTabs||reason||summary.isWaitNotice||summary.deps.length)return false;
      const raw=String(item.text||"").trim();return !raw.startsWith("/")&&!raw.startsWith("!")}
    function queuePills(session,item,summary,index){const pills=[];
      if(summary.isWaitNotice)pills.push({label:"Wait notice",tone:"info"});
      else if(index===0){if(session.queuePaused)pills.push({label:"Paused",tone:"warning"});else if(session.childMergeHold)pills.push({label:"Child merging",tone:"info"});else if((session.activeWaitCount||0)>0)pills.push({label:"Waiting on wait",tone:"waiting"});else pills.push({label:"Next",tone:"accent"})}
      if(summary.deps.length===1)pills.push({label:`Depends on: ${queueShort(summary.deps[0],34)}`,tone:"warning"});
      else if(summary.deps.length>1)pills.push({label:`Blocked by ${summary.deps.length}`,tone:"warning"});
      if(summary.mergedCount)pills.push({label:`Merged ×${summary.mergedCount}`,tone:"info"});
      if(summary.batchedWithCount)pills.push({label:`Batch ×${summary.batchedWithCount}`,tone:"info"});else if(item.plan?.kind==="batch")pills.push({label:"Batched",tone:"info"});
      if(item.plan?.kind==="fork"&&!summary.deps.length&&!summary.isWaitNotice)pills.push({label:"Child tab suggested",tone:"info"});
      else if(item.plan?.kind==="wait")pills.push({label:"Waiting",tone:"neutral"});
      return {visible:pills.slice(0,3),overflow:Math.max(0,pills.length-3)}}
    function queueBannerSpec(session){const count=(session.queued||[]).length,label=`${count} ${count===1?"message":"messages"}`,canPause=Boolean(session.supportsQueuePauseControl)&&count>0;
      if(session.queuePaused)return {tone:"warning",title:"Queue paused",sub:session.isStreaming?"Current work continues unaffected; queued items wait for Resume.":"Resume to run from #1, or Send now on one item.",action:"resume",actionLabel:"Resume queue"};
      if(session.queueHeldByFailedRun)return {tone:"danger",title:"Queue stopped after an error",sub:session.currentTaskSummary||session.deliveryStatus||"Continue the stopped run, or Send now on a queued item."};
      if(session.childMergeHold)return {tone:"info",title:"Waiting for child tab to merge",sub:session.currentTaskSummary||"Queued items resume automatically once the merge finishes.",action:canPause?"pause":null,actionLabel:"Pause queue"};
      const waitTitles=(session.activeWaitTitles||[]).filter(Boolean),waitCount=Math.max(session.activeWaitCount||0,waitTitles.length);
      if(waitCount>0)return {tone:"waiting",title:waitCount===1&&waitTitles[0]?`Waiting for “${waitTitles[0]}”`:waitCount>1?`Waiting on ${waitCount} active waits`:"Waiting on an active wait",sub:`${label} will run once ${waitCount===1?"this wait finishes":"all waits finish"}.`,waitTitles,action:canPause?"pause":null,actionLabel:"Pause queue"};
      if(session.isStreaming)return {tone:"accent",title:"Current task running",sub:session.currentTaskSummary||(session.status?`${session.status} · ${label} will follow`:`${label} will follow in order.`),action:canPause?"pause":null,actionLabel:"Pause queue"};
      if(session.queueHoldReason)return {tone:"warning",title:"Queue held",sub:session.deliveryStatus||`Waiting: ${session.queueHoldReason}.`};
      return null}
    async function queueMutate(path,options,errPrefix){$("actionError").textContent="";try{await api(path,options);renderedPayload="";await refresh();return true}catch(error){$("actionError").textContent=`${errPrefix}: ${error.message}`;return false}}
    function openQueueEditModal(sessionID,item){let dlg=$("queueEditModal");if(!dlg){dlg=document.createElement("dialog");dlg.id="queueEditModal";document.body.append(dlg)}
      dlg.replaceChildren();const head=document.createElement("div");head.className="queue-edit-head";const h=document.createElement("strong");h.textContent="Edit queued prompt";const x=document.createElement("button");x.type="button";x.className="control quiet";x.textContent="Cancel";x.onclick=()=>dlg.close();head.append(h,x);
      const body=document.createElement("div");body.className="queue-edit-body";const ta=document.createElement("textarea");ta.value=item.text||"";const foot=document.createElement("div");foot.className="queue-edit-foot";
      const cancel=document.createElement("button");cancel.type="button";cancel.className="control";cancel.textContent="Cancel";cancel.onclick=()=>dlg.close();
      const save=document.createElement("button");save.type="button";save.className="control primary";save.textContent="Save";
      save.onclick=async()=>{const t=ta.value.trim();if(!t)return;save.disabled=true;const ok=await queueMutate(`/api/v1/sessions/${sessionID}/queue/${item.id}`,{method:"PATCH",body:JSON.stringify({text:t})},"Couldn't edit queued prompt");save.disabled=false;if(ok)dlg.close()};
      foot.append(cancel,save);body.append(ta,foot);dlg.append(head,body);if(!dlg.open)dlg.showModal();ta.focus()}
    async function queueReorder(sessionID,ids){return queueMutate(`/api/v1/sessions/${sessionID}/queue/reorder`,{method:"POST",body:JSON.stringify({ids})},"Couldn't reorder queue")}
    async function queueRemove(sessionID,item,title){if(!confirm(`Remove “${title}” from the queue?\\n\\nThis won't stop the current task.`))return;await queueMutate(`/api/v1/sessions/${sessionID}/queue/${item.id}`,{method:"DELETE"},"Couldn't remove queued prompt")}
    async function queueMergeSelected(sessionID,items){const ids=items.map(i=>i.id).filter(id=>queueUIState.selected.has(id));if(ids.length<2)return;
      const ok=await queueMutate(`/api/v1/sessions/${sessionID}/queue/merge`,{method:"POST",body:JSON.stringify({ids})},"Couldn't merge queued items");
      if(ok){queueUIState.selected.clear();queueUIState.mode="browse"}}
    let activeQueueMenu=null;
    function closeQueueMenu(){if(activeQueueMenu){activeQueueMenu.remove();activeQueueMenu=null}}
    document.addEventListener("click",event=>{if(activeQueueMenu&&!activeQueueMenu.contains(event.target))closeQueueMenu()});
    document.addEventListener("keydown",event=>{if(event.key==="Escape")closeQueueMenu()});
    function queueList(session){const items=session.queued||[];if(!items.length||session.isCantripHome)return null;
      resetQueueModeIfSessionChanged(session.id);
      const liveIDs=new Set(items.map(i=>i.id));for(const id of [...queueUIState.selected])if(!liveIDs.has(id))queueUIState.selected.delete(id);for(const id of [...queueUIState.expanded])if(!liveIDs.has(id))queueUIState.expanded.delete(id);
      if(items.length<2&&queueUIState.mode!=="browse"){queueUIState.mode="browse";queueUIState.selected.clear()}
      const list=document.createElement("section");list.className="queue-list";
      const headBar=document.createElement("div"),head=document.createElement("h3"),headActs=document.createElement("div");headBar.className="queue-headbar";head.id=`queue-${session.id}`;
      head.textContent=queueUIState.mode==="selecting"?"Select to merge":queueUIState.mode==="reordering"?"Reorder queue":`Queue · ${items.length}`;
      list.setAttribute("aria-labelledby",head.id);headActs.className="queue-headbar-actions";
      if(queueUIState.mode!=="browse"){const done=document.createElement("button");done.type="button";done.className="control quiet";done.textContent=queueUIState.mode==="reordering"?"Done":"Cancel";done.onclick=()=>{queueUIState.mode="browse";queueUIState.selected.clear();renderedPayload="";render(session)};headActs.append(done)}
      else if(items.length>=2){if(session.supportsQueueMerge){const sel=document.createElement("button");sel.type="button";sel.className="control quiet";sel.textContent="Select";sel.onclick=()=>{queueUIState.mode="selecting";queueUIState.selected.clear();renderedPayload="";render(session)};headActs.append(sel)}
        if(session.supportsQueueReorder){const reo=document.createElement("button");reo.type="button";reo.className="control quiet";reo.textContent="Reorder";reo.onclick=()=>{queueUIState.mode="reordering";renderedPayload="";render(session)};headActs.append(reo)}}
      headBar.append(head,headActs);list.append(headBar);
      const spec=queueBannerSpec(session);
      if(spec){const ban=document.createElement("div"),main=document.createElement("div"),bt=document.createElement("div"),bs=document.createElement("div");ban.className=`queue-banner ${spec.tone}`;main.className="queue-banner-main";bt.className="queue-banner-title";bt.textContent=spec.title;bs.className="queue-banner-sub";bs.textContent=spec.sub||"";main.append(bt);if(spec.sub)main.append(bs);ban.append(main);
        if(spec.action){const ab=document.createElement("button");ab.type="button";ab.className=`control${spec.action==="resume"?" primary":""}`;ab.textContent=spec.actionLabel;ab.onclick=()=>action(spec.action==="resume"?"resumeQueue":"pauseQueue");ban.append(ab)}
        if(spec.waitTitles?.length>1){const det=document.createElement("details"),sum=document.createElement("summary"),ul=document.createElement("ul");det.className="queue-waits-detail";sum.textContent=`View ${spec.waitTitles.length} active waits`;for(const wt of spec.waitTitles){const li=document.createElement("li");li.textContent=wt;ul.append(li)}det.append(sum,ul);ban.append(det)}
        list.append(ban)}
      const reason=session.supportsChildTabs?session.childTabsUnavailableReason:null;if(reason){const note=document.createElement("p");note.className="queue-note";note.textContent=reason;list.append(note)}
      const cards=document.createElement("div");cards.className="queue-cards";
      items.forEach((item,index)=>{const summary=queueItemSummary(item),forkOk=queueForkEligible(session,item,summary),pillInfo=queuePills(session,item,summary,index),isOpen=queueUIState.mode==="browse"&&queueUIState.expanded.has(item.id),isSel=queueUIState.selected.has(item.id);
        const card=document.createElement("article");card.className=`queue-card${isOpen?" open":""}${isSel?" selected":""}`;card.dataset.queueId=item.id;
        if(queueUIState.mode==="reordering"&&session.supportsQueueReorder){card.draggable=true;
          card.addEventListener("dragstart",e=>{queueUIState.dragID=item.id;card.classList.add("dragging");e.dataTransfer?.setData("text/plain",item.id)});
          card.addEventListener("dragend",()=>{queueUIState.dragID=null;card.classList.remove("dragging")});
          card.addEventListener("dragover",e=>{e.preventDefault();card.classList.add("drag-over")});
          card.addEventListener("dragleave",()=>card.classList.remove("drag-over"));
          card.addEventListener("drop",async e=>{e.preventDefault();card.classList.remove("drag-over");const from=queueUIState.dragID;if(!from||from===item.id)return;const ids=items.map(i=>i.id),fi=ids.indexOf(from),ti=ids.indexOf(item.id);if(fi<0||ti<0)return;ids.splice(fi,1);ids.splice(ti,0,from);await queueReorder(session.id,ids)})}
        const top=document.createElement("div");top.className="queue-card-top";
        if(queueUIState.mode==="selecting"){const cb=document.createElement("input");cb.type="checkbox";cb.className="queue-select-box";cb.checked=isSel;cb.setAttribute("aria-label",`Select #${index+1} for merge`);cb.onchange=()=>{if(cb.checked)queueUIState.selected.add(item.id);else queueUIState.selected.delete(item.id);renderedPayload="";render(session)};top.append(cb)}
        else if(queueUIState.mode==="reordering"){const grip=document.createElement("span");grip.className="queue-drag-handle";grip.setAttribute("aria-hidden","true");grip.textContent="⋮⋮";top.append(grip)}
        const ord=document.createElement("span");ord.className=`queue-ordinal${index===0?" first":""}`;ord.textContent=`#${index+1}`;top.append(ord);
        const mainBtn=document.createElement("button");mainBtn.type="button";mainBtn.className="queue-card-main";
        const titleEl=document.createElement("span");titleEl.className="queue-card-title";titleEl.textContent=summary.title;mainBtn.append(titleEl);
        if(pillInfo.visible.length){const pr=document.createElement("span");pr.className="queue-pills";for(const p of pillInfo.visible){const el=document.createElement("span");el.className=`queue-pill ${p.tone}`;el.textContent=p.label;pr.append(el)}if(pillInfo.overflow>0){const ov=document.createElement("span");ov.className="queue-pill";ov.textContent=`+${pillInfo.overflow}`;pr.append(ov)}mainBtn.append(pr)}
        if(!isOpen&&queueUIState.mode==="browse"&&summary.excerpt){const ex=document.createElement("span");ex.className="queue-card-excerpt";ex.textContent=summary.excerpt;mainBtn.append(ex)}
        mainBtn.onclick=()=>{if(queueUIState.mode==="selecting"){if(queueUIState.selected.has(item.id))queueUIState.selected.delete(item.id);else queueUIState.selected.add(item.id);renderedPayload="";render(session)}else if(queueUIState.mode==="browse"){if(queueUIState.expanded.has(item.id))queueUIState.expanded.delete(item.id);else queueUIState.expanded.add(item.id);renderedPayload="";render(session)}};
        top.append(mainBtn);
        const ctrls=document.createElement("div");ctrls.className="queue-card-controls";
        if(queueUIState.mode==="reordering"&&session.supportsQueueReorder){const up=document.createElement("button");up.type="button";up.className="control quiet";up.textContent="↑";up.disabled=index===0;up.setAttribute("aria-label",`Move #${index+1} earlier`);up.onclick=()=>{const ids=items.map(i=>i.id);[ids[index-1],ids[index]]=[ids[index],ids[index-1]];queueReorder(session.id,ids)};
          const dn=document.createElement("button");dn.type="button";dn.className="control quiet";dn.textContent="↓";dn.disabled=index===items.length-1;dn.setAttribute("aria-label",`Move #${index+1} later`);dn.onclick=()=>{const ids=items.map(i=>i.id);[ids[index+1],ids[index]]=[ids[index],ids[index+1]];queueReorder(session.id,ids)};ctrls.append(up,dn)}
        else if(queueUIState.mode==="browse"){const mw=document.createElement("div");mw.className="queue-menu-wrap";const mb=document.createElement("button");mb.type="button";mb.className="control quiet queue-menu-btn";mb.textContent="⋯";mb.setAttribute("aria-label",`Actions for #${index+1}, ${summary.title}`);
          mb.onclick=e=>{e.stopPropagation();const wasOpen=activeQueueMenu&&mw.contains(activeQueueMenu);closeQueueMenu();if(wasOpen)return;const menu=document.createElement("div");menu.className="queue-menu";menu.setAttribute("role","menu");
            const add=(label,fn,cls="")=>{const b=document.createElement("button");b.type="button";if(cls)b.className=cls;b.textContent=label;b.onclick=ev=>{ev.stopPropagation();closeQueueMenu();fn()};menu.append(b)};
            if(session.supportsQueueSendNow)add("Send now",()=>queueAction(session.id,item,"send",mb));
            if(forkOk)add("Run in child tab",()=>queueAction(session.id,item,"fork",mb));
            if(session.supportsQueueEdit)add("Edit prompt…",()=>openQueueEditModal(session.id,item));
            if(session.supportsQueueReorder&&items.length>=2){if(index>0){add("Move to top",()=>{const ids=items.map(i=>i.id);ids.splice(index,1);ids.unshift(item.id);queueReorder(session.id,ids)});add("Move earlier",()=>{const ids=items.map(i=>i.id);[ids[index-1],ids[index]]=[ids[index],ids[index-1]];queueReorder(session.id,ids)})}
              if(index<items.length-1){add("Move later",()=>{const ids=items.map(i=>i.id);[ids[index+1],ids[index]]=[ids[index],ids[index+1]];queueReorder(session.id,ids)});add("Move to bottom",()=>{const ids=items.map(i=>i.id);ids.splice(index,1);ids.push(item.id);queueReorder(session.id,ids)})}}
            if(session.supportsQueueMerge&&items.length>=2)add("Merge with others…",()=>{queueUIState.mode="selecting";queueUIState.selected=new Set([item.id]);renderedPayload="";render(session)});
            if(session.supportsQueueRemoval)add("Remove…",()=>queueRemove(session.id,item,summary.title),"destructive");
            mw.append(menu);activeQueueMenu=menu};
          mw.append(mb);ctrls.append(mw)}
        top.append(ctrls);card.append(top);
        if(isOpen){const body=document.createElement("div");body.className="queue-card-body";
          if(summary.isHandoff){const m=document.createElement("p");m.className="queue-card-meta";m.textContent="From Cantrip Home";body.append(m)}
          if(summary.deps.length){const d=document.createElement("p");d.className="queue-card-meta warn";d.textContent=`Depends on: ${summary.deps.join("; ")}`;body.append(d)}
          if(item.plan?.reason){const pr=document.createElement("p");pr.className="queue-card-meta";pr.textContent=item.plan.reason;body.append(pr)}
          const full=document.createElement("p");full.className="queue-card-full";full.textContent=summary.plain;body.append(full);
          if(session.supportsQueueSendNow||forkOk){const foot=document.createElement("div");foot.className="queue-card-footer";
            if(session.supportsQueueSendNow){const s=document.createElement("button");s.type="button";s.className="control primary";s.textContent="Send now";s.onclick=()=>queueAction(session.id,item,"send",s);foot.append(s)}
            if(forkOk){const f=document.createElement("button");f.type="button";f.className="control";f.textContent="Run in child tab";f.onclick=()=>queueAction(session.id,item,"fork",f);foot.append(f)}
            body.append(foot)}
          card.append(body)}
        cards.append(card)});
      list.append(cards);
      if(queueUIState.mode==="selecting"){const bar=document.createElement("div"),st=document.createElement("strong"),sp=document.createElement("span"),clr=document.createElement("button"),mg=document.createElement("button");
        bar.className="queue-merge-bar";const n=items.filter(i=>queueUIState.selected.has(i.id)).length;st.textContent=n?`${n} selected`:"Select 2+ items";sp.className="grow";
        clr.type="button";clr.className="control quiet";clr.textContent="Clear";clr.disabled=n===0;clr.onclick=()=>{queueUIState.selected.clear();renderedPayload="";render(session)};
        mg.type="button";mg.className="control primary";mg.textContent=n>=2?`Merge ${n}`:"Merge";mg.disabled=n<2;mg.onclick=()=>queueMergeSelected(session.id,items);
        bar.append(st,sp,clr,mg);list.append(bar)}
      return list}
    function openSteerModal(session){let dlg=$("steerModal");if(!dlg){dlg=document.createElement("dialog");dlg.id="steerModal";document.body.append(dlg)}
      dlg.replaceChildren();const head=document.createElement("div");head.className="queue-edit-head";const h=document.createElement("strong");h.textContent=`Steer “${session.title||"Tab"}”`;const x=document.createElement("button");x.type="button";x.className="control quiet";x.textContent="Cancel";x.onclick=()=>dlg.close();head.append(h,x);
      const body=document.createElement("div");body.className="queue-edit-body";const hint=document.createElement("p");hint.className="queue-note";hint.textContent="The agent reads this at its next step, without losing work in progress. The tab shows when it was read.";
      const ta=document.createElement("textarea");ta.placeholder="Give the running turn a steering note…";const foot=document.createElement("div");foot.className="queue-edit-foot";
      const cancel=document.createElement("button");cancel.type="button";cancel.className="control";cancel.textContent="Cancel";cancel.onclick=()=>dlg.close();
      const send=document.createElement("button");send.type="button";send.className="control primary";send.textContent="Inject";
      send.onclick=async()=>{const msg=ta.value.trim();if(!msg)return;send.disabled=true;const ok=await queueMutate(`/api/v1/sessions/${session.id}/steer`,{method:"POST",body:JSON.stringify({message:msg})},"Couldn't steer tab");send.disabled=false;if(ok)dlg.close()};
      foot.append(cancel,send);body.append(hint,ta,foot);dlg.append(head,body);if(!dlg.open)dlg.showModal();ta.focus()}
    function tabControlBar(session){if(!session)return null;const isPaused=session.tabPaused===true,isSteered=Boolean(session.isStreaming&&session.steeredNote);
      const canSteer=Boolean(session.isStreaming&&session.supportsTabSteering),canPause=Boolean(session.isStreaming&&session.supportsCleanPause),canResume=Boolean(isPaused&&session.supportsCleanPause);
      if(!isPaused&&!isSteered&&!canSteer&&!canPause)return null;
      const bar=document.createElement("div");bar.className="tab-ctrl-bar";bar.setAttribute("role","region");bar.setAttribute("aria-label","Live tab controls");
      if(isPaused){const p=document.createElement("span");p.className="tab-ctrl-pill paused";p.textContent=session.tabPausedReason?`⏸ Paused · ${session.tabPausedReason}`:"⏸ Paused";bar.append(p)}
      else if(isSteered){const p=document.createElement("span");p.className="tab-ctrl-pill steered";p.textContent=`↪ Steered · ${queueShort(session.steeredNote,56)}`;bar.append(p)}
      const sp=document.createElement("span");sp.className="grow";bar.append(sp);
      if(canResume){const r=document.createElement("button");r.type="button";r.className="control primary";r.textContent="Resume";r.onclick=()=>queueMutate(`/api/v1/sessions/${session.id}/resumeTab`,{method:"POST"},"Couldn't resume tab");bar.append(r)}
      const compact=(typeof window!=="undefined"&&(window.innerWidth||800)<=560);
      if(compact&&canSteer&&canPause){const mw=document.createElement("div");mw.className="queue-menu-wrap";const mb=document.createElement("button");mb.type="button";mb.className="control";mb.textContent="Run controls ▾";mb.setAttribute("aria-label","Run controls: Steer or Clean Pause");
        mb.onclick=e=>{e.stopPropagation();const wasOpen=activeQueueMenu&&mw.contains(activeQueueMenu);closeQueueMenu();if(wasOpen)return;const menu=document.createElement("div");menu.className="queue-menu";menu.setAttribute("role","menu");
          const s=document.createElement("button");s.type="button";s.textContent="Steer…";s.onclick=()=>{closeQueueMenu();openSteerModal(session)};
          const p=document.createElement("button");p.type="button";p.textContent="Clean Pause";p.onclick=()=>{closeQueueMenu();if(confirm("Checkpoint current work and pause queued work?"))queueMutate(`/api/v1/sessions/${session.id}/pause`,{method:"POST"},"Couldn't pause tab")};
          menu.append(s,p);mw.append(menu);activeQueueMenu=menu};mw.append(mb);bar.append(mw)}
      else{if(canSteer){const s=document.createElement("button");s.type="button";s.className="control";s.textContent="Steer…";s.onclick=()=>openSteerModal(session);bar.append(s)}
        if(canPause){const p=document.createElement("button");p.type="button";p.className="control";p.textContent="Clean Pause";p.onclick=()=>{if(confirm("Checkpoint current work and pause queued work?"))queueMutate(`/api/v1/sessions/${session.id}/pause`,{method:"POST"},"Couldn't pause tab")};bar.append(p)}}
      return bar}
    const actionCardNotes=new Map();
    async function actionCardApprove(card,button,confirmOnMac){button.disabled=true;actionCardNotes.delete(card.id);
      try{await api(`/api/v1/actions/${card.id}/approve`,{method:"POST",body:JSON.stringify({revision:card.revision,payloadDigest:card.payloadDigest,approvalNonce:card.approvalNonce||"",executor:"Cantrip Web",...(confirmOnMac?{confirm:"mac"}:{})})})}
      catch(error){actionCardNotes.set(card.id,error.message)}
      button.disabled=false;renderedPayload="";if(typeof drawApprovals==="function")drawApprovals();await refresh()}
    function actionBrokerCard(card){const box=document.createElement("section");box.className=`muse-card ${card.state}`;box.setAttribute("role","group");box.setAttribute("aria-label",card.headline||card.title);
      const label=document.createElement("span"),title=document.createElement("strong"),status=document.createElement("p");
      label.className="muse-label";label.textContent=`${card.verbTitle||"Action"} · ${card.state}`;
      title.textContent=card.headline||card.title;box.append(label,title);
      if((card.previewLines||[]).length){const pre=document.createElement("pre");pre.className="muse-text";pre.textContent=card.previewLines.join("\\n");box.append(pre)}
      if(card.privacyNotice&&card.state!=="succeeded"&&card.state!=="cancelled"){const warn=document.createElement("p");warn.className="queue-card-meta warn";warn.textContent=card.privacyNotice;box.append(warn)}
      status.className="muse-status";status.textContent=card.statusLine||"";box.append(status);
      const refused=actionCardNotes.get(card.id),note=refused||card.confirmation;
      if((card.actions||[]).includes("approve")&&note){const p=document.createElement("p");p.className=`queue-card-meta${refused?" warn":""}`;p.setAttribute("role","status");p.textContent=note;box.append(p);
        if(refused){const ask=document.createElement("button");ask.type="button";ask.className="control";ask.textContent="Ask on the Mac Instead";ask.onclick=()=>actionCardApprove(card,ask,true);box.append(ask)}}
      if((card.actions||[]).includes("approve")&&card.cancelNote){const p=document.createElement("p");p.className="queue-card-meta";p.textContent=card.cancelNote;box.append(p)}
      if((card.actions||[]).includes("approve")){const row=document.createElement("div");row.className="muse-actions";
        const app=document.createElement("button"),ed=document.createElement("button"),can=document.createElement("button");
        app.type=ed.type=can.type="button";app.className="control primary";app.textContent=card.state==="held"?"Approve anyway":"Approve";
        app.onclick=async()=>{if((card.requiresConfirm||card.state==="held")&&!confirm(`Confirm: ${card.headline}?\\n\\n${card.privacyNotice||card.riskLabel||""}`))return;
          await actionCardApprove(card,app)};
        ed.className="control";ed.textContent="Edit";ed.onclick=()=>openActionBrokerEditor(card);
        can.className="control quiet";can.textContent="Cancel";can.onclick=()=>queueMutate(`/api/v1/actions/${card.id}/cancel`,{method:"POST",body:"{}"},"Cancel failed");
        row.append(...((card.actions||[]).includes("edit")?[app,ed,can]:[app,can]));box.append(row)}
      return box}
    function openActionBrokerEditor(card){const dlg=document.createElement("dialog");dlg.className="muse-editor";
      const h=document.createElement("h2");h.textContent=`Edit: ${card.verbTitle||"Action"}`;
      const ta=document.createElement("textarea");ta.rows=10;ta.value=JSON.stringify(card.payload||{},null,2);
      const row=document.createElement("div");row.className="muse-actions";
      const save=document.createElement("button"),cancel=document.createElement("button");
      save.type=cancel.type="button";save.className="control primary";save.textContent="Save";cancel.className="control quiet";cancel.textContent="Cancel";
      save.onclick=async()=>{try{const payload=JSON.parse(ta.value);save.disabled=true;const ok=await queueMutate(`/api/v1/actions/${card.id}/edit`,{method:"POST",body:JSON.stringify({payload})},"Edit failed");save.disabled=false;if(ok)dlg.close()}catch(e){$("actionError").textContent=`Invalid JSON: ${e.message}`}};
      cancel.onclick=()=>dlg.close();dlg.addEventListener("close",()=>dlg.remove());
      row.append(save,cancel);dlg.append(h,ta,row);document.body.append(dlg);dlg.showModal();ta.focus()}
    function imageCompareBlock(b){if(!b.beforeImageID||!b.afterImageID)return null;
      const wrap=document.createElement("div");wrap.className="cd-compare";
      const head=document.createElement("div");head.className="cd-compare-head";
      const ttl=document.createElement("strong");ttl.textContent=b.title||"Visual comparison";
      const compact=(typeof window!=="undefined"&&(window.innerWidth||800)<=560);
      const modes=compact?[["before","Before"],["after","After"],["compare","Compare"]]:[["side","Side-by-side"],["compare","Slider"]];
      let mode=compact?"compare":"side";
      const seg=document.createElement("div");seg.className="queue-headbar-actions";seg.setAttribute("role","tablist");
      const btns=new Map();
      const body=document.createElement("div");
      const draw=()=>{body.replaceChildren();
        for(const [k,el] of btns){el.className=`control${mode===k?" primary":" quiet"}`;el.setAttribute("aria-selected",mode===k?"true":"false")}
        const bLbl=b.beforeLabel||"Before",aLbl=b.afterLabel||"After";
        if(mode==="side"){const grid=document.createElement("div");grid.className="cd-compare-grid";
          for(const [id,lbl] of [[b.beforeImageID,bLbl],[b.afterImageID,aLbl]]){
            const pane=document.createElement("div");pane.className="cd-compare-pane";
            const cap=document.createElement("span");cap.className="cd-compare-label";cap.textContent=lbl;
            const img=document.createElement("img");img.alt=lbl;img.decoding="async";loadLinkPreviewImage(id,img);
            pane.append(cap,img);grid.append(pane)}body.append(grid)}
        else if(mode==="before"||mode==="after"){const pane=document.createElement("div");pane.className="cd-compare-pane";
          const lbl=mode==="before"?bLbl:aLbl,id=mode==="before"?b.beforeImageID:b.afterImageID;
          const cap=document.createElement("span");cap.className="cd-compare-label";cap.textContent=lbl;
          const img=document.createElement("img");img.alt=lbl;img.decoding="async";loadLinkPreviewImage(id,img);
          pane.append(cap,img);body.append(pane)}
        else{const stage=document.createElement("div");stage.className="cd-compare-stage";
          const imgA=document.createElement("img");imgA.alt=aLbl;loadLinkPreviewImage(b.afterImageID,imgA);
          const ov=document.createElement("div");ov.className="cd-compare-overlay";ov.style.clipPath="inset(0 50% 0 0)";
          const imgB=document.createElement("img");imgB.alt=bLbl;loadLinkPreviewImage(b.beforeImageID,imgB);ov.append(imgB);
          stage.append(imgA,ov);
          const rng=document.createElement("input");rng.type="range";rng.min="5";rng.max="95";rng.value="50";rng.className="cd-compare-slider";
          rng.setAttribute("aria-label","Before and after reveal position");
          rng.oninput=()=>{ov.style.clipPath=`inset(0 ${100-Number(rng.value)}% 0 0)`};
          body.append(stage,rng)}};
      for(const [k,label] of modes){const btn=document.createElement("button");btn.type="button";btn.setAttribute("role","tab");btn.textContent=label;btn.onclick=()=>{mode=k;draw()};btns.set(k,btn);seg.append(btn)}
      head.append(ttl,seg);wrap.append(head,body);draw();return wrap}
    """
}
