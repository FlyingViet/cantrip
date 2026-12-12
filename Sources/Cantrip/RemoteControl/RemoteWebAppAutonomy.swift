import Foundation

extension RemoteControlServer {
    static func applyingAutonomyWebAssets(_ template: String) -> String {
        template
            .replacingOccurrences(of: "__AUTONOMY_WEB_STYLES__", with: autonomyWebStyles)
            .replacingOccurrences(of: "__AUTONOMY_WEB_SCRIPT__", with: autonomyWebScript)
    }

    /// CSS rules for the Decisions, Goals (with Telemetry diffs) & Resource Leases sections inside `#tasksPanel`.
    static let autonomyWebStyles = """
    .decisions-section .home-section-count,.goals-section .home-section-count,.leases-section .home-section-count{color:var(--secondary)}
    .decision-list,.goal-list,.lease-list{display:grid;gap:8px;margin:0;padding:0;list-style:none}
    .decision-card,.goal-card,.lease-row{display:grid;gap:6px;padding:10px 12px;border:1px solid var(--line);border-radius:11px;background:var(--surface)}
    .decision-card{border-color:color-mix(in srgb,var(--orange) 55%,var(--line))}
    .decision-meta{display:flex;align-items:center;gap:6px;flex-wrap:wrap;font-size:11.5px;color:var(--secondary)}
    .decision-timeout{font-size:11.5px;padding:4px 8px;border-radius:7px;background:color-mix(in srgb,var(--orange) 14%,transparent);color:var(--text)}
    .decision-options{display:grid;gap:6px;margin-top:2px}
    .decision-option{display:flex;align-items:center;justify-content:space-between;gap:8px;min-height:44px;padding:8px 12px;border-radius:9px;border:1px solid var(--line);background:var(--surface-2);color:var(--text);text-align:left;cursor:pointer;font-size:13px;font-weight:600}
    .decision-option.recommended{background:#2563eb;border-color:#2563eb;color:#fff}
    .decision-option:disabled{opacity:.6;cursor:default}
    .decision-option-sub{display:block;font-size:11.5px;font-weight:400;margin-top:2px}
    .decision-rec-tag{font-size:10px;font-weight:700;padding:2px 7px;border-radius:999px;background:rgba(0,0,0,.28);color:#fff;white-space:nowrap;flex-shrink:0}
    .decision-risk-high{font-size:11.5px;font-weight:650;padding:4px 8px;border-radius:7px;background:color-mix(in srgb,#dc2626 16%,transparent);border:1px solid color-mix(in srgb,#dc2626 42%,transparent);color:var(--text)}
    @media(prefers-color-scheme:dark){.decision-option.recommended{background:#6b8cff;border-color:#6b8cff;color:#0b1020}.decision-rec-tag{background:rgba(11,16,32,.18);color:#0b1020}}
    .goal-head,.lease-head{display:flex;align-items:center;gap:8px;flex-wrap:wrap}.goal-title{font-size:14px;font-weight:600;flex:1;min-width:0;overflow-wrap:anywhere}
    .goal-pill{font-size:11px;font-weight:650;padding:2px 8px;border-radius:999px;background:#f2f4f7;color:#344054;text-transform:capitalize}
    .goal-pill.active,.goal-pill.running{color:#1e40af}.goal-pill.completed,.goal-pill.passed{color:#166534}.goal-pill.paused,.goal-pill.blocked,.goal-pill.waitingDecision{color:#9a4d00}.goal-pill.failed{color:#b91c1c}
    @media(prefers-color-scheme:dark){.goal-pill{background:rgba(255,255,255,.10);color:rgba(255,255,255,.86)}.goal-pill.active,.goal-pill.running{color:#93c5fd}.goal-pill.completed,.goal-pill.passed{color:#4ade80}.goal-pill.paused,.goal-pill.blocked,.goal-pill.waitingDecision{color:#fbbf24}.goal-pill.failed{color:#fca5a5}}
    .goal-progress{height:5px;border-radius:999px;background:var(--surface-2);overflow:hidden}.goal-progress>span{display:block;height:100%;background:var(--accent)}
    .goal-telemetry{display:grid;gap:4px;padding:7px 9px;border-radius:8px;background:var(--surface-2);font-size:12px}
    .goal-telemetry.regressed{background:color-mix(in srgb,#dc2626 14%,transparent);border:1px solid color-mix(in srgb,#dc2626 38%,transparent)}
    .goal-telemetry-row{display:flex;align-items:center;justify-content:space-between;gap:8px;font-variant-numeric:tabular-nums}
    .goal-telemetry-delta{font-size:11px;font-weight:650;padding:1px 6px;border-radius:999px;background:rgba(127,127,127,.16);color:var(--text)}
    .goal-telemetry-delta.regressed{background:color-mix(in srgb,#dc2626 24%,transparent)}
    .goal-trip{padding:6px 8px;border-radius:8px;background:color-mix(in srgb,var(--orange) 14%,transparent);font-size:12px;line-height:1.35;color:var(--text)}
    .goal-milestones{display:grid;gap:4px;margin:2px 0 0;padding:0;list-style:none;font-size:12px;color:var(--secondary)}
    .goal-actions,.lease-actions{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-top:2px}
    .lease-memory{font-size:12px;color:var(--secondary);margin:0 0 6px}
    .control.danger{background:#b91c1c;border-color:#b91c1c;color:#fff}@media(prefers-color-scheme:dark){.control.danger{background:#dc2626;border-color:#dc2626;color:#fff}}
    """

