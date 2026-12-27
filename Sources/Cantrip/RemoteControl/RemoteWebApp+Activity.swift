import Foundation

extension RemoteControlServer {
    static let webAppActivityStyles = """
    .msg-head{display:flex;align-items:center;gap:7px;margin-bottom:2px;font-size:12px}
    .msg-who{font-weight:600;color:var(--secondary)}
    .msg-clock{font-size:11.5px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .message.user .msg-clock{display:block;text-align:right;margin-top:3px}
    .activity-strip{position:relative;display:flex;align-items:center;gap:8px;width:100%;min-height:42px;margin:6px 0 2px;padding:8px 12px;border:1px solid var(--line);border-radius:10px;background:var(--surface);color:var(--text);font:inherit;text-align:left;cursor:pointer;overflow:hidden;transition:border-color .14s,background .14s}
    .activity-strip:hover{background:var(--surface-2)}
    .activity-strip.selected{border-color:color-mix(in srgb,var(--accent) 55%,transparent);background:var(--surface-2)}
    .activity-strip-glyph{flex:none;display:inline-flex;align-items:center;justify-content:center;width:16px;height:16px;font-size:13px;font-weight:700}
    .activity-strip-glyph.done{color:var(--green)}.activity-strip-glyph.failed{color:var(--red)}.activity-strip-glyph.input{color:var(--orange)}.activity-strip-glyph.running{color:var(--accent)}
    .activity-strip-label{flex:none;font-size:13px;font-weight:600}
    .activity-strip-sep{flex:none;color:var(--tertiary)}
    .activity-strip-summary{flex:1;min-width:0;display:flex;align-items:center;gap:5px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;font-size:12.5px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .activity-strip-summary .tone-active{color:var(--accent);font-weight:500}
    .activity-strip-summary .tone-warning{color:var(--orange);font-weight:500}
    .activity-strip-summary .tone-danger{color:var(--red);font-weight:500}
    .activity-strip-right{flex:none;display:inline-flex;align-items:center;gap:5px;font-size:12px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .activity-progress-track{position:absolute;left:0;right:0;bottom:0;height:2px;background:color-mix(in srgb,var(--text) 7%,transparent)}
    .activity-progress-bar{height:100%;background:linear-gradient(90deg,var(--accent),var(--green));transition:width .3s ease}
    @media (pointer:coarse){.activity-strip{min-height:48px}.insp-filter,.insp-link,.insp-head button,.insp-turn-bar button{min-height:44px;min-width:44px;display:inline-flex;align-items:center;justify-content:center}}
    .activity-inspector{position:fixed;top:0;right:0;bottom:0;z-index:20;width:min(380px,92vw);display:flex;flex-direction:column;background:var(--chrome,Canvas);border-left:1px solid var(--line);box-shadow:-6px 0 24px rgba(0,0,0,.18)}
    .activity-inspector.hidden{display:none}
    @media (min-width:960px){body.inspector-open #app{padding-right:380px}}
    @media (max-width:959px){.activity-inspector{top:auto;left:0;right:0;bottom:0;width:100%;height:min(76vh,620px);border-left:0;border-top:1px solid var(--line);border-radius:16px 16px 0 0;box-shadow:0 -8px 28px rgba(0,0,0,.28)}}
    .insp-head{display:flex;align-items:center;gap:6px;padding:12px 14px;border-bottom:1px solid var(--line)}
    .insp-tabs{display:inline-flex;align-items:center;gap:4px;padding:3px;border-radius:9px;background:var(--surface)}
    .insp-tab-btn{display:inline-flex;align-items:center;gap:5px;padding:5px 10px;border:0;border-radius:7px;background:transparent;color:var(--secondary);font:inherit;font-size:12.5px;font-weight:500;cursor:pointer}
    .insp-tab-btn.active{background:var(--surface-2);color:var(--text);font-weight:600;box-shadow:0 1px 2px rgba(0,0,0,.14)}
    .insp-tab-count{font-size:10.5px;padding:0 5px;border-radius:999px;background:color-mix(in srgb,var(--text) 10%,transparent);color:var(--secondary);font-variant-numeric:tabular-nums}
    .insp-tab-pill{display:inline-flex;align-items:center;gap:6px;padding:4px 10px;border-radius:8px;background:var(--surface-2);font-size:12.5px;font-weight:600}
    .reasoning-inline-wrap{margin:6px 0 2px;border:1px solid var(--line);border-radius:10px;background:var(--surface);overflow:hidden}
    .reasoning-inline-wrap .reasoning-chip{margin:0;border:0;border-radius:0;background:transparent}
    .reasoning-inline-body{padding:10px 12px 12px;border-top:1px solid var(--line);display:grid;gap:10px;user-select:text}
    .reasoning-inline-bar{display:flex;align-items:center;justify-content:flex-end;gap:10px;font-size:11.5px;color:var(--secondary)}
    .reasoning-inline-step{padding:8px 10px;border:1px solid var(--line);border-radius:8px;background:var(--surface-2);display:grid;gap:5px}
    .reasoning-inline-body.scrolls{max-height:min(70vh,600px);overflow:auto;overscroll-behavior:contain}
    .step-toggle{width:100%;padding:0;border:0;background:transparent;color:inherit;font:inherit;text-align:left;cursor:pointer;flex-wrap:wrap;align-items:baseline}
    .step-toggle:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:4px}
    .tool-chip{padding:0 6px;border-radius:999px;background:color-mix(in srgb,var(--text) 8%,transparent);color:var(--secondary);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:10.5px}
    .step-chevron{margin-left:auto;color:var(--secondary);font-size:11.5px;font-weight:600;white-space:nowrap}
    .step-error{color:var(--red);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11.5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .follow-jump{position:sticky;bottom:8px;justify-self:center;align-self:end;z-index:2;padding:6px 12px;border:0;border-radius:999px;background:var(--accent);color:#fff;font:inherit;font-size:12px;font-weight:600;cursor:pointer;box-shadow:0 2px 8px rgba(0,0,0,.25)}
    .follow-jump.hidden{display:none}
    .reasoning-chip{display:flex;align-items:center;gap:7px;width:100%;min-height:36px;margin:6px 0 2px;padding:7px 11px;border:1px solid var(--line);border-radius:9px;background:var(--surface);color:var(--text);font:inherit;text-align:left;cursor:pointer;transition:border-color .14s,background .14s}
    .reasoning-chip:hover{background:var(--surface-2)}
    .reasoning-chip.selected{border-color:color-mix(in srgb,var(--accent) 55%,transparent);background:var(--surface-2)}
    .reasoning-chip-glyph{flex:none;display:inline-flex;align-items:center;justify-content:center;width:15px;height:15px;font-size:12px;color:var(--secondary)}
    .reasoning-chip-label{flex:none;font-size:12.5px;font-weight:600}
    .reasoning-chip-summary{flex:1;min-width:0;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;font-size:12px;color:var(--secondary)}
    .reasoning-chip-right{flex:none;display:inline-flex;align-items:center;gap:4px;font-size:11.5px;color:var(--secondary)}
    .reasoning-chip-right .tone-live{color:var(--orange);font-weight:600}
    .insp-reasoning-turn{padding:12px;border:1px solid var(--line);border-radius:11px;background:var(--surface);display:grid;gap:10px}
    .insp-reasoning-turn.focused{border-color:color-mix(in srgb,var(--accent) 55%,transparent);background:var(--surface-2)}
    .insp-reasoning-head{display:flex;align-items:center;justify-content:space-between;gap:8px;padding-bottom:8px;border-bottom:1px solid var(--line);font-size:12px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .insp-reasoning-head strong{color:var(--text)}
    .insp-reasoning-steps{display:grid;gap:10px}
    .insp-reasoning-step-head{display:flex;align-items:baseline;gap:6px;font-size:13px;font-weight:600;color:var(--text)}
    .insp-reasoning-step-num{font-size:11.5px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .insp-reasoning-body{font-size:13px;line-height:1.55;color:var(--text);white-space:pre-wrap;overflow-wrap:anywhere;margin:0;user-select:text}
    @media (pointer:coarse){.reasoning-chip{min-height:44px}.insp-tab-btn{min-height:44px}.remote-sidebar .idle-toggle,.remote-sidebar .idle-toggle .section-toggle{min-height:44px}}
    .insp-live-dot{width:7px;height:7px;border-radius:999px;background:var(--orange)}
    .insp-head-spacer{flex:1}
    .insp-turn-bar{display:flex;align-items:center;gap:6px;padding:10px 14px 6px;font-size:12px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .insp-turn-bar strong{color:var(--text)}
    .insp-filters{display:flex;gap:6px;padding:4px 14px 10px;overflow-x:auto;border-bottom:1px solid var(--line)}
    .insp-filter{flex:none;padding:5px 10px;border:1px solid var(--line);border-radius:8px;background:var(--surface);color:var(--secondary);font:inherit;font-size:12px;font-weight:500;cursor:pointer;font-variant-numeric:tabular-nums}
    .insp-filter.active{border-color:color-mix(in srgb,var(--accent) 50%,transparent);background:var(--surface-2);color:var(--text);font-weight:600}
    .insp-body{flex:1;min-height:0;overflow:auto;padding:12px 14px;display:grid;gap:9px;align-content:start}
    .insp-card{padding:10px 11px;border:1px solid var(--line);border-radius:10px;background:var(--surface);display:grid;gap:5px;font-size:12.5px}
    .insp-card-head{display:flex;align-items:flex-start;gap:7px;min-width:0}
    .insp-card-title{flex:1;min-width:0;font-weight:600;line-height:1.3;overflow-wrap:anywhere}
    .insp-card-meta{display:flex;flex-wrap:wrap;gap:5px;font-size:11.5px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .insp-card-detail{font-size:12px;color:var(--secondary);white-space:pre-wrap;overflow-wrap:anywhere;margin:0}
    .insp-pill{flex:none;padding:2px 7px;border-radius:999px;font-size:11px;font-weight:600;font-variant-numeric:tabular-nums;border:1px solid var(--line);color:var(--secondary)}
    .insp-pill.passed,.insp-pill.complete{color:var(--green);border-color:color-mix(in srgb,var(--green) 38%,transparent)}
    .insp-pill.working{color:var(--orange);border-color:color-mix(in srgb,var(--orange) 38%,transparent)}
    .insp-pill.failed{color:var(--red);border-color:color-mix(in srgb,var(--red) 38%,transparent)}
    .insp-card-actions{display:flex;justify-content:flex-end;gap:8px}
    .insp-link{border:0;background:transparent;color:var(--accent);font:inherit;font-size:12px;font-weight:600;cursor:pointer;padding:2px 4px}
    .insp-log{margin:4px 0 0;padding:8px;border-radius:7px;background:color-mix(in srgb,var(--text) 6%,transparent);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11px;line-height:1.4;max-height:190px;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere}
    .insp-resolved{padding:8px 10px;border:1px solid var(--line);border-radius:10px;background:var(--surface);font-size:12px;color:var(--secondary)}
    .insp-resolved summary{cursor:pointer;font-weight:500}
    .insp-resolved-list{margin-top:8px;display:grid;gap:7px}
    .insp-agent-run{display:flex;align-items:center;gap:6px;padding-top:6px;border-top:1px solid var(--line);font-size:11.5px;color:var(--secondary);font-variant-numeric:tabular-nums}
    .insp-approvals{display:grid;gap:8px}.insp-approvals h3{margin:0;font-size:12px;font-weight:600;color:var(--secondary)}.insp-approval{display:grid;gap:4px;outline-offset:2px}.insp-approval .muse-text{max-height:none}
    .insp-count{display:inline-block;min-width:18px;margin-left:6px;padding:1px 5px;border-radius:999px;background:var(--orange);color:#000;font-size:11px;font-weight:700;text-align:center}
    .insp-term-bar{display:flex;align-items:center;gap:6px;padding:8px 14px;border-bottom:1px solid var(--line);font-size:12px;color:var(--secondary)}
    .insp-term-bar code{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .insp-term-out{flex:1;min-height:140px;margin:0;padding:12px 14px;overflow:auto;background:color-mix(in srgb,var(--text) 5%,transparent);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11.5px;line-height:1.45;white-space:pre-wrap;overflow-wrap:anywhere}
    .insp-term-form{display:flex;align-items:center;gap:6px;padding:8px 12px;border-top:1px solid var(--line)}
    .insp-term-form input{flex:1;min-width:0;min-height:36px;padding:6px 8px;border:1px solid var(--line);border-radius:7px;background:var(--surface);color:var(--text);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
    .remote-sidebar .idle-toggle{margin-top:4px;min-height:28px}.remote-sidebar .idle-toggle .section-toggle{text-transform:none;letter-spacing:0;font-size:11.5px;font-weight:600;color:var(--secondary)}
    """

    static let webAppActivityScript = """
    function isActiveSession(item){return item.id===selected||Boolean(item.isStreaming)||(item.pendingInputCount||0)>0||isSessionWaiting(item)||isSessionChecking(item)||(item.queuedCount||0)>0||(item.backgroundTaskCount||0)>0||item.isLocked===true}
    function partitionWebSessions(list){const activeIDs=new Set(list.filter(isActiveSession).map(i=>i.id));for(const i of list)if(activeIDs.has(i.id)&&i.parentID)activeIDs.add(i.parentID);const active=[],idle=[];for(const i of list)(activeIDs.has(i.id)?active:idle).push(i);return {active,idle}}
    function pushSidebarPartitioned(order,list,groupID){const {active,idle}=partitionWebSessions(list);for(const item of active)order.push({item});
      if(idle.length){order.push({idleGroup:{id:groupID,count:idle.length}});if(expandedIdleGroups.has(groupID))for(const item of idle)order.push({item})}}
    function idleGroupHeader(id){const header=document.createElement("div"),toggle=document.createElement("button"),name=document.createElement("span"),count=document.createElement("span");
      header.className="section-header idle-toggle";header.dataset.idleGroupId=id;toggle.type="button";toggle.className="section-toggle";name.className="section-name";count.className="section-count";toggle.append(name,count);header.append(toggle);
      toggle.onclick=()=>{if(expandedIdleGroups.has(id))expandedIdleGroups.delete(id);else expandedIdleGroups.add(id);renderSessions(sessionItems)};return header}
    function updateIdleGroupHeader(header,group){const open=expandedIdleGroups.has(group.id),toggle=header.children[0];
      setText(toggle.children[0],`${open?"▾":"▸"} Idle`);setText(toggle.children[1],`(${group.count})`);
      toggle.setAttribute("aria-expanded",String(open));toggle.setAttribute("aria-label",`Idle tabs, ${group.count}`)}
    let activityInspectorOpen=false,activityInspectorTab="activity",activityInspectorMessageID=null,activityInspectorFilter="timeline",activityFullDetails=true;
    const activityExpanded=new Set(),activityCollapsed=new Set(),inlineReasoningOpen=new Set(),activityReasoningCache=new Map(),activityReasoningRev=new Map(),activityReasoningInFlight=new Set(),activityStepCache=new Map(),activityStepInFlight=new Set();
    // Reasoning & Steps: a tool step's raw input/output stays behind its own Details (opened per step, kept while the page lives);
    // a failed one shows a one-line error. Same rules as CantripStepDetailPolicy (iOS/Mac) and Windows Gateway.
    const openWebSteps=new Set();
    function stepIOCollapses(kind){return kind==="step"||kind==="build"}
    function webStepErrorSummary(...texts){for(const text of texts){if(!text)continue;const lines=String(text).split(/\\r?\\n/).map(l=>l.trim()).filter(l=>l&&l!=="{"&&l!=="}");if(!lines.length)continue;
      const line=[...lines].reverse().find(l=>/error|fail|fatal|exception/i.test(l))||lines.at(-1);return line.length>160?`${line.slice(0,159)}…`:line}return null}
    // Opens on the newest step and follows new ones; scrolling more than 48px up stops following and shows Jump to latest,
    // which (or scrolling back down) re-pins. Opening a step's details keeps the reader's place. Same rules as CantripScrollFollowState.
    const WEB_FOLLOW_THRESHOLD=48,webFollowStates=new Map();
    function webFollowState(key){let st=webFollowStates.get(key);if(!st){st={following:true,top:0,keepPlace:false};webFollowStates.set(key,st);if(webFollowStates.size>200)webFollowStates.delete(webFollowStates.keys().next().value)}return st}
    function webFollowOnScroll(st,distanceFromBottom){st.following=distanceFromBottom<=WEB_FOLLOW_THRESHOLD;return st}
    function webFollowJump(st){st.following=true;st.keepPlace=false;return st}
    function webFollowKeepPlace(key){webFollowState(key).keepPlace=true}
    function attachWebFollow(el,key){if(!el)return null;const st=webFollowState(key),distance=()=>Math.max(0,(el.scrollHeight||0)-(el.clientHeight||0)-(el.scrollTop||0));
      const jump=document.createElement("button");jump.type="button";jump.className="follow-jump";jump.textContent="↓ Jump to latest";jump.setAttribute("aria-label","Jump to the latest step");
      const sync=()=>jump.classList.toggle("hidden",st.following);
      jump.onclick=()=>{webFollowJump(st);el.scrollTop=el.scrollHeight;st.top=el.scrollTop;sync()};el.append(jump);
      el.onscroll=()=>{webFollowOnScroll(st,distance());st.top=el.scrollTop;sync()};
      if(st.keepPlace){st.keepPlace=false;el.scrollTop=st.top;webFollowOnScroll(st,distance())}
      else if(st.following)el.scrollTop=el.scrollHeight;else el.scrollTop=st.top;
      st.top=el.scrollTop;sync();return st}
    function renderWebStepRow(ev,messageID,sessionID,followKey,refresh){const collapses=stepIOCollapses(ev.kind),stepKey=`${messageID}:${ev.id}`,open=!collapses||openWebSteps.has(stepKey);
      if(collapses&&(open||ev.state==="failed")&&ev.activityID&&ev.detailBytes&&sessionID)ensureWebStepLoaded(sessionID,messageID,ev,refresh);
      const sLoaded=ev.activityID?activityStepCache.get(`${messageID}:${ev.activityID}`):null;
      const inp=sLoaded?.input||ev.detail||"",out=sLoaded?.output||ev.logText||ev.fullOutput||"",toggles=collapses&&Boolean(inp||out||ev.detailBytes);
      const row=document.createElement("div");row.className="reasoning-inline-step";row.dataset.eventId=ev.id;
      const rh=document.createElement(toggles?"button":"div");rh.className="insp-card-head";
      if(toggles){rh.type="button";rh.classList.add("step-toggle");rh.setAttribute("aria-expanded",open?"true":"false");
        rh.onclick=()=>{if(openWebSteps.has(stepKey))openWebSteps.delete(stepKey);else openWebSteps.add(stepKey);webFollowKeepPlace(followKey);refresh()}}
      const rt=document.createElement("span");rt.className="insp-card-title";rt.textContent=ev.title;rh.append(rt);
      if(ev.toolName&&!String(ev.title||"").toLowerCase().includes(String(ev.toolName).toLowerCase())){const chip=document.createElement("span");chip.className="tool-chip";chip.textContent=ev.toolName;rh.append(chip)}
      const kind={step:"Step",build:"Build",consultation:"Consult",subagent:"Subagent",note:"Note"}[ev.kind]||"Step",dur=(isEventActive(ev)||((ev.finishedAt||0)-(ev.startedAt||0)>=1))?activityLiveDur(ev.startedAt,ev.finishedAt):"";
      const meta=document.createElement("span");meta.className="insp-card-meta";meta.textContent=[kind,isEventStopped(ev)?"Stopped":"",activityClock(ev.finishedAt||ev.startedAt||ev.timelineAt),dur].filter(Boolean).join(" · ");rh.append(meta);
      if(toggles){const chev=document.createElement("span");chev.className="step-chevron";chev.textContent=open?"Hide ⌄":ev.kind==="build"?"Log ›":"Details ›";rh.append(chev)}
      row.append(rh);
      if(!open&&ev.state==="failed"){const summary=webStepErrorSummary(out,ev.fullOutput);if(summary){const e=document.createElement("div");e.className="step-error";e.textContent=summary;row.append(e)}}
      if(open){if(inp){const pre=document.createElement("pre");pre.className="insp-log";pre.textContent=inp;row.append(pre)}if(out){const pre=document.createElement("pre");pre.className="insp-log";pre.textContent=out;row.append(pre)}}
      return row}
    function activityClock(sec){if(!sec||!Number.isFinite(sec))return "";return new Date(sec*1000).toLocaleTimeString([],{hour:"numeric",minute:"2-digit"})}
    function activityDuration(sec){if(sec==null||!Number.isFinite(sec)||sec<0)return "";const total=Math.floor(sec);if(total<60)return `0:${String(total).padStart(2,"0")}`;const m=Math.floor(total/60),s=total%60;if(m<60)return `${m}m ${String(s).padStart(2,"0")}s`;return `${Math.floor(m/60)}h ${m%60}m`}
    function activityLiveDur(start,end){if(!start||!Number.isFinite(start))return "";const stop=(end&&Number.isFinite(end))?end:Date.now()/1000;return activityDuration(Math.max(0,stop-start))}
    function foldWebConsultations(messages){const byOwner=new Map(),foldedIDs=new Set(),assistantIDs=new Set(messages.filter(isAssistantReply).map(m=>m.id));
      for(let i=0;i<messages.length;i++){const msg=messages[i];if(!(msg.role==="handoff"&&msg.handoffResult&&msg.handoffResult.kind==="ask"))continue;
        let owner=null;if(msg.activityOwnerMessageID&&assistantIDs.has(msg.activityOwnerMessageID))owner=msg.activityOwnerMessageID;
        else if(msg.threadID){const match=[...messages].reverse().find(m=>isAssistantReply(m)&&m.threadID===msg.threadID);if(match)owner=match.id}
        if(!owner){const prev=messages.slice(0,i).reverse().find(isAssistantReply),next=messages.slice(i+1).find(isAssistantReply);owner=prev?.id||next?.id||null}
        if(owner){if(!byOwner.has(owner))byOwner.set(owner,[]);byOwner.get(owner).push(msg.handoffResult);foldedIDs.add(msg.id)}}
      return {byOwner,foldedIDs}}
    function isEventActive(ev){return ["running","working","needsInput","queued","idle"].includes(ev.state)}
    function isEventStopped(ev){return ev.state==="stopped"||ev.state==="cancelled"}
    function webLiveReplyID(session){
      const last=session.isStreaming?session.messages?.findLast(isAssistantReply):null;
      return last?.completedAt==null?last?.id:null}
    function applyWebStatus(cached,payload){
      const next={...cached,isStreaming:Boolean(payload.isStreaming),status:payload.status??cached.status,queuedCount:Number(payload.queuedCount)||0};
      historyCache.set(cached.id,next);render(next);
      if(!payload.latestMessageID)return;
      const last=cached.messages?.at(-1);
      if(last?.id!==payload.latestMessageID||(typeof payload.latestTextLength==="number"&&payload.latestTextLength!==webTextLength(String(last?.text||"")))){
        markUnreconciledSSE(cached.id,payload.latestMessageID);refresh()}
      else if((payload.historyRevision&&payload.historyRevision!==cached.historyRevision)||payload.latestSeq>Math.max(cached.latestSeq||0,cached.liveProgressSeq||0)){
        markUnreconciledSSE(cached.id,cached.messages.findLast(isAssistantReply)?.id||last.id);refresh()}}
    function applyWebProgress(cached,eventName,payload){
      const seq=Number(payload.seq);
      if(seq&&seq<=Math.max(cached.latestSeq||0,cached.liveProgressSeq||0))return;
      const msgs=[...(cached.messages||[])],idx=msgs.findLastIndex(m=>m.id===payload.messageID);
      if(idx<0){if(!forceFullResync.has(cached.id)){forceFullResync.add(cached.id);refresh()}return}
      if(!isAssistantReply(msgs[idx])||msgs[idx].completedAt!=null)return;
      msgs[idx]=mergeWebProgress(msgs[idx],eventName,payload);
      const next={...cached,messages:msgs,isStreaming:true,status:payload.title||cached.status,liveProgressSeq:seq||cached.liveProgressSeq};
      historyCache.set(cached.id,next);
      if(!liveWebReply?.updateProgress?.(next,msgs[idx]))render(next,false,true)}
    // Keep the legacy fields and the chronological disclosure in sync, without discarding loaded details.
    function mergeWebProgress(message,type,p){
      const next={...message},events=[...(message.activityTimeline||[])],tail=events.at(-1);
      const at=Math.max(p.timestamp||0,tail?.timelineAt??message.createdAt??0);
      let update;
      if(type==="thinkingSummary"){
        const steps=[...(message.reasoning||[])],num=Math.max(1,Number(p.stepNumber)||1),i=steps.findLastIndex((s,j)=>(s.number??j+1)===num);
        const title=p.title||steps[i]?.title||"Thinking…";
        steps[i<0?steps.length:i]={text:"",timestamp:p.timestamp,...steps[i],number:num,title};
        next.reasoning=steps;next.reasoningBytes=Math.max(message.reasoningBytes||0,p.reasoningBytes||0);
        update={id:`reasoning:${num}`,kind:"reasoning",title,state:"completed",stepNumber:num}
      }else{
        const acts=[...(message.activities||[])],i=acts.findLastIndex(a=>a.id===p.id),old=acts[i];
        const title=p.title||old?.title||p.toolName||"Step",state=p.state||old?.state||"running",toolName=p.toolName||old?.toolName||"";
        const act={...old,id:p.id,title,toolName,state,startedAt:old?.startedAt??(state==="running"?p.timestamp:null),
          finishedAt:state==="running"?null:old?.finishedAt??p.timestamp};
        acts[i<0?acts.length:i]=act;next.activities=acts;
        const kind=message.builds?.some(b=>b.id===p.id)?"build":message.subagents?.some(s=>s.id===p.id)?"subagent":"step";
        update={id:`${kind}:${p.id}`,kind,activityID:p.id,title,toolName,state,detail:act.input,logText:act.output,detailBytes:act.detailBytes}
      }
      const index=events.findLastIndex(e=>e.id===update.id),old=events[index];
      if(old&&old.title===update.title&&old.state===update.state)return next;
      const ev=old?{...old,title:update.title,state:update.state}:{...update,startedAt:p.timestamp};
      if(!old||isEventActive(old)&&!isEventActive(ev)){
        if(index>=0)events.splice(index,1);
        ev.timelineAt=at;ev.sequence=(tail?.sequence||0)+1;events.push(ev)
      }else events[index]=ev;
      if(!isEventActive(ev)&&ev.finishedAt==null){ev.finishedAt=p.timestamp;
        if(ev.startedAt!=null&&ev.finishedAt!=null)ev.durationSeconds=Math.max(0,ev.finishedAt-ev.startedAt)}
      next.activityTimeline=events;return next}
    function buildWebTurnActivityModel(message,foldedConsults,session,isLive){
      const byID=new Map((message.activityTimeline||[]).map(e=>[e.id,{...e}]));
      const events=[...byID.values()],seen=new Set(byID.keys());let seq=events.reduce((m,e)=>Math.max(m,e.sequence||0),0)+1;
      const builds=Array.isArray(message.builds)?message.builds:[];
      for(const b of builds){const id=`build:${b.id}`;if(seen.has(id))continue;seen.add(id);
        events.push({id,kind:"build",title:b.title||"Build",detail:b.project||"",state:b.state||"succeeded",startedAt:b.startedAt,finishedAt:b.finishedAt,timelineAt:b.finishedAt||b.startedAt||message.createdAt||0,sequence:seq++,durationSeconds:b.duration,exitCode:b.exitCode,project:b.project,isTransfer:b.isTransfer,logText:b.logText,activityID:b.id})}
      if(!builds.length&&Array.isArray(message.cards)){
        for(const c of message.cards){if(c.type!=="build"&&c.type!=="transfer")continue;const id=`build:${c.id}`;if(seen.has(id))continue;seen.add(id);
          const hdr=(c.blocks||[]).find(b=>b.type==="header"),prog=(c.blocks||[]).find(b=>b.type==="progress");
          const sSec=prog?.startedAt?Date.parse(prog.startedAt)/1000:null,eSec=prog?.finishedAt?Date.parse(prog.finishedAt)/1000:null;
          const st=prog?.tone==="negative"?"failed":prog?.tone==="warning"?"stopped":eSec?"succeeded":"running";
          events.push({id,kind:"build",title:hdr?.title||c.source?.name||"Build",detail:prog?.detail||"",state:st,startedAt:sSec,finishedAt:eSec,timelineAt:eSec||sSec||message.createdAt||0,sequence:seq++,durationSeconds:(sSec&&eSec)?Math.max(0,eSec-sSec):null,isTransfer:c.type==="transfer"})}}
      const rSteps=Array.isArray(message.reasoning)&&message.reasoning.length?message.reasoning:(message.thinking?[{title:"Reasoning",text:message.thinking,number:1}]:[]);
      rSteps.forEach((st,idx)=>{const num=st.number||idx+1,id=`reasoning:${num}`;const existing=byID.get(id);
        if(existing){if(!existing.detail&&st.text)existing.detail=st.text;return}
        seen.add(id);events.push({id,kind:"reasoning",title:st.title||`Reasoning ${num}`,detail:st.text||"",state:(isLive&&idx===rSteps.length-1)?"running":"completed",startedAt:st.timestamp,finishedAt:st.timestamp,timelineAt:st.timestamp||message.createdAt||0,sequence:seq++,stepNumber:num});byID.set(id,events.at(-1))});
      const buildActIDs=new Set([...builds,...(message.subagents||[])].map(b=>b.id));
      for(const act of message.activities||[]){if(buildActIDs.has(act.id))continue;const id=`step:${act.id}`;if(seen.has(id))continue;seen.add(id);
        events.push({id,kind:"step",title:act.title||act.toolName||"Step",detail:act.input||"",state:act.state||"succeeded",startedAt:act.startedAt,finishedAt:act.finishedAt,timelineAt:act.finishedAt||act.startedAt||message.createdAt||0,sequence:seq++,durationSeconds:(act.startedAt&&act.finishedAt)?Math.max(0,act.finishedAt-act.startedAt):null,toolName:act.toolName,logText:act.output||"",activityID:act.id,detailBytes:act.detailBytes})}
      for(const sub of message.subagents||[]){const id=`subagent:${sub.id}`;if(seen.has(id))continue;seen.add(id);
        events.push({id,kind:"subagent",title:sub.name||sub.agentType||"Subagent",detail:sub.summary||sub.latestMessage||"",state:subagentActive(sub)?"running":sub.status==="failed"?"failed":sub.status==="cancelled"?"stopped":"completed",startedAt:sub.startedAt,finishedAt:sub.finishedAt,timelineAt:sub.finishedAt||sub.startedAt||message.createdAt||0,sequence:seq++,durationSeconds:(sub.startedAt&&sub.finishedAt)?Math.max(0,sub.finishedAt-sub.startedAt):null,activityID:sub.id})}
      for(const card of foldedConsults||[]){const id=`consult:${card.delegationID}`;const name=card.tabTitle||"Specialist Agent",done=!["working","needsInput"].includes(card.state),end=done?(card.finishedAt||card.updatedAt):null,out=(card.fullOutput||card.detail||"").trim();
        const existing=events.find(e=>e.id===id);if(existing){if(!existing.fullOutput&&out)existing.fullOutput=out;continue}
        seen.add(id);events.push({id,kind:"consultation",title:card.kind==="ask"?`Consulted @${name}`:name,detail:(card.summary||"").trim(),state:card.state||"completed",startedAt:card.startedAt,finishedAt:end,timelineAt:end||card.startedAt||message.createdAt||0,sequence:seq++,durationSeconds:(card.startedAt&&end)?Math.max(0,end-card.startedAt):null,agentName:name,delegationID:card.delegationID,tabID:card.tabID,isAsk:card.kind==="ask",fullOutput:out,rawCard:card})}
      events.sort((a,b)=>((a.timelineAt||0)-(b.timelineAt||0))||((a.sequence||0)-(b.sequence||0)));
      const text=(message.images?.length&&message.displayText)||message.text||"";let notesText="",noteCount=0;
      if(message.work&&message.work.noteBlocks>0&&!session.isLocalPrivate&&(isLive||message.work.hasAnswer)){const starts=replyBlockStarts(text),cut=message.work.noteBlocks<starts.length?starts[message.work.noteBlocks]:text.length;notesText=text.slice(0,cut).replace(/\\s+$/,"");noteCount=Math.max(1,message.work.notes||0)}
      const buildEvs=events.filter(e=>e.kind==="build"),consultEvs=events.filter(e=>e.kind==="consultation"),stepEvs=events.filter(e=>["step","subagent","reasoning","note"].includes(e.kind));
      const latestBuild=buildEvs.findLast?.(isEventActive)??buildEvs.at(-1)??null;
      const resolvedFailed=(latestBuild&&latestBuild.state==="succeeded")?buildEvs.filter(e=>e.id!==latestBuild.id&&e.state==="failed"):[];
      const running=Boolean(isLive)||events.some(isEventActive),needsInput=consultEvs.some(e=>e.state==="needsInput"),failed=(latestBuild?.state==="failed")||consultEvs.some(e=>e.state==="failed");
      return {messageID:message.id,sessionID:session.id,title:message.author||(session.isCantripHome?"Cantrip Home":"Cantrip"),createdAt:message.createdAt,completedAt:message.completedAt,isLive:Boolean(isLive),isRunning:running,needsInput,hasUnresolvedFailure:failed,timeline:events,builds:buildEvs,consultations:consultEvs,steps:stepEvs,latestBuild,resolvedFailed,notesText,noteCount,reasoningBytes:message.reasoningBytes||0,hasActivity:events.length>0||(message.reasoningBytes||0)>0||Boolean(notesText.trim()),totalItems:Math.max(events.length-resolvedFailed.length,noteCount)}}
    function standaloneConsultActivityModel(message,session){const card=message.handoffResult,name=card.tabTitle||"Specialist Agent",done=!["working","needsInput"].includes(card.state),end=done?(card.finishedAt||card.updatedAt):null,out=(card.fullOutput||card.detail||"").trim();
      const ev={id:`consult:${card.delegationID}`,kind:"consultation",title:card.kind==="ask"?`Consulted @${name}`:name,detail:(card.summary||"").trim(),state:card.state||"completed",startedAt:card.startedAt,finishedAt:end,timelineAt:end||card.startedAt||0,sequence:1,durationSeconds:(card.startedAt&&end)?Math.max(0,end-card.startedAt):null,agentName:name,delegationID:card.delegationID,tabID:card.tabID,isAsk:card.kind==="ask",fullOutput:out,rawCard:card};
      return {messageID:message.id,sessionID:session.id,title:`@${name}`,createdAt:card.startedAt,completedAt:end,isLive:card.state==="working",isRunning:card.state==="working",needsInput:card.state==="needsInput",hasUnresolvedFailure:card.state==="failed",timeline:[ev],builds:[],consultations:[ev],steps:[],latestBuild:null,resolvedFailed:[],notesText:"",noteCount:0,reasoningBytes:0,hasActivity:true,totalItems:1}}
    function activitySummaryParts(model){const parts=[],latest=model.timeline.at(-1);
      if(model.isLive&&latest?.title&&["step","subagent","reasoning"].includes(latest.kind))parts.push({text:latest.title,tone:latest.state==="failed"?"danger":"muted"});
      if(model.latestBuild){const dur=activityLiveDur(model.latestBuild.startedAt,model.latestBuild.finishedAt);parts.push({text:[model.latestBuild.title,dur].filter(Boolean).join(" "),tone:model.latestBuild.state==="failed"?"danger":isEventActive(model.latestBuild)?"active":"muted"})}
      if(model.consultations.length){const done=model.consultations.filter(e=>!isEventActive(e)).length,act=model.consultations.filter(isEventActive).length;
        if(done&&act){parts.push({text:`${done} ${done===1?"consult":"consults"} done`,tone:"muted"});parts.push({text:`${act} working`,tone:"warning"})}
        else if(act)parts.push({text:`${act} ${act===1?"consult":"consults"} working`,tone:"warning"});
        else parts.push({text:`${done} ${done===1?"consult":"consults"}`,tone:"muted"})}
      const toolSteps=model.timeline.filter(e=>e.kind==="step"||e.kind==="subagent").length,rSteps=model.timeline.filter(e=>e.kind==="reasoning").length;
      if(toolSteps)parts.push({text:`${toolSteps} ${toolSteps===1?"step":"steps"}`,tone:"muted"});
      else if(rSteps&&!parts.length){const lastR=model.timeline.findLast?.(e=>e.kind==="reasoning");parts.push({text:(model.isRunning&&lastR?.title)?lastR.title:`${rSteps} ${rSteps===1?"step":"steps"}`,tone:"muted"})}
      if(!parts.length&&model.noteCount)parts.push({text:`${model.noteCount} ${model.noteCount===1?"note":"notes"}`,tone:"muted"});
      if(!model.isRunning){const end=model.completedAt||Math.max(0,...model.timeline.map(e=>e.finishedAt||e.timelineAt||0));if(model.createdAt&&end-model.createdAt>=1)parts.push({text:activityDuration(end-model.createdAt),tone:"muted"});const clk=activityClock(end||model.createdAt);if(clk)parts.push({text:clk,tone:"muted"})}
      return parts}
    function renderWebActivityStrip(model){const wrap=document.createElement("div");wrap.className="reasoning-inline-wrap";
      const key=`act:${model.messageID}`,isOpen=inlineReasoningOpen.has(key),bodyID=`inline-activity-${model.messageID}`;
      const btn=document.createElement("button");btn.type="button";btn.className=`activity-strip${isOpen||(activityInspectorOpen&&activityInspectorMessageID===model.messageID)?" selected":""}`;btn.dataset.messageId=model.messageID;
      btn.setAttribute("aria-expanded",isOpen?"true":"false");btn.setAttribute("aria-controls",bodyID);
      const glyph=document.createElement("span");glyph.className=`activity-strip-glyph ${model.isRunning?"running":model.needsInput?"input":model.hasUnresolvedFailure?"failed":"done"}`;
      if(model.isRunning){const sp=document.createElement("span");sp.className="spinner";glyph.append(sp)}else glyph.textContent=model.needsInput?"?":model.hasUnresolvedFailure?"×":"✓";
      const lbl=document.createElement("span");lbl.className="activity-strip-label";lbl.textContent="Activity";
      btn.append(glyph,lbl);
      const sep=document.createElement("span");sep.className="activity-strip-sep";sep.textContent="·";
      const sum=document.createElement("span");sum.className="activity-strip-summary";btn.append(sep,sum);
      const right=document.createElement("span");right.className="activity-strip-right";
      const cnt=document.createElement("span");right.append(cnt);
      const updateSummary=()=>{const parts=activitySummaryParts(model);sum.replaceChildren();sep.hidden=sum.hidden=!parts.length;
        parts.forEach((p,idx)=>{if(idx>0){const dot=document.createElement("span");dot.textContent="·";dot.className="activity-strip-sep";sum.append(dot)}const t=document.createElement("span");t.className=`tone-${p.tone}`;t.textContent=p.text;sum.append(t)});
        cnt.textContent=model.totalItems?`${model.totalItems} ${model.totalItems===1?"item":"items"}`:"";
        btn.setAttribute("aria-label",`Activity: ${parts.map(p=>p.text).join(", ")}`)};
      updateSummary();
      const chev=document.createElement("span");chev.textContent=isOpen?"⌄":"›";right.append(chev);btn.append(right);
      if(model.isRunning&&!isOpen){const track=document.createElement("div");track.className="activity-progress-track";const bar=document.createElement("div");bar.className="activity-progress-bar";bar.style.width="58%";track.append(bar);btn.append(track)}
      const body=document.createElement("div");body.id=bodyID;body.className=`reasoning-inline-body scrolls${isOpen?"":" hidden"}`;
      const fillActivityBody=()=>{body.replaceChildren();const bar=document.createElement("div");bar.className="reasoning-inline-bar";
        const inspBtn=document.createElement("button");inspBtn.type="button";inspBtn.className="insp-link";inspBtn.textContent="Open in Inspector";inspBtn.onclick=()=>openActivityInspector(model.messageID);bar.append(inspBtn);body.append(bar);
        const hiddenFailed=new Set(model.resolvedFailed.map(e=>e.id));
        const refresh=()=>{if(inlineReasoningOpen.has(key))fillActivityBody()};
        for(const ev of model.timeline){if(hiddenFailed.has(ev.id))continue;body.append(renderWebStepRow(ev,model.messageID,model.sessionID,`follow:${key}`,refresh))}
        attachWebFollow(body,`follow:${key}`)};
      if(isOpen)fillActivityBody();
      wrap.updateActivity=next=>{model=next;updateSummary();if(inlineReasoningOpen.has(key))fillActivityBody()};
      btn.onclick=()=>{if(inlineReasoningOpen.has(key)){inlineReasoningOpen.delete(key);body.classList.add("hidden");btn.setAttribute("aria-expanded","false");chev.textContent="›";btn.classList.remove("selected")}
        else{inlineReasoningOpen.add(key);body.classList.remove("hidden");btn.setAttribute("aria-expanded","true");chev.textContent="⌄";btn.classList.add("selected");fillActivityBody()}};
      wrap.append(btn,body);return wrap}
    function webInlineReasoningSteps(message){const raw=Array.isArray(message.reasoning)?message.reasoning.filter(s=>(s.title||"").trim()||(s.text||"").trim()):[];if(raw.length)return raw;const t=(message.thinking||"").trim();if(t)return [{title:"Reasoning",text:t,number:1}];if(Array.isArray(message.activityTimeline)){const fromT=message.activityTimeline.filter(e=>e.kind==="reasoning"&&((e.title||"").trim()||(e.detail||"").trim())).map((e,i)=>({title:e.title||`Reasoning ${i+1}`,text:e.detail||"",number:e.stepNumber||i+1}));if(fromT.length)return fromT}return []}
    function webHasReasoning(message){if(!isAssistantReply(message))return false;return (message.reasoningBytes||0)>0||webInlineReasoningSteps(message).length>0}
    function webMergedReasoning(inlineSteps,loadedSteps){if(!Array.isArray(loadedSteps)||!loadedSteps.length)return inlineSteps;
      const byNum=new Map(loadedSteps.map((s,i)=>[s.number||i+1,s]));
      const merged=inlineSteps.map((s,i)=>{const old=byNum.get(s.number||i+1);return !old||(s.text||"").trim()?s:{...old,title:s.title||old.title}});
      return merged.length>=loadedSteps.length?merged:loadedSteps}
    function webReasoningSummary(message,isLive){const steps=webInlineReasoningSteps(message);if(isLive){
      const latest=message.activityTimeline?.at(-1);if(latest?.title&&["step","subagent","reasoning"].includes(latest.kind))return latest.title;
      const last=steps.findLast(s=>(s.title||"").trim());if(last)return last.title.trim()}const count=Math.max(steps.length,(message.reasoningBytes||0)>0?1:0);if(count===1&&(steps[0]?.title||"").trim()&&steps[0].title.trim().toLowerCase()!=="reasoning")return steps[0].title.trim();return `${count} ${count===1?"step":"steps"}`}
    function webReasoningTurns(session){if(!session||!Array.isArray(session.messages))return [];const liveID=webLiveReplyID(session);const turns=[];let n=0;for(const msg of session.messages){if(!webHasReasoning(msg))continue;n+=1;const steps=webInlineReasoningSteps(msg),bytes=msg.reasoningBytes||0,chars=steps.reduce((a,s)=>a+(s.title||"").length+(s.text||"").length,0),streaming=msg.id===liveID;turns.push({messageID:msg.id,sessionID:session.id,turnNumber:n,author:msg.author||(session.isCantripHome?"Cantrip Home":"Assistant"),createdAt:msg.createdAt,completedAt:msg.completedAt,isStreaming:streaming,inlineSteps:steps,reasoningBytes:bytes,revKey:`${msg.id}|${streaming?1:0}|${bytes}|${steps.length}|${chars}|${steps.at(-1)?.title||""}`})}return turns}
    function webReasoningIncrementalCursor(steps){if(!Array.isArray(steps)||steps.length<=1)return 0;let fin=0;for(let i=0;i<steps.length-1;i++){const exp=i+1,num=steps[i]?.number||exp;if(num!==exp||!(steps[i]?.text||"").trim())break;fin=exp}return fin}
    function webMergeReasoningDelta(existing,delta,afterStep,incremental){if(!afterStep||(!incremental&&(delta[0]?.number||1)<=1))return delta;const byNum=new Map();(existing||[]).forEach((s,i)=>{const n=s.number||i+1;if(n<=afterStep)byNum.set(n,s)});(delta||[]).forEach((s,i)=>{const n=s.number||(afterStep+i+1);byNum.set(n,s)});return [...byNum.keys()].sort((a,b)=>a-b).map(k=>byNum.get(k))}
    function ensureWebStepLoaded(sessionID,messageID,ev,onReady){if(!sessionID||!ev?.activityID||!ev.detailBytes)return;const key=`${messageID}:${ev.activityID}`;if(activityStepCache.has(key)||activityStepInFlight.has(key))return;activityStepInFlight.add(key);
      api(`/api/v1/sessions/${encodeURIComponent(sessionID)}/messages/${encodeURIComponent(messageID)}/steps/${encodeURIComponent(ev.activityID)}`).then(d=>{if(d?.step)activityStepCache.set(key,d.step);onReady?.()}).catch(()=>{}).finally(()=>{activityStepInFlight.delete(key)})}
    function fillInlineReasoningBody(body,message,isLive){body.replaceChildren();const session=lastRenderedSession||{id:message.sessionID||"",isLocalPrivate:false};
      const folded=Array.isArray(session.messages)?foldWebConsultations(session.messages):{byOwner:new Map()};
      const actModel=buildWebTurnActivityModel(message,folded.byOwner.get(message.id)||[],session,isLive);
      const bar=document.createElement("div");bar.className="reasoning-inline-bar";
      const inspBtn=document.createElement("button");inspBtn.type="button";inspBtn.className="insp-link";inspBtn.textContent="Open in Inspector";inspBtn.onclick=()=>openReasoningInspector(message.id);bar.append(inspBtn);body.append(bar);
      const inlineSteps=webInlineReasoningSteps(message),loaded=activityReasoningCache.get(message.id),merged=webMergedReasoning(inlineSteps,loaded);
      const byNum=new Map(merged.map((s,i)=>[s.number||i+1,s]));
      if(message.reasoningBytes&&session.id){const revKey=`${message.id}|${isLive?1:0}|${message.reasoningBytes}|${inlineSteps.length}|${inlineSteps.at(-1)?.title||""}`;
        if(activityReasoningRev.get(message.id)!==revKey&&!activityReasoningInFlight.has(message.id)){
          activityReasoningInFlight.add(message.id);const cur=webReasoningIncrementalCursor(loaded);
          const q=cur>0?`?afterStep=${cur}`:"";
          api(`/api/v1/sessions/${encodeURIComponent(session.id)}/messages/${encodeURIComponent(message.id)}/reasoning${q}`).then(d=>{const next=webMergeReasoningDelta(loaded,d.reasoning||[],d.afterStep??cur,d.incremental===true);activityReasoningCache.set(message.id,next);activityReasoningRev.set(message.id,revKey);activityReasoningInFlight.delete(message.id);body.refreshReasoning()}).catch(()=>{activityReasoningInFlight.delete(message.id)})}}
      const hiddenFailed=new Set(actModel.resolvedFailed.map(e=>e.id));const events=actModel.timeline.filter(e=>!hiddenFailed.has(e.id));
      if(events.length){for(const ev of events){
        if(ev.kind==="reasoning"){const num=ev.stepNumber||1,st=byNum.get(num)||{title:ev.title,text:ev.detail||"",number:num},tt=(st.title||"").trim(),bd=(st.text||"").trim();
          const wrap=document.createElement("div");if(tt){const sh=document.createElement("div");sh.className="insp-reasoning-step-head";const sn=document.createElement("span");sn.className="insp-reasoning-step-num";sn.textContent=`${num}.`;const sTitle=document.createElement("span");sTitle.textContent=tt;sh.append(sn,sTitle);wrap.append(sh)}
          if(bd){const p=document.createElement("p");p.className="insp-reasoning-body";p.textContent=bd;wrap.append(p)}body.append(wrap)}
        else body.append(renderWebStepRow(ev,message.id,session.id,`follow:reasoning:${message.id}`,()=>body.refreshReasoning?.()))}}
      else{merged.forEach((step,idx)=>{const num=step.number||idx+1,tt=(step.title||"").trim(),bd=(step.text||"").trim();const wrap=document.createElement("div");
        if(tt){const sh=document.createElement("div");sh.className="insp-reasoning-step-head";const sn=document.createElement("span");sn.className="insp-reasoning-step-num";sn.textContent=`${num}.`;const sTitle=document.createElement("span");sTitle.textContent=tt;sh.append(sn,sTitle);wrap.append(sh)}
        if(bd){const p=document.createElement("p");p.className="insp-reasoning-body";p.textContent=bd;wrap.append(p)}body.append(wrap)})}
      body.classList.add("scrolls");attachWebFollow(body,`follow:reasoning:${message.id}`)}
    function renderWebReasoningChip(message,isLive){const wrap=document.createElement("div");wrap.className="reasoning-inline-wrap";
      const isOpen=inlineReasoningOpen.has(message.id),bodyID=`inline-reasoning-${message.id}`;
      const btn=document.createElement("button");btn.type="button";btn.className=`reasoning-chip${isOpen||(activityInspectorOpen&&activityInspectorTab==="reasoning"&&activityInspectorMessageID===message.id)?" selected":""}`;btn.dataset.messageId=message.id;
      btn.setAttribute("aria-expanded",isOpen?"true":"false");btn.setAttribute("aria-controls",bodyID);
      const g=document.createElement("span");g.className="reasoning-chip-glyph";if(isLive){const sp=document.createElement("span");sp.className="spinner";g.append(sp)}else g.textContent="◈";
      const lbl=document.createElement("span");lbl.className="reasoning-chip-label";lbl.textContent="Reasoning";
      const sep=document.createElement("span");sep.className="activity-strip-sep";sep.textContent="·";
      const s=document.createElement("span");s.className="reasoning-chip-summary";btn.append(g,lbl,sep,s);
      const right=document.createElement("span");right.className="reasoning-chip-right";const mode=document.createElement("span");if(isLive)mode.className="tone-live";mode.textContent=isOpen?"Hide":(isLive?"Live":"Full details");const ch=document.createElement("span");ch.textContent=isOpen?"⌄":"›";right.append(mode,ch);btn.append(right);
      const body=document.createElement("div");body.id=bodyID;body.className=`reasoning-inline-body${isOpen?"":" hidden"}`;
      body.refreshReasoning=()=>{if(inlineReasoningOpen.has(message.id)&&body.isConnected!==false)fillInlineReasoningBody(body,message,isLive)};
      wrap.updateReasoning=next=>{message=next;const sum=webReasoningSummary(message,isLive);s.textContent=sum;sep.hidden=s.hidden=!sum;
        btn.setAttribute("aria-label",`Reasoning: ${sum}`);if(inlineReasoningOpen.has(message.id))fillInlineReasoningBody(body,message,isLive)};
      wrap.updateReasoning(message);
      btn.onclick=()=>{if(inlineReasoningOpen.has(message.id)){inlineReasoningOpen.delete(message.id);body.classList.add("hidden");btn.setAttribute("aria-expanded","false");mode.textContent=isLive?"Live":"Full details";ch.textContent="›";btn.classList.remove("selected")}
        else{inlineReasoningOpen.add(message.id);body.classList.remove("hidden");btn.setAttribute("aria-expanded","true");mode.textContent="Hide";ch.textContent="⌄";btn.classList.add("selected");fillInlineReasoningBody(body,message,isLive)}};
      wrap.append(btn,body);return wrap}
    let lastRenderedSession=null;
    function syncInspectorSelectionHighlights(){document.querySelectorAll(".activity-strip").forEach(el=>el.classList.toggle("selected",activityInspectorOpen&&el.dataset.messageId===activityInspectorMessageID));document.querySelectorAll(".reasoning-chip").forEach(el=>el.classList.toggle("selected",activityInspectorOpen&&el.dataset.messageId===activityInspectorMessageID))}
    function openActivityInspector(messageID){activityInspectorOpen=true;activityInspectorTab="activity";if(messageID)activityInspectorMessageID=messageID;document.body.classList.add("inspector-open");const btn=$("toggleInspector");if(btn)btn.setAttribute("aria-expanded","true");renderActivityInspector(lastRenderedSession);syncInspectorSelectionHighlights()}
    function openReasoningInspector(messageID){openActivityInspector(messageID)}
    function closeActivityInspector(){activityInspectorOpen=false;approvalReceipts=[];approvalFocus=null;document.body.classList.remove("inspector-open");const btn=$("toggleInspector");if(btn)btn.setAttribute("aria-expanded","false");$("activityInspector")?.classList.add("hidden");syncInspectorSelectionHighlights()}
    function openActivityEventModal(ev){if(ev.rawCard){openAgentOutputModal(ev.rawCard);return}
      openAgentOutputModal({delegationID:ev.delegationID||ev.id,tabID:ev.tabID||"",tabTitle:ev.agentName||ev.title,summary:ev.detail||"",state:ev.state||"completed",detail:ev.fullOutput||ev.detail||"",fullOutput:ev.fullOutput||ev.detail||"",startedAt:ev.startedAt,finishedAt:ev.finishedAt,updatedAt:ev.finishedAt||ev.startedAt,kind:ev.isAsk?"ask":undefined})}
    function renderInspectorEventCard(ev,model){const card=document.createElement("div");card.className="insp-card";card.dataset.eventId=ev.id;
      const head=document.createElement("div");head.className="insp-card-head";
      const g=document.createElement("span");g.className=`activity-strip-glyph ${isEventActive(ev)?"running":ev.state==="failed"?"failed":ev.state==="needsInput"?"input":"done"}`;
      if(isEventActive(ev)){const sp=document.createElement("span");sp.className="spinner";g.append(sp)}else g.textContent=ev.state==="failed"?"×":ev.state==="needsInput"?"?":ev.kind==="reasoning"?"◈":"✓";
      const title=document.createElement("span");title.className="insp-card-title";title.textContent=ev.title;head.append(g,title);
      if(ev.kind==="build"||ev.kind==="consultation"||isEventActive(ev)){const pill=document.createElement("span");const dur=activityLiveDur(ev.startedAt,ev.finishedAt);const cls=isEventActive(ev)?"working":ev.state==="failed"?"failed":ev.kind==="build"?"passed":"complete";
        pill.className=`insp-pill ${cls}`;pill.textContent=isEventActive(ev)?(dur||"Working"):ev.state==="failed"?(["Failed",dur].filter(Boolean).join(" · ")):([ev.kind==="build"?"Passed":"Complete",dur].filter(Boolean).join(" · "));head.append(pill)}
      card.append(head);
      const meta=document.createElement("div");meta.className="insp-card-meta";
      const kLabel={reasoning:"Reasoning",step:"Step",build:"Build",consultation:"Consult",subagent:"Subagent",note:"Note"}[ev.kind]||"Activity";
      const clk=activityClock(ev.finishedAt||ev.startedAt||ev.timelineAt),dur=(isEventActive(ev)||((ev.finishedAt||0)-(ev.startedAt||0)>=1))?activityLiveDur(ev.startedAt,ev.finishedAt):"";
      meta.textContent=[kLabel,isEventStopped(ev)?"Stopped":"",clk,dur,ev.state==="failed"&&ev.exitCode!=null?`exit ${ev.exitCode}`:""].filter(Boolean).join(" · ");card.append(meta);
      const fullMode=activityFullDetails&&!stepIOCollapses(ev.kind),open=fullMode?!activityCollapsed.has(ev.id):activityExpanded.has(ev.id),rLoaded=activityReasoningCache.get(model.messageID),sLoaded=ev.activityID?activityStepCache.get(`${model.messageID}:${ev.activityID}`):null;
      if(open&&ev.kind==="reasoning"&&model.reasoningBytes&&!activityReasoningCache.has(model.messageID)&&!activityReasoningInFlight.has(model.messageID)){
        activityReasoningInFlight.add(model.messageID);
        api(`/api/v1/sessions/${encodeURIComponent(model.sessionID)}/messages/${encodeURIComponent(model.messageID)}/reasoning`).then(d=>{activityReasoningCache.set(model.messageID,d.reasoning||[]);refreshWebActivityInspector(model.messageID)}).catch(()=>{}).finally(()=>{activityReasoningInFlight.delete(model.messageID)})}
      if((open||ev.state==="failed")&&(ev.kind==="step"||ev.kind==="build")&&ev.activityID&&ev.detailBytes&&!sLoaded){ensureWebStepLoaded(model.sessionID,model.messageID,ev,()=>refreshWebActivityInspector(model.messageID))}
      const detail=(ev.kind==="reasoning"&&rLoaded)?(rLoaded.find(s=>s.number===ev.stepNumber)?.text||ev.detail||""):(sLoaded?.input||ev.detail||"");
      const log=sLoaded?.output||ev.logText||"";
      if(!open&&ev.kind==="consultation"&&detail){const p=document.createElement("p");p.className="insp-card-detail";p.textContent=detail;card.append(p)}
      const actions=document.createElement("div");actions.className="insp-card-actions";
      if(ev.kind==="consultation"&&(ev.fullOutput||ev.detail)&&!isEventActive(ev)){const b=document.createElement("button");b.type="button";b.className="insp-link";b.textContent="Read ›";b.onclick=()=>openActivityEventModal(ev);actions.append(b)}
      else if(detail||log||(ev.kind==="reasoning"&&model.reasoningBytes)||((ev.kind==="step"||ev.kind==="build")&&ev.activityID&&ev.detailBytes)){const b=document.createElement("button");b.type="button";b.className="insp-link";b.textContent=ev.kind==="build"?(open?"Hide logs":"Logs ›"):(open?"Hide":"Details ›");
        if(stepIOCollapses(ev.kind)){b.setAttribute("aria-expanded",open?"true":"false");b.dataset.stepToggle=ev.id}
        b.onclick=async()=>{webFollowKeepPlace(webInspectorFollowKey());if(fullMode){if(activityCollapsed.has(ev.id))activityCollapsed.delete(ev.id);else activityCollapsed.add(ev.id)}else{if(activityExpanded.has(ev.id))activityExpanded.delete(ev.id);else activityExpanded.add(ev.id)}
          renderActivityInspector(lastRenderedSession)};actions.append(b)}
      if(actions.childElementCount)card.append(actions);
      if(!open&&ev.state==="failed"&&stepIOCollapses(ev.kind)){const summary=webStepErrorSummary(log,ev.fullOutput);if(summary){const e=document.createElement("div");e.className="step-error";e.textContent=summary;card.append(e)}}
      if(open){if(detail){const p=document.createElement("p");p.className="insp-card-detail";p.textContent=detail;card.append(p)}
        if(log){const pre=document.createElement("pre");pre.className="insp-log";pre.textContent=log;card.append(pre)}}
      return card}
    function refreshWebActivityInspector(messageID){
      if(!activityInspectorOpen||activityInspectorTab!=="activity"||(activityInspectorMessageID&&activityInspectorMessageID!==messageID))return;
      const panel=$("activityInspector"),body=$("insp-panel-body"),top=body?.scrollTop||0;
      const focused=panel?.contains?.(document.activeElement)?document.activeElement:null;
      const eventID=focused?.closest("[data-event-id]")?.dataset.eventId;
      const control=focused&&!eventID?[...panel.querySelectorAll("button")].indexOf(focused):-1;
      renderActivityInspector(lastRenderedSession);
      if(focused){
        const replacement=eventID?[...panel.querySelectorAll("[data-event-id]")].find(e=>e.dataset.eventId===eventID)?.querySelector("button"):panel.querySelectorAll("button")[control];
        replacement?.focus({preventScroll:true})}
      // attachWebFollow (in renderActivityInspector) keeps the reader's place, or the newest step while following.
      void top}
    function webInspectorFollowKey(){return `follow:insp:${activityInspectorMessageID||""}:${activityInspectorFilter}`}
    function renderActivityInspector(session){const panel=$("activityInspector");if(!panel)return;
      if(!activityInspectorOpen){panel.classList.add("hidden");return}
      if(approvalsBox?.contains?.(document.activeElement))approvalHeld=document.activeElement;
      panel.classList.remove("hidden");panel.replaceChildren();
      const turns=[];if(session&&Array.isArray(session.messages)){const folded=foldWebConsultations(session.messages),liveID=webLiveReplyID(session);
        for(const msg of session.messages){if(isAssistantReply(msg)){const m=buildWebTurnActivityModel(msg,folded.byOwner.get(msg.id)||[],session,msg.id===liveID);if(m.hasActivity)turns.push(m)}
          else if(msg.role==="handoff"&&msg.handoffResult?.kind==="ask"&&!folded.foldedIDs.has(msg.id))turns.push(standaloneConsultActivityModel(msg,session))}}
      let idx=turns.findIndex(t=>t.messageID===activityInspectorMessageID);if(idx<0)idx=turns.length-1;const model=turns[idx]||null;if(model)activityInspectorMessageID=model.messageID;
      if(!["activity","live","terminal"].includes(activityInspectorTab))activityInspectorTab="activity";
      const head=document.createElement("div");head.className="insp-head";
      const tabs=document.createElement("div");tabs.className="insp-tabs";tabs.setAttribute("role","tablist");tabs.setAttribute("aria-label","Inspector mode");
      const tabOrder=["activity","live","terminal"];
      for(const [id,label] of [["activity","Activity"],["live","Live"],["terminal","Terminal"]]){
        const tabBtn=document.createElement("button");tabBtn.type="button";tabBtn.id=`insp-tab-${id}`;tabBtn.setAttribute("role","tab");tabBtn.setAttribute("aria-selected",activityInspectorTab===id?"true":"false");tabBtn.setAttribute("aria-controls","insp-panel-body");tabBtn.setAttribute("tabindex",activityInspectorTab===id?"0":"-1");
        tabBtn.className=`insp-tab-btn${activityInspectorTab===id?" active":""}`;
        if(id==="activity"&&session?.isStreaming){const dot=document.createElement("span");dot.className="insp-live-dot";tabBtn.append(dot)}
        if(id==="terminal"&&session?.terminalBusy){const dot=document.createElement("span");dot.className="insp-live-dot";tabBtn.append(dot)}
        tabBtn.append(label);
        tabBtn.onclick=()=>{activityInspectorTab=id;renderActivityInspector(lastRenderedSession);syncInspectorSelectionHighlights()};
        tabBtn.onkeydown=e=>{const i=tabOrder.indexOf(id);let next=null;if(e.key==="ArrowRight")next=tabOrder[(i+1)%tabOrder.length];else if(e.key==="ArrowLeft")next=tabOrder[(i-1+tabOrder.length)%tabOrder.length];else if(e.key==="Home")next=tabOrder[0];else if(e.key==="End")next=tabOrder[tabOrder.length-1];if(next){e.preventDefault();activityInspectorTab=next;renderActivityInspector(session);syncInspectorSelectionHighlights();$(`insp-tab-${next}`)?.focus?.()}};
        tabs.append(tabBtn)}
      const spacer=document.createElement("span");spacer.className="insp-head-spacer";const closeBtn=document.createElement("button");closeBtn.type="button";closeBtn.className="control quiet";closeBtn.textContent="×";closeBtn.setAttribute("aria-label","Close Inspector");closeBtn.onclick=closeActivityInspector;
      head.append(tabs,spacer,closeBtn);panel.append(head);
      if(activityInspectorTab==="live"){renderLiveInspectorBody(session,panel);return}
      if(activityInspectorTab==="terminal"){renderTerminalInspectorBody(session,panel);return}
      if(!model){const body=document.createElement("div");body.id="insp-panel-body";body.setAttribute("role","tabpanel");body.setAttribute("aria-labelledby","insp-tab-activity");body.className="insp-body";const p=document.createElement("p");p.className="muted";p.textContent="Click any turn’s Activity or Reasoning strip to inspect its chronological reasoning, tool steps, build logs, and consultations.";body.append(p);panel.append(body);return}
      const revKey=`${model.messageID}|${model.isLive?1:0}|${model.reasoningBytes}|${model.timeline.length}`;
      if(activityFullDetails&&model.reasoningBytes&&activityReasoningRev.get(model.messageID)!==revKey&&!activityReasoningInFlight.has(model.messageID)){
        activityReasoningInFlight.add(model.messageID);
        api(`/api/v1/sessions/${encodeURIComponent(model.sessionID)}/messages/${encodeURIComponent(model.messageID)}/reasoning`).then(d=>{activityReasoningCache.set(model.messageID,d.reasoning||[]);activityReasoningRev.set(model.messageID,revKey);refreshWebActivityInspector(model.messageID)}).catch(()=>{}).finally(()=>{activityReasoningInFlight.delete(model.messageID)})}
      const loadedR=activityReasoningCache.get(model.messageID)||[];
      let timeline=[...model.timeline];
      if(loadedR.length){let seq=timeline.reduce((m,e)=>Math.max(m,e.sequence||0),0)+1;
        loadedR.forEach((st,i)=>{const num=st.number||i+1,id=`reasoning:${num}`,ex=timeline.find(e=>e.id===id);
          if(ex){if(!ex.detail&&st.text)ex.detail=st.text;if(!ex.title&&st.title)ex.title=st.title}
          else timeline.push({id,kind:"reasoning",title:st.title||`Reasoning ${num}`,detail:st.text||"",state:(model.isLive&&i===loadedR.length-1)?"running":"completed",startedAt:st.timestamp,finishedAt:st.timestamp,timelineAt:st.timestamp||model.createdAt||0,sequence:seq++,stepNumber:num})});
        timeline.sort((a,b)=>((a.timelineAt||0)-(b.timelineAt||0))||((a.sequence||0)-(b.sequence||0)))}
      const stepsEvents=timeline.filter(e=>["step","subagent","reasoning","note"].includes(e.kind));
      const turnBar=document.createElement("div");turnBar.className="insp-turn-bar";const strong=document.createElement("strong");strong.textContent=model.title;turnBar.append(strong);
      const tClk=activityClock(model.createdAt);if(tClk)turnBar.append(tClk);if(model.isRunning){const w=document.createElement("span");w.className="insp-pill working";w.textContent="Working";turnBar.append(w)}
      const tSp=document.createElement("span");tSp.className="insp-head-spacer";turnBar.append(tSp);
      const detailToggle=document.createElement("button");detailToggle.type="button";detailToggle.className="insp-link";detailToggle.textContent=activityFullDetails?"Compact":"Full details";detailToggle.onclick=()=>{activityFullDetails=!activityFullDetails;activityCollapsed.clear();activityExpanded.clear();renderActivityInspector(session)};turnBar.append(detailToggle);
      if(turns.length>1){const prev=document.createElement("button");prev.type="button";prev.className="control quiet";prev.textContent="‹";prev.disabled=idx===0;prev.onclick=()=>{activityInspectorMessageID=turns[idx-1].messageID;renderActivityInspector(session)};
        const next=document.createElement("button");next.type="button";next.className="control quiet";next.textContent="›";next.disabled=idx>=turns.length-1;next.onclick=()=>{activityInspectorMessageID=turns[idx+1].messageID;renderActivityInspector(session)};
        turnBar.append(prev,next);if(idx<turns.length-1){const lat=document.createElement("button");lat.type="button";lat.className="insp-link";lat.textContent="Latest";lat.onclick=()=>{activityInspectorMessageID=turns.at(-1).messageID;renderActivityInspector(session)};turnBar.append(lat)}}
      panel.append(turnBar);
      const filters=document.createElement("div");filters.className="insp-filters";
      for(const [id,label,cnt] of [["timeline","All",Math.max(0,timeline.length-model.resolvedFailed.length)],["builds","Builds",model.builds.length],["agents","Agents",model.consultations.length],["steps","Steps",stepsEvents.length]]){
        const b=document.createElement("button");b.type="button";b.className=`insp-filter${activityInspectorFilter===id?" active":""}`;b.textContent=cnt?`${label} (${cnt})`:label;
        b.onclick=()=>{activityInspectorFilter=id;renderActivityInspector(session)};filters.append(b)}
      panel.append(filters);
      const body=document.createElement("div");body.id="insp-panel-body";body.setAttribute("role","tabpanel");body.setAttribute("aria-labelledby","insp-tab-activity");body.className="insp-body";const hiddenFailed=new Set(model.resolvedFailed.map(e=>e.id));
      const appendResolved=()=>{if(!model.resolvedFailed.length)return;const det=document.createElement("details");det.className="insp-resolved";const sum=document.createElement("summary");sum.textContent=`${model.resolvedFailed.length} earlier failed ${model.resolvedFailed.length===1?"attempt":"attempts"} (resolved)`;const list=document.createElement("div");list.className="insp-resolved-list";for(const f of model.resolvedFailed)list.append(renderInspectorEventCard(f,model));det.append(sum,list);body.append(det)};
      if(activityInspectorFilter==="timeline"){for(const ev of timeline){if(hiddenFailed.has(ev.id))continue;body.append(renderInspectorEventCard(ev,model));if(ev.id===model.latestBuild?.id)appendResolved()}
        if(model.notesText.trim()){const det=document.createElement("details");det.className="insp-resolved";const sum=document.createElement("summary");sum.textContent="Progress notes";const div=document.createElement("div");div.className="insp-resolved-list";appendReplyProse(div,model.notesText,`notes:${model.messageID}`);det.append(sum,div);body.append(det)}}
      else if(activityInspectorFilter==="builds"){if(!model.builds.length){const p=document.createElement("p");p.className="muted";p.textContent="No builds or tests in this turn.";body.append(p)}else{for(const ev of [...model.builds].reverse())if(!hiddenFailed.has(ev.id))body.append(renderInspectorEventCard(ev,model));appendResolved()}}
      else if(activityInspectorFilter==="agents"){if(!model.consultations.length){const p=document.createElement("p");p.className="muted";p.textContent="No agent consultations in this turn.";body.append(p)}
        else{const groups=new Map();for(const c of model.consultations){const k=c.agentName||c.title;if(!groups.has(k))groups.set(k,[]);groups.get(k).push(c)}
          for(const [name,runs] of groups){runs.sort((a,b)=>(b.timelineAt||0)-(a.timelineAt||0));const card=document.createElement("div");card.className="insp-card";const h=document.createElement("div");h.className="insp-card-head";const t=document.createElement("span");t.className="insp-card-title";t.textContent=`@${name}`;h.append(t);card.append(h);
            runs.forEach((r,i)=>{const row=document.createElement("div");row.className="insp-agent-run";const lbl=document.createElement("span");lbl.textContent=`Run ${runs.length-i} · ${activityClock(r.finishedAt||r.startedAt)} ${activityLiveDur(r.startedAt,r.finishedAt)?`(${activityLiveDur(r.startedAt,r.finishedAt)})`:""}`.trim();row.append(lbl);
              const sp=document.createElement("span");sp.className="insp-head-spacer";row.append(sp);
              if((r.fullOutput||r.detail)&&!isEventActive(r)){const b=document.createElement("button");b.type="button";b.className="insp-link";b.textContent="Read ›";b.onclick=()=>openActivityEventModal(r);row.append(b)}card.append(row)});body.append(card)}}}
      else{if(!stepsEvents.length){const p=document.createElement("p");p.className="muted";p.textContent="No reasoning or tool steps recorded yet.";body.append(p)}else for(const ev of stepsEvents)body.append(renderInspectorEventCard(ev,model))}
      panel.append(body);attachWebFollow(body,webInspectorFollowKey())}
    // Everything that waits for the user on the Mac, from Home and every tab, first in Live: action cards waiting for
    // approval, and prompts (questions, permission asks, child tabs, Muse requests, handoffs). The Mac's list never
    // carries a card's one-time value; the card's own buttons approve, as in the transcript.
    let openApprovals=[],approvalReceipts=[],approvalsRevision=null,approvalsToken=null,approvalsLoading=false,approvalFocus=null,approvalsBox=null,openPrompts=[],approvalHeld=null;const promptCards=new Map(),promptErrors=new Map();
    function shownApprovals(){const open=new Set(openApprovals.map(c=>c.id)),at=c=>c.createdAt??c.updatedAt??0;return [...openApprovals,...approvalReceipts.filter(c=>!open.has(c.id))].sort((a,b)=>at(b)-at(a))}
    // Reads the list when the Mac's revision of it moved (an older Mac sends none), whether or not the pane is open: its button shows the count.
    async function noteApprovals(revision){if(approvalsToken!==token){approvalsToken=token;openApprovals=[];openPrompts=[];promptCards.clear();promptErrors.clear();approvalReceipts=[];approvalsRevision=null;approvalFocus=null}
      if(!revision){if(openApprovals.length||openPrompts.length||approvalsRevision){openApprovals=[];openPrompts=[];approvalsRevision=null;drawApprovals()}return}
      const missing=approvalFocus&&!shownApprovals().some(c=>c.id===approvalFocus);if(approvalsLoading||(revision===approvalsRevision&&!missing))return;
      approvalsLoading=true;const requestToken=token;
      try{const list=await api("/api/v1/actions/open");if(token!==requestToken)return;
        const previous=openApprovals.map(c=>c.id),open=new Set((list.actions||[]).map(c=>c.id));openApprovals=list.actions||[];openPrompts=(list.prompts||[]).filter(p=>promptDrawers[p.type]&&p[p.type]);approvalsRevision=list.revision;approvalReceipts=approvalReceipts.filter(c=>!open.has(c.id));
        // Answered while the pane shows it, or before its child tab's label was pressed: keep the receipt until the pane closes.
        const answered=new Set(activityInspectorOpen?previous.filter(id=>!open.has(id)):[]);if(approvalFocus&&!open.has(approvalFocus))answered.add(approvalFocus);
        for(const id of answered){if(approvalReceipts.some(c=>c.id===id))continue;try{const data=await api(`/api/v1/actions/${encodeURIComponent(id)}`);if(token!==requestToken)return;approvalReceipts.push(data.action)}catch{if(approvalFocus===id)approvalFocus=null}}
        drawApprovals()}
      catch{}finally{approvalsLoading=false}}
    // One request's card, in the chat and in the Inspector's Live pane (live), where a typed answer has its own field.
    function chatInputCard(sessionID,request,live=false){const card=document.createElement("section");card.className="input-card";card.dataset.id=request.id;
        const title=document.createElement("strong");title.textContent=request.title;card.append(title);
        const button=(label,action)=>{const node=document.createElement("button");node.className="control";node.textContent=label;node.disabled=chatInputSaving||request.expiresAt<=Date.now()/1000;node.onclick=action;card.append(node)};
        if(request.kind==="secret"){button("Enter password securely",()=>showInputs(sessionID));return card}
        appendInputDetail(card,request,sessionID);
        const state={sessionID,token,live};
        if(request.kind==="question"){
          for(const choice of request.choices)button(choice,()=>respondChatInput(state,request,{decision:"submit",text:choice}));
          if(request.allowsFreeform&&live){const field=document.createElement("input");field.type="text";field.autocomplete="off";field.setAttribute("aria-label",`Answer: ${request.title}`);card.append(field);
            const send=()=>{const text=field.value.trim();if(text)respondChatInput(state,request,{decision:"submit",text})};field.onkeydown=event=>{if(event.key==="Enter"&&!event.isComposing){event.preventDefault();send()}};button("Send",send)}
          else if(request.allowsFreeform)button("Reply in chat",()=>{chatInputReply={id:request.id,sessionID,token};$("mode").value="auto";$("draft").focus()});
        }else if(request.kind==="approval"){
          button("Approve once",()=>respondChatInput(state,request,{decision:"approve"}));button("Deny",()=>respondChatInput(state,request,{decision:"deny"}));
        }else{
          if(request.url){const url=safeURL(request.url);if(url?.startsWith("https:")){const link=document.createElement("a");link.href=url;link.textContent="Open sign-in page";link.target="_blank";link.rel="noopener noreferrer";card.append(link)}}
          if(request.code){const code=document.createElement("pre");code.textContent=`Device code: ${request.code}`;card.append(code)}
          button(request.kind==="login"?"I've signed in":"Done on Mac",()=>respondChatInput(state,request,{decision:"approve"}));
        }
        button("Cancel",()=>respondChatInput(state,request,{decision:"cancel"}));return card}
    // The one way a request is answered: the Live pane's card belongs to any tab, the chat's only to the open one.
    async function respondChatInput(state,request,body){const current=()=>token===state.token&&(state.live||selected===state.sessionID);
      if(chatInputSaving||!current())return;chatInputSaving=true;if(state.live)drawApprovals();
      try{await api(`/api/v1/sessions/${state.sessionID}/input/${request.id}`,{method:"POST",body:JSON.stringify(body)});if(current()){$("actionError").textContent="";if(state.live)dropPrompt(request.id);await refresh()}}
      catch(error){if(current()){const text=`${error.message} Not retried. Refresh before responding again.`;$("actionError").textContent=text;if(state.live)promptErrors.set(request.id,text)}}
      finally{chatInputSaving=false;renderedPayload="";if(state.live)drawApprovals();refresh()}
    }
    // Each prompt is drawn with its chat's own card, so an answer here takes the same way as one there. A kind this page can't draw is left out.
    const promptDrawers={input:p=>chatInputCard(p.sessionID,p.input,true),child:p=>childResultCard(p.sessionID,p.child,sessionItems.find(s=>s.id===p.sessionID)),muse:p=>museRequestCard(p.muse),handoff:p=>handoffResultCard(p.handoff)};
    // An answered prompt leaves at once; the Mac's next list says the same.
    function dropPrompt(id){openPrompts=openPrompts.filter(p=>p.id!==id);promptErrors.delete(id)}
    function promptItem(prompt){const error=promptErrors.get(prompt.id),key=JSON.stringify([prompt,error||"",prompt.type==="input"&&typeof chatInputSaving!=="undefined"&&chatInputSaving]),kept=promptCards.get(prompt.id);
      // An unchanged card is kept, with what is typed or unfolded in it.
      if(kept?.key===key)return kept.item;
      const item=document.createElement("div"),from=document.createElement("div"),typed=kept?.item.querySelector?.("input[type=text]")?.value;item.className="insp-approval";item.dataset.prompt=prompt.id;from.className="insp-agent-run";
      const name=document.createElement("span");name.className="queue-card-meta";name.textContent=prompt.originTitle?`From ${prompt.originTitle}`:"";from.append(name);
      if(sessionItems.some(s=>s.id===prompt.sessionID)){const spacer=document.createElement("span"),open=document.createElement("button");spacer.className="insp-head-spacer";open.type="button";open.className="insp-link";open.textContent="Open ›";open.setAttribute("aria-label",`Open ${prompt.originTitle||"its tab"}`);open.onclick=()=>openHandoffTab(prompt.sessionID);from.append(spacer,open)}
      item.append(from,promptDrawers[prompt.type](prompt));const field=item.querySelector?.("input[type=text]");if(field&&typed)field.value=typed;
      if(error){const note=document.createElement("p");note.className="queue-card-meta warn";note.setAttribute("role","alert");note.textContent=error;item.append(note)}
      promptCards.set(prompt.id,{key,item});return item}
    const promptAsks=id=>openPrompts.some(p=>p.type==="input"&&p.sessionID===id);
    function drawInspectorCount(){const button=$("toggleInspector");if(!button)return;
      // A tab whose questions are listed is counted by the list; a private tab, or an older Mac's, only has its count.
      const count=openApprovals.length+openPrompts.length+(Array.isArray(sessionItems)?sessionItems:[]).reduce((sum,s)=>sum+(promptAsks(s.id)?0:Number(s.pendingInputCount)||0),0);
      if(button.dataset.count===String(count))return;button.dataset.count=String(count);button.replaceChildren("Inspector");
      if(count){const badge=document.createElement("span");badge.className="insp-count";badge.setAttribute("aria-hidden","true");badge.textContent=count>99?"99+":String(count);button.append(badge);button.setAttribute("aria-label",`Inspector, ${count} waiting for you`)}else button.setAttribute("aria-label","Inspector")}
    function drawApprovals(){drawInspectorCount();const box=approvalsBox;if(!box||!activityInspectorOpen||activityInspectorTab!=="live")return;const cards=shownApprovals();
      // Keep the pressed button's or the field's place when the cards are drawn again.
      const active=box.contains?.(document.activeElement)?document.activeElement:approvalHeld,held=active?.closest?.("[data-approval]")?.dataset.approval;approvalHeld=null;
      const listed=new Set(openPrompts.map(p=>p.id));for(const id of [...promptCards.keys()])if(!listed.has(id)){promptCards.delete(id);promptErrors.delete(id)}
      const count=openApprovals.length+openPrompts.length,any=cards.length+openPrompts.length>0;
      box.replaceChildren();box.className=`insp-approvals${any?"":" hidden"}`;if(!any)return;
      const title=document.createElement("h3");title.textContent=count?`Waiting for you (${count})`:"Waiting for you";box.append(title);
      // What stops work comes first.
      for(const prompt of openPrompts)if(prompt.type==="input")box.append(promptItem(prompt));
      let target=null;for(const card of cards){const item=document.createElement("div");item.className="insp-approval";item.dataset.approval=card.id;item.tabIndex=-1;
        if(card.originTitle){const from=document.createElement("span");from.className="queue-card-meta";from.textContent=`From ${card.originTitle}`;item.append(from)}
        item.append(actionBrokerCard(card));box.append(item);if(card.id===(approvalFocus||held))target=item}
      for(const prompt of openPrompts)if(prompt.type!=="input")box.append(promptItem(prompt));
      if(!target&&active?.isConnected&&active.closest?.("[data-prompt]"))active.focus({preventScroll:true});
      if(target){if(approvalFocus)target.scrollIntoView?.({block:"nearest"});target.focus?.({preventScroll:true});approvalFocus=null}}
    function openApproval(id){approvalFocus=id||null;openActivityInspector();activityInspectorTab="live";renderActivityInspector(lastRenderedSession);if(id)noteApprovals(approvalsRevision)}
    // A child tab waiting for its repository's merge checks opens that card.
    function openRepositoryApproval(name){const checks=openApprovals.filter(c=>c.kind==="gates_trust");openApproval((checks.find(c=>c.targetSummary===name)||checks[0])?.id)}
    const webInspectorTerminalState=new Map();
    function renderLiveInspectorBody(session,panel){
      const body=document.createElement("div");body.id="insp-panel-body";body.setAttribute("role","tabpanel");body.setAttribute("aria-labelledby","insp-tab-live");body.className="insp-body";
      approvalsBox=document.createElement("section");approvalsBox.className="insp-approvals";approvalsBox.setAttribute("aria-label","Waiting for you");body.append(approvalsBox);
      const all=Array.isArray(sessionItems)?sessionItems:[],running=all.filter(s=>s.isStreaming),attn=all.filter(s=>(s.pendingInputCount||0)>0&&!promptAsks(s.id));
      const runCard=document.createElement("div");runCard.className="insp-card";
      const rHead=document.createElement("div");rHead.className="insp-card-head";const rt=document.createElement("span");rt.className="insp-card-title";rt.textContent="Running Now";rHead.append(rt);
      if(running.length){const p=document.createElement("span");p.className="insp-pill working";p.textContent=`${running.length} active`;rHead.append(p)}
      runCard.append(rHead);
      if(!running.length){const p=document.createElement("p");p.className="insp-card-detail";p.textContent="All quiet — no active runs right now.";runCard.append(p)}
      else for(const item of running){const row=document.createElement("div");row.className="insp-agent-run";const lbl=document.createElement("span");lbl.textContent=`${item.title} · ${item.status||"Working…"}`;row.append(lbl);const sp=document.createElement("span");sp.className="insp-head-spacer";row.append(sp);const b=document.createElement("button");b.type="button";b.className="insp-link";b.textContent="Open ›";b.onclick=()=>{selectTab(item.id);renderSessions(sessionItems);refresh()};row.append(b);runCard.append(row)}
      body.append(runCard);
      if(attn.length){const aCard=document.createElement("div");aCard.className="insp-card";const ah=document.createElement("div");ah.className="insp-card-head";const at=document.createElement("span");at.className="insp-card-title";at.textContent="Needs Attention";ah.append(at);aCard.append(ah);
        for(const item of attn){const row=document.createElement("div");row.className="insp-agent-run";const lbl=document.createElement("span");lbl.textContent=`${item.title} · ${item.pendingInputCount} waiting`;row.append(lbl);const sp=document.createElement("span");sp.className="insp-head-spacer";row.append(sp);const b=document.createElement("button");b.type="button";b.className="insp-link";b.textContent="Open ›";b.onclick=()=>{selectTab(item.id);renderSessions(sessionItems);refresh()};row.append(b);aCard.append(row)}
        body.append(aCard)}
      panel.append(body);drawApprovals()}
    async function loadWebInspectorTerminal(sessionID,action,command){
      const st=webInspectorTerminalState.get(sessionID)||{output:"",workdir:"",epoch:"",end:0,loading:false,error:"",isRunning:false};
      if(st.loading&&!action&&command===undefined)return;
      st.loading=true;webInspectorTerminalState.set(sessionID,st);
      try{const q=st.epoch?`?from=${st.end}&epoch=${encodeURIComponent(st.epoch)}`:"";
        const path=`/api/v1/sessions/${encodeURIComponent(sessionID)}/terminal${action?"/"+action:""}${q}`;
        const opts=(action||command!==undefined)?{method:"POST",body:JSON.stringify(command!==undefined?{command}:{})}:{};
        const snap=await api(path,opts);
        st.output=snap.reset?(snap.text||""):(st.output+(snap.text||"")).slice(-120000);
        st.epoch=snap.epoch||st.epoch;st.end=typeof snap.end==="number"?snap.end:st.end;st.workdir=snap.workdir||st.workdir;st.isRunning=Boolean(snap.isRunning||snap.agentCommandRunning);st.error=""}
      catch(err){st.error=err?.message||"Terminal unavailable"}
      finally{st.loading=false;webInspectorTerminalState.set(sessionID,st);if(activityInspectorOpen&&activityInspectorTab==="terminal")renderActivityInspector(lastRenderedSession)}}
    function renderTerminalInspectorBody(session,panel){
      if(!session){const body=document.createElement("div");body.id="insp-panel-body";body.setAttribute("role","tabpanel");body.setAttribute("aria-labelledby","insp-tab-terminal");body.className="insp-body";const p=document.createElement("p");p.className="muted";p.textContent="Open Home or a project tab to use its persistent shell.";body.append(p);panel.append(body);return}
      if(session.isLocalPrivate||session.supportsTerminal===false){const body=document.createElement("div");body.id="insp-panel-body";body.setAttribute("role","tabpanel");body.setAttribute("aria-labelledby","insp-tab-terminal");body.className="insp-body";const p=document.createElement("p");p.className="muted";p.textContent="Shell commands and tools are disabled for this session.";body.append(p);panel.append(body);return}
      const st=webInspectorTerminalState.get(session.id);if(!st)loadWebInspectorTerminal(session.id);
      const bar=document.createElement("div");bar.className="insp-term-bar";const wd=document.createElement("code");wd.textContent=st?.workdir||session.workdir||"Shell";bar.append(wd);
      if(st?.isRunning){const stop=document.createElement("button");stop.type="button";stop.className="insp-link";stop.textContent="Stop";stop.onclick=()=>loadWebInspectorTerminal(session.id,"interrupt");bar.append(stop)}
      const clr=document.createElement("button");clr.type="button";clr.className="insp-link";clr.textContent="Clear";clr.onclick=()=>loadWebInspectorTerminal(session.id,"clear");bar.append(clr);
      const ref=document.createElement("button");ref.type="button";ref.className="insp-link";ref.textContent="Refresh";ref.onclick=()=>loadWebInspectorTerminal(session.id);bar.append(ref);
      panel.append(bar);
      const out=document.createElement("pre");out.id="insp-panel-body";out.setAttribute("role","tabpanel");out.setAttribute("aria-labelledby","insp-tab-terminal");out.className="insp-term-out";
      out.textContent=st?.error?st.error:(st?.output||`Persistent shell for ${session.title}.`);panel.append(out);
      const form=document.createElement("form");form.className="insp-term-form";
      const inp=document.createElement("input");inp.type="text";inp.placeholder="$ Run command…";inp.setAttribute("aria-label","Terminal command");
      const run=document.createElement("button");run.type="submit";run.className="control";run.textContent="Run";
      form.onsubmit=e=>{e.preventDefault();const cmd=inp.value.trim();if(!cmd)return;inp.value="";loadWebInspectorTerminal(session.id,null,cmd)};
      form.append(inp,run);panel.append(form)}
    function ensureWebReasoningLoaded(turn){if(!turn.reasoningBytes)return;if(activityReasoningRev.get(turn.messageID)===turn.revKey||activityReasoningInFlight.has(turn.messageID))return;
      activityReasoningInFlight.add(turn.messageID);
      api(`/api/v1/sessions/${encodeURIComponent(turn.sessionID)}/messages/${encodeURIComponent(turn.messageID)}/reasoning`).then(d=>{activityReasoningCache.set(turn.messageID,d.reasoning||[]);activityReasoningRev.set(turn.messageID,turn.revKey);if(activityInspectorOpen&&activityInspectorTab==="reasoning")renderActivityInspector(lastRenderedSession)}).catch(()=>{}).finally(()=>{activityReasoningInFlight.delete(turn.messageID)})}
    function renderReasoningInspectorBody(session,panel,rTurns){
      const targetID=rTurns.some(t=>t.messageID===activityInspectorMessageID)?activityInspectorMessageID:(rTurns.at(-1)?.messageID??null);
      const bar=document.createElement("div");bar.className="insp-turn-bar";const strong=document.createElement("strong");strong.textContent=session?.title||"Current tab";bar.append(strong);
      bar.append(rTurns.length?`${rTurns.length} ${rTurns.length===1?"turn":"turns"}`:"Current tab");
      if(session?.isStreaming){const w=document.createElement("span");w.className="insp-pill working";w.textContent="Thinking";bar.append(w)}
      const sp=document.createElement("span");sp.className="insp-head-spacer";bar.append(sp);
      if(rTurns.length>1&&targetID!==rTurns.at(-1)?.messageID){const lat=document.createElement("button");lat.type="button";lat.className="insp-link";lat.textContent="Latest";lat.onclick=()=>{activityInspectorMessageID=rTurns.at(-1).messageID;renderActivityInspector(session);syncInspectorSelectionHighlights()};bar.append(lat)}
      panel.append(bar);
      const body=document.createElement("div");body.id="insp-panel-body";body.setAttribute("role","tabpanel");body.setAttribute("aria-labelledby","insp-tab-reasoning");body.className="insp-body";
      if(!rTurns.length){const p=document.createElement("p");p.className="muted";p.textContent="No reasoning recorded in this tab yet. When a model shares its thinking, the full untruncated text appears here turn by turn.";body.append(p);panel.append(body);return}
      let focusedEl=null;
      for(const turn of rTurns){
        ensureWebReasoningLoaded(turn);
        const steps=webMergedReasoning(turn.inlineSteps,activityReasoningCache.get(turn.messageID));
        const card=document.createElement("div");const focused=targetID===turn.messageID;card.className=`insp-reasoning-turn${focused?" focused":""}`;card.dataset.reasoningTurnId=turn.messageID;if(focused)focusedEl=card;
        const head=document.createElement("div");head.className="insp-reasoning-head";
        const meta=document.createElement("span");const tn=document.createElement("strong");tn.textContent=`Turn ${turn.turnNumber}`;meta.append(tn,` · ${turn.author}`);const clk=activityClock(turn.completedAt||turn.createdAt);if(clk)meta.append(` · ${clk}`);head.append(meta);
        const act=document.createElement("span");act.style.display="inline-flex";act.style.alignItems="center";act.style.gap="8px";
        if(turn.isStreaming){const lv=document.createElement("span");lv.className="insp-pill working";lv.textContent="Live";act.append(lv)}
        const plain=steps.map((s,i)=>{const num=s.number||i+1,tt=(s.title||"").trim(),bd=(s.text||"").trim();return tt&&bd?`${num}. ${tt}\\n${bd}`:(bd||tt)}).filter(Boolean).join("\\n\\n");
        if(plain){const cp=document.createElement("button");cp.type="button";cp.className="insp-link";cp.textContent="Copy";cp.onclick=()=>{navigator.clipboard?.writeText(plain).then(()=>{cp.textContent="Copied"}).catch(()=>{})};act.append(cp)}
        head.append(act);card.append(head);
        if(activityReasoningInFlight.has(turn.messageID)&&steps.every(s=>!(s.text||"").trim())){const ld=document.createElement("p");ld.className="muted";ld.textContent="Loading full reasoning…";card.append(ld)}
        const list=document.createElement("div");list.className="insp-reasoning-steps";
        steps.forEach((step,idx)=>{const num=step.number||idx+1,tt=(step.title||"").trim(),bd=(step.text||"").trim(),showH=Boolean(tt)&&!(steps.length===1&&tt.toLowerCase()==="reasoning"&&Boolean(bd));
          const wrap=document.createElement("div");
          if(showH){const sh=document.createElement("div");sh.className="insp-reasoning-step-head";const sn=document.createElement("span");sn.className="insp-reasoning-step-num";sn.textContent=`${num}.`;const st=document.createElement("span");st.textContent=tt;sh.append(sn,st);wrap.append(sh)}
          if(bd){const p=document.createElement("p");p.className="insp-reasoning-body";p.textContent=bd;wrap.append(p)}
          list.append(wrap)});
        card.append(list);body.append(card)}
      panel.append(body);
      if(focusedEl&&typeof focusedEl.scrollIntoView==="function")requestAnimationFrame(()=>focusedEl.scrollIntoView({block:"nearest"}))}
    const toggleInspBtn=$("toggleInspector");if(toggleInspBtn)toggleInspBtn.onclick=()=>{if(activityInspectorOpen)closeActivityInspector();else if(openApprovals.length+openPrompts.length)openApproval();else openActivityInspector(activityInspectorMessageID)};
    """
}