    /// JS handlers for Decisions (`/api/v1/home/decisions`), Goals & Telemetry (`/api/v1/home/goals`), and Resource Leases (`/api/v1/home/leases`).
    static let autonomyWebScript = #"""
    async function loadDecisions(){const state=tasksState;if(!state||state.decisionsLoading||state.decisionsUnsupported)return;state.decisionsLoading=true;
      try{const data=await api("/api/v1/home/decisions"+(state.decisionsRevision?`?revision=${encodeURIComponent(state.decisionsRevision)}`:""));if(state!==tasksState||data.unchanged)return;
        if(Array.isArray(data.decisions)){state.decisions=data.decisions;state.decisionsRevision=data.revision||null;if(!state.taskID&&!state.viewID)renderTasks()}}
      catch(error){if(state===tasksState){if(error.status===404||error.status===405)state.decisionsUnsupported=true;else setText($("tasksError"),`Couldn't load decisions: ${error.message}`)}}
      finally{state.decisionsLoading=false}}
    async function resolveDecisionWeb(decision,option){const state=tasksState;if(!state||state.decisionsBusy)return;state.decisionsBusy=decision.id;setText($("tasksError"),"");renderTasks();
      try{const data=await api(`/api/v1/home/decisions/${encodeURIComponent(decision.id)}/resolve`,{method:"POST",body:JSON.stringify({optionID:option.id,source:"Web"})});if(state!==tasksState)return;
        if(Array.isArray(data.decisions)){state.decisions=data.decisions;state.decisionsRevision=data.revision||null}loadGoals();loadLeases()}
      catch(error){if(state===tasksState)setText($("tasksError"),`Couldn't submit decision: ${error.message}`)}
      finally{if(state===tasksState){state.decisionsBusy=null;if(!state.taskID&&!state.viewID)renderTasks()}}}
    function confirmDecisionHighRisk(decision,option,control){const dialog=$("viewConfirm"),message=$("viewConfirmMessage"),keep=$("viewConfirmCancel"),go=$("viewConfirmGo");
      setText($("viewConfirmTitle"),`Confirm high-risk choice “${option.label||option.id}”?`);setText(message,`Applies to ${decision.goalTitle||"Goal"} (${decision.title||"Decision"}).`);message.hidden=false;go.textContent="Confirm Choice";go.classList.add("danger");keep.textContent="Cancel";dialog.returnValue="";
      dialog.onclose=()=>{dialog.onclose=null;go.classList.remove("danger");keep.textContent="Cancel";if(control.isConnected)control.focus();if(dialog.returnValue==="go")resolveDecisionWeb(decision,option)};dialog.showModal();keep.focus()}
    function decisionsSection(state){const items=(Array.isArray(state.decisions)?state.decisions:[]).filter(d=>d.status==="pending");if(!items.length)return null;const body=homeNode("div");
      if(!homeSectionCollapsed("decisions")){const list=homeNode("ul","decision-list");
        for(const d of items){const li=homeNode("li","decision-card"),meta=homeNode("div","decision-meta");
          meta.append(homeNode("span","",d.goalTitle||"Goal"));
          if(d.milestoneID)meta.append(homeNode("span","",`· Pauses ${d.milestoneID} only`));
          li.append(meta,homeNode("strong","goal-title",d.title||"Decision needed"));
          if(d.contextSummary)li.append(homeNode("div","upcoming-detail",d.contextSummary));
          if(d.riskLevel==="low"&&d.allowTimeoutDefault&&d.expiresAt){const mins=Math.max(0,Math.round(((d.expiresAt||0)-Date.now()/1000)/60));
            const rec=(d.options||[]).find(o=>o.id===d.recommendedOptionID)||d.options?.[0];
            li.append(homeNode("div","decision-timeout",`⏱ Low-risk auto-default: “${rec?.label||"default"}” in ${mins}m`))}
          else if(d.riskLevel==="high"){li.append(homeNode("div","decision-risk-high","⚠ High risk · confirm before applying"))}
          else if(d.riskLevel==="low"){li.append(homeNode("div","decision-meta","Low risk · reversible"))}
          else{li.append(homeNode("div","decision-meta","Requires explicit tap · no auto-default"))}
          const opts=homeNode("div","decision-options");
          for(const opt of (d.options||[])){const isRec=opt.recommended===true||opt.id===d.recommendedOptionID;
            const btn=homeNode("button",`decision-option${isRec?" recommended":""}`);btn.type="button";btn.disabled=state.decisionsBusy===d.id;
            const textWrap=homeNode("span");textWrap.append(homeNode("span","",opt.label||opt.id));
            if(opt.detail)textWrap.append(homeNode("span","decision-option-sub",opt.detail));
            btn.append(textWrap);
            if(isRec)btn.append(homeNode("span","decision-rec-tag","Recommended"));
            btn.onclick=()=>d.riskLevel==="high"?confirmDecisionHighRisk(d,opt,btn):resolveDecisionWeb(d,opt);opts.append(btn)}
          li.append(opts);list.append(li)}body.append(list)}
      return homeSection("decisions","Decisions Waiting",items.length,"decision",body,true)}
    async function loadGoals(){const state=tasksState;if(!state||state.goalsLoading||state.goalsUnsupported)return;state.goalsLoading=true;
      try{const data=await api("/api/v1/home/goals"+(state.goalsRevision?`?revision=${encodeURIComponent(state.goalsRevision)}`:""));if(state!==tasksState||data.unchanged)return;
        if(Array.isArray(data.goals)){state.goals=data.goals;state.goalsRevision=data.revision||null;if(!state.taskID&&!state.viewID)renderTasks()}}
      catch(error){if(state===tasksState){if(error.status===404||error.status===405)state.goalsUnsupported=true;else setText($("tasksError"),`Couldn't load goals: ${error.message}`)}}
      finally{state.goalsLoading=false}}
    async function runGoalAction(goal,action){const state=tasksState;if(!state||state.goalsBusy)return;state.goalsBusy=goal.id;setText($("tasksError"),"");renderTasks();
      try{const data=await api(`/api/v1/home/goals/${encodeURIComponent(goal.id)}/${action}`,{method:"POST"});if(state!==tasksState)return;
        if(Array.isArray(data.goals)){state.goals=data.goals;state.goalsRevision=data.revision||null}loadDecisions();loadLeases()}
      catch(error){if(state===tasksState)setText($("tasksError"),`Couldn't ${action} goal: ${error.message}`)}
      finally{if(state===tasksState){state.goalsBusy=null;if(!state.taskID&&!state.viewID)renderTasks()}}}
    async function captureTelemetryWeb(goal){const state=tasksState;if(!state||state.goalsBusy)return;state.goalsBusy=goal.id;setText($("tasksError"),"");renderTasks();
      try{const data=await api(`/api/v1/home/goals/${encodeURIComponent(goal.id)}/telemetry`,{method:"POST"});if(state!==tasksState)return;
        if(Array.isArray(data.goals)){state.goals=data.goals;state.goalsRevision=data.revision||null}loadDecisions()}
      catch(error){if(state===tasksState)setText($("tasksError"),`Couldn't capture telemetry: ${error.message}`)}
      finally{if(state===tasksState){state.goalsBusy=null;if(!state.taskID&&!state.viewID)renderTasks()}}}
    function confirmGoalCancel(goal,control){const dialog=$("viewConfirm"),message=$("viewConfirmMessage"),keep=$("viewConfirmCancel"),go=$("viewConfirmGo");
      setText($("viewConfirmTitle"),`Cancel goal “${goal.title||"Untitled"}”?`);setText(message,"Cancelling releases its active leases and stops remaining milestones.");message.hidden=false;go.textContent="Cancel Goal";go.classList.add("danger");keep.textContent="Keep";dialog.returnValue="";
      dialog.onclose=()=>{dialog.onclose=null;go.classList.remove("danger");keep.textContent="Cancel";if(control.isConnected)control.focus();if(dialog.returnValue==="go")runGoalAction(goal,"cancel")};dialog.showModal();keep.focus()}
    function formatMetricNum(v){if(typeof v!=="number"||!Number.isFinite(v))return "err";return Math.round(v)===v&&Math.abs(v)<1e6?String(Math.round(v)):v.toFixed(1)}
    function goalsSection(state){const items=state.goals;if(!Array.isArray(items)||!items.length)return null;const body=homeNode("div");
      if(!homeSectionCollapsed("goals")){const list=homeNode("ul","goal-list");
        for(const goal of items){const li=homeNode("li","goal-card"),head=homeNode("div","goal-head");
          head.append(homeNode("strong","goal-title",goal.title||"Untitled"),homeNode("span",`goal-pill ${goal.status||""}`,goal.status||"active"),homeNode("span","muted",`${goal.passedCount||0}/${goal.totalMilestones||0}`));li.append(head);
          if(goal.summary)li.append(homeNode("div","upcoming-detail",goal.summary));
          const bar=homeNode("div","goal-progress"),fill=homeNode("span");const pct=goal.totalMilestones>0?Math.round(((goal.passedCount||0)/goal.totalMilestones)*100):0;fill.style.width=`${pct}%`;bar.append(fill);li.append(bar);
          const snaps=Array.isArray(goal.telemetrySnapshots)?goal.telemetrySnapshots:[];const latest=snaps.length?snaps[snaps.length-1]:null;
          if(latest&&Array.isArray(latest.samples)&&latest.samples.length){const box=homeNode("div",`goal-telemetry${latest.hasRegression?" regressed":""}`);
            box.append(homeNode("strong","",latest.hasRegression?"⚠ Telemetry regression detected":"✓ Telemetry KPIs"));
            for(const s of latest.samples){const row=homeNode("div","goal-telemetry-row");
              const unit=s.unit?` ${s.unit}`:"";const valText=typeof s.value==="number"?`${formatMetricNum(s.value)}${unit}`:"err";
              const glyph=s.regressed?"⚠":(typeof s.deltaPercent==="number"?(Math.abs(s.deltaPercent)<0.05?"=":(s.deltaPercent>0?"▲":"▼")):"✓");
              row.append(homeNode("span","",`${glyph} ${s.label||s.collectorID}`));
              const right=homeNode("span");right.append(homeNode("span","",valText+" "));
              if(typeof s.deltaPercent==="number"){const sign=s.deltaPercent>0?"+":"";const suffix=s.regressed?" Regressed":"";right.append(homeNode("span",`goal-telemetry-delta${s.regressed?" regressed":""}`,`${sign}${s.deltaPercent.toFixed(1)}%${suffix}`))}
              else if(s.regressed){right.append(homeNode("span","goal-telemetry-delta regressed","Regressed"))}
              row.append(right);box.append(row)}li.append(box)}
          if(goal.tripDetail&&(goal.status==="blocked"||goal.status==="paused"))li.append(homeNode("div","goal-trip",goal.tripDetail));
          if(Array.isArray(goal.milestones)&&goal.milestones.length){const mlist=homeNode("ul","goal-milestones");
            for(const m of goal.milestones){const stLabel=m.status==="waitingDecision"?"waiting decision":(m.status||"pending");const leaseTag=Array.isArray(m.requiredLeases)&&m.requiredLeases.length?` · leases: ${m.requiredLeases.join(", ")}`:"";const waitTag=m.waitingReason?` · ${m.waitingReason}`:"";mlist.append(homeNode("li","",`[${stLabel}] ${m.title||m.id}${leaseTag}${waitTag}`))}li.append(mlist)}
          if(goal.status==="active"||goal.status==="paused"||goal.status==="blocked"){const actions=homeNode("div","goal-actions");
            if(goal.status==="active"){const b=homeNode("button","control","Pause");b.type="button";b.disabled=state.goalsBusy===goal.id;b.onclick=()=>runGoalAction(goal,"pause");actions.append(b)}
            if(goal.status==="paused"||goal.status==="blocked"){const b=homeNode("button","control","Resume");b.type="button";b.disabled=state.goalsBusy===goal.id;b.onclick=()=>runGoalAction(goal,"resume");actions.append(b)}
            if(Array.isArray(goal.telemetryCollectors)&&goal.telemetryCollectors.length){const k=homeNode("button","control","Check KPIs");k.type="button";k.disabled=state.goalsBusy===goal.id;k.onclick=()=>captureTelemetryWeb(goal);actions.append(k)}
            const c=homeNode("button","control","Cancel");c.type="button";c.disabled=state.goalsBusy===goal.id;c.onclick=()=>confirmGoalCancel(goal,c);actions.append(c);li.append(actions)}
          list.append(li)}body.append(list)}
      return homeSection("goals","Goals",items.length,"goal",body,true)}
    async function loadLeases(){const state=tasksState;if(!state||state.leasesLoading||state.leasesUnsupported)return;state.leasesLoading=true;
      try{const data=await api("/api/v1/home/leases"+(state.leasesRevision?`?revision=${encodeURIComponent(state.leasesRevision)}`:""));if(state!==tasksState||data.unchanged)return;
        if(Array.isArray(data.leases)){state.leases=data.leases;state.leaseDefinitions=data.definitions||[];state.leaseMemory=data.memory||null;state.hardwareGates=data.hardwareGates||[];state.leasesRevision=data.revision||null;if(!state.taskID&&!state.viewID)renderTasks()}}
      catch(error){if(state===tasksState){if(error.status===404||error.status===405)state.leasesUnsupported=true;else setText($("tasksError"),`Couldn't load leases: ${error.message}`)}}
      finally{state.leasesLoading=false}}
    async function releaseLeaseWeb(lease){const state=tasksState;if(!state||state.leasesBusy)return;state.leasesBusy=lease.id;setText($("tasksError"),"");renderTasks();
      try{const data=await api(`/api/v1/home/leases/${encodeURIComponent(lease.id)}/release`,{method:"POST"});if(state!==tasksState)return;
        if(Array.isArray(data.leases)){state.leases=data.leases;state.leaseDefinitions=data.definitions||[];state.leaseMemory=data.memory||null;state.leasesRevision=data.revision||null}}
      catch(error){if(state===tasksState)setText($("tasksError"),`Couldn't release lease: ${error.message}`)}
      finally{if(state===tasksState){state.leasesBusy=null;if(!state.taskID&&!state.viewID)renderTasks()}}}
    function confirmLeaseRelease(lease,control){const dialog=$("viewConfirm"),message=$("viewConfirmMessage"),keep=$("viewConfirmCancel"),go=$("viewConfirmGo");
      setText($("viewConfirmTitle"),`Release lease “${lease.resource}”?`);setText(message,`Held by ${lease.ownerLabel||"active task"}.`);message.hidden=false;go.textContent="Release";go.classList.add("danger");keep.textContent="Keep";dialog.returnValue="";
      dialog.onclose=()=>{dialog.onclose=null;go.classList.remove("danger");keep.textContent="Cancel";if(control.isConnected)control.focus();if(dialog.returnValue==="go")releaseLeaseWeb(lease)};dialog.showModal();keep.focus()}
    function leasesSection(state){const items=state.leases,gates=Array.isArray(state.hardwareGates)?state.hardwareGates:[];if(!Array.isArray(items)||(!items.length&&!state.leaseMemory&&!gates.length))return null;const body=homeNode("div");
      if(!homeSectionCollapsed("leases")){if(state.leaseMemory){const m=state.leaseMemory;body.append(homeNode("p","lease-memory",`RAM pressure: ${m.pressureLevel} · ${Number(m.availableGB||0).toFixed(1)} GB available (${m.admitsBuildSlot?"admits build slots":"deferring build slots"})`))}
        if(Array.isArray(state.hardwareGates)&&state.hardwareGates.length){const gl=homeNode("ul","lease-list");for(const g of state.hardwareGates){const li=homeNode("li","lease-row"),head=homeNode("div","lease-head");
          const pillTone=g.admits?"completed":(g.dominantStatus==="Status unavailable"?"paused":"failed");
          head.append(homeNode("strong","goal-title",g.resource),homeNode("span",`goal-pill ${pillTone}`,g.dominantStatus));li.append(head);
          if(Array.isArray(g.checks)&&g.checks.length){const det=homeNode("details","upcoming-meta");det.append(homeNode("summary","",`${g.checks.length} hardware check${g.checks.length===1?"":"s"}`));
            for(const c of g.checks){det.append(homeNode("div","",`${c.state==="pass"?"✓":c.state==="unavailable"?"?":"⚠"} ${c.label}: ${c.detail}`))}li.append(det)}gl.append(li)}body.append(gl)}
        if(!items.length){body.append(homeNode("p","muted upcoming-empty","No active resource leases."))}
        else{const list=homeNode("ul","lease-list");for(const lease of items){const li=homeNode("li","lease-row"),head=homeNode("div","lease-head"),mins=Math.max(0,Math.round(((lease.expiresAt||0)-Date.now()/1000)/60));
          head.append(homeNode("strong","goal-title",lease.resource),homeNode("span","upcoming-meta",`${lease.ownerLabel||"owner"} · ${mins}m left`));
          const btn=homeNode("button","control","Release");btn.type="button";btn.disabled=state.leasesBusy===lease.id;btn.onclick=()=>confirmLeaseRelease(lease,btn);head.append(btn);li.append(head);list.append(li)}body.append(list)}}
      return homeSection("leases","Resource Leases",items.length,"lease",body,true)}
    async function loadTriggers(){const state=tasksState;if(!state||state.triggersLoading||state.triggersUnsupported)return;state.triggersLoading=true;
      try{const data=await api("/api/v1/home/triggers");if(state!==tasksState)return;
        if(Array.isArray(data.triggers)){state.triggers=data.triggers;if(!state.taskID&&!state.viewID)renderTasks()}}
      catch(error){if(state===tasksState){if(error.status===404||error.status===405)state.triggersUnsupported=true}}
      finally{state.triggersLoading=false}}
    async function triggerActionWeb(trig,action,body){const state=tasksState;if(!state||state.triggersBusy)return;state.triggersBusy=trig.id;renderTasks();
      try{if(action==="remove")await api(`/api/v1/home/triggers/${encodeURIComponent(trig.id)}`,{method:"DELETE"});
        else await api(`/api/v1/home/triggers/${encodeURIComponent(trig.id)}/${action}`,{method:"POST",body:body?JSON.stringify(body):"{}"});
        await loadTriggers()}
      catch(error){if(state===tasksState)setText($("tasksError"),`Trigger action failed: ${error.message}`)}
      finally{if(state===tasksState){state.triggersBusy=null;if(!state.taskID&&!state.viewID)renderTasks()}}}
    function triggersSection(state){const items=state.triggers;if(!Array.isArray(items)||!items.length)return null;const body=homeNode("div");
      if(!homeSectionCollapsed("triggers")){const list=homeNode("ul","lease-list");
        for(const t of items){const li=homeNode("li","lease-row"),head=homeNode("div","lease-head");
          const kindBadge=homeNode("span","goal-pill",t.kindLabel||t.kind);
          const stateBadge=homeNode("span",`goal-pill ${t.enabled?"active":"paused"}`,t.enabled?"Armed":"Paused");
          head.append(kindBadge,homeNode("strong","goal-title",t.name||"Trigger"),stateBadge);
          const lastStr=t.lastFiredAt?` · last fired ${new Date(t.lastFiredAt*1000).toLocaleTimeString([],{hour:"2-digit",minute:"2-digit"})}`:"";
          const meta=homeNode("div","upcoming-meta",`${t.conditionSummary||""} · cooldown ${t.cooldownSeconds||60}s${t.fireCount?` · fired ${t.fireCount}×`:""}${lastStr}`);
          const acts=homeNode("div","lease-actions");
          const tog=homeNode("button","control",t.enabled?"Pause":"Resume");tog.type="button";tog.disabled=state.triggersBusy===t.id;tog.onclick=()=>triggerActionWeb(t,"toggle",{enabled:!t.enabled});
          const tst=homeNode("button","control quiet","Test");tst.type="button";tst.disabled=state.triggersBusy===t.id;tst.onclick=()=>triggerActionWeb(t,"test",{});
          const rm=homeNode("button","control quiet","Remove");rm.type="button";rm.disabled=state.triggersBusy===t.id;rm.onclick=()=>{if(confirm(`Remove trigger “${t.name}”?`))triggerActionWeb(t,"remove")};
          acts.append(tog,tst,rm);li.append(head,meta,acts);list.append(li)}body.append(list)}
      return homeSection("triggers","Event Triggers",items.length,"trigger",body,true)}
    """#
}
