import Foundation

extension RemoteControlServer {
    static func applyingAutonomyWebAssets(_ template: String) -> String {
        template
            .replacingOccurrences(of: "__AUTONOMY_WEB_STYLES__", with: autonomyWebStyles)
            .replacingOccurrences(of: "__AUTONOMY_WEB_SCRIPT__", with: autonomyWebScript)
    }

    /// CSS rules for the Goals & Resource Leases sections inside `#tasksPanel`.
    static let autonomyWebStyles = """
    .goals-section .home-section-count,.leases-section .home-section-count{color:var(--secondary)}
    .goal-list,.lease-list{display:grid;gap:8px;margin:0;padding:0;list-style:none}
    .goal-card,.lease-row{display:grid;gap:6px;padding:10px 12px;border:1px solid var(--line);border-radius:11px;background:var(--surface)}
    .goal-head,.lease-head{display:flex;align-items:center;gap:8px;flex-wrap:wrap}.goal-title{font-size:14px;font-weight:600;flex:1;min-width:0;overflow-wrap:anywhere}
    .goal-pill{font-size:11px;font-weight:650;padding:2px 8px;border-radius:999px;background:#f2f4f7;color:#344054;text-transform:capitalize}
    .goal-pill.active,.goal-pill.running{color:#1e40af}.goal-pill.completed,.goal-pill.passed{color:#166534}.goal-pill.paused,.goal-pill.blocked{color:#9a4d00}.goal-pill.failed{color:#b91c1c}
    @media(prefers-color-scheme:dark){.goal-pill{background:rgba(255,255,255,.10);color:rgba(255,255,255,.86)}.goal-pill.active,.goal-pill.running{color:#93c5fd}.goal-pill.completed,.goal-pill.passed{color:#4ade80}.goal-pill.paused,.goal-pill.blocked{color:#fbbf24}.goal-pill.failed{color:#fca5a5}}
    .goal-progress{height:5px;border-radius:999px;background:var(--surface-2);overflow:hidden}.goal-progress>span{display:block;height:100%;background:var(--accent)}
    .goal-trip{padding:6px 8px;border-radius:8px;background:color-mix(in srgb,var(--orange) 14%,transparent);font-size:12px;line-height:1.35;color:var(--text)}
    .goal-milestones{display:grid;gap:4px;margin:2px 0 0;padding:0;list-style:none;font-size:12px;color:var(--secondary)}
    .goal-actions,.lease-actions{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-top:2px}
    .lease-memory{font-size:12px;color:var(--secondary);margin:0 0 6px}
    .control.danger{background:#b91c1c;border-color:#b91c1c;color:#fff}@media(prefers-color-scheme:dark){.control.danger{background:#dc2626;border-color:#dc2626;color:#fff}}
    """

    /// JS handlers for Goals (`/api/v1/home/goals`) and Resource Leases (`/api/v1/home/leases`).
    static let autonomyWebScript = #"""
    async function loadGoals(){const state=tasksState;if(!state||state.goalsLoading||state.goalsUnsupported)return;state.goalsLoading=true;
      try{const data=await api("/api/v1/home/goals"+(state.goalsRevision?`?revision=${encodeURIComponent(state.goalsRevision)}`:""));if(state!==tasksState||data.unchanged)return;
        if(Array.isArray(data.goals)){state.goals=data.goals;state.goalsRevision=data.revision||null;if(!state.taskID&&!state.viewID)renderTasks()}}
      catch(error){if(state===tasksState){if(error.status===404||error.status===405)state.goalsUnsupported=true;else setText($("tasksError"),`Couldn't load goals: ${error.message}`)}}
      finally{state.goalsLoading=false}}
    async function runGoalAction(goal,action){const state=tasksState;if(!state||state.goalsBusy)return;state.goalsBusy=goal.id;setText($("tasksError"),"");renderTasks();
      try{const data=await api(`/api/v1/home/goals/${encodeURIComponent(goal.id)}/${action}`,{method:"POST"});if(state!==tasksState)return;
        if(Array.isArray(data.goals)){state.goals=data.goals;state.goalsRevision=data.revision||null}loadLeases()}
      catch(error){if(state===tasksState)setText($("tasksError"),`Couldn't ${action} goal: ${error.message}`)}
      finally{if(state===tasksState){state.goalsBusy=null;if(!state.taskID&&!state.viewID)renderTasks()}}}
    function confirmGoalCancel(goal,control){const dialog=$("viewConfirm"),message=$("viewConfirmMessage"),keep=$("viewConfirmCancel"),go=$("viewConfirmGo");
      setText($("viewConfirmTitle"),`Cancel goal “${goal.title||"Untitled"}”?`);setText(message,"Cancelling releases its active leases and stops remaining milestones.");message.hidden=false;go.textContent="Cancel Goal";go.classList.add("danger");keep.textContent="Keep";dialog.returnValue="";
      dialog.onclose=()=>{dialog.onclose=null;go.classList.remove("danger");keep.textContent="Cancel";if(control.isConnected)control.focus();if(dialog.returnValue==="go")runGoalAction(goal,"cancel")};dialog.showModal();keep.focus()}
    function goalsSection(state){const items=state.goals;if(!Array.isArray(items)||!items.length)return null;const body=homeNode("div");
      if(!homeSectionCollapsed("goals")){const list=homeNode("ul","goal-list");
        for(const goal of items){const li=homeNode("li","goal-card"),head=homeNode("div","goal-head");
          head.append(homeNode("strong","goal-title",goal.title||"Untitled"),homeNode("span",`goal-pill ${goal.status||""}`,goal.status||"active"),homeNode("span","muted",`${goal.passedCount||0}/${goal.totalMilestones||0}`));li.append(head);
          if(goal.summary)li.append(homeNode("div","upcoming-detail",goal.summary));
          const bar=homeNode("div","goal-progress"),fill=homeNode("span");const pct=goal.totalMilestones>0?Math.round(((goal.passedCount||0)/goal.totalMilestones)*100):0;fill.style.width=`${pct}%`;bar.append(fill);li.append(bar);
          if(goal.tripDetail&&(goal.status==="blocked"||goal.status==="paused"))li.append(homeNode("div","goal-trip",goal.tripDetail));
          if(Array.isArray(goal.milestones)&&goal.milestones.length){const mlist=homeNode("ul","goal-milestones");
            for(const m of goal.milestones){const leaseTag=Array.isArray(m.requiredLeases)&&m.requiredLeases.length?` · leases: ${m.requiredLeases.join(", ")}`:"";const waitTag=m.waitingReason?` · ${m.waitingReason}`:"";mlist.append(homeNode("li","",`[${m.status||"pending"}] ${m.title||m.id}${leaseTag}${waitTag}`))}li.append(mlist)}
          if(goal.status==="active"||goal.status==="paused"||goal.status==="blocked"){const actions=homeNode("div","goal-actions");
            if(goal.status==="active"){const b=homeNode("button","control","Pause");b.type="button";b.disabled=state.goalsBusy===goal.id;b.onclick=()=>runGoalAction(goal,"pause");actions.append(b)}
            if(goal.status==="paused"||goal.status==="blocked"){const b=homeNode("button","control","Resume");b.type="button";b.disabled=state.goalsBusy===goal.id;b.onclick=()=>runGoalAction(goal,"resume");actions.append(b)}
            const c=homeNode("button","control","Cancel");c.type="button";c.disabled=state.goalsBusy===goal.id;c.onclick=()=>confirmGoalCancel(goal,c);actions.append(c);li.append(actions)}
          list.append(li)}body.append(list)}
      return homeSection("goals","Goals",items.length,"goal",body,true)}
    async function loadLeases(){const state=tasksState;if(!state||state.leasesLoading||state.leasesUnsupported)return;state.leasesLoading=true;
      try{const data=await api("/api/v1/home/leases"+(state.leasesRevision?`?revision=${encodeURIComponent(state.leasesRevision)}`:""));if(state!==tasksState||data.unchanged)return;
        if(Array.isArray(data.leases)){state.leases=data.leases;state.leaseDefinitions=data.definitions||[];state.leaseMemory=data.memory||null;state.leasesRevision=data.revision||null;if(!state.taskID&&!state.viewID)renderTasks()}}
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
    function leasesSection(state){const items=state.leases;if(!Array.isArray(items)||(!items.length&&!state.leaseMemory))return null;const body=homeNode("div");
      if(!homeSectionCollapsed("leases")){if(state.leaseMemory){const m=state.leaseMemory;body.append(homeNode("p","lease-memory",`RAM pressure: ${m.pressureLevel} · ${Number(m.availableGB||0).toFixed(1)} GB available (${m.admitsBuildSlot?"admits build slots":"deferring build slots"})`))}
        if(!items.length){body.append(homeNode("p","muted upcoming-empty","No active resource leases."))}
        else{const list=homeNode("ul","lease-list");for(const lease of items){const li=homeNode("li","lease-row"),head=homeNode("div","lease-head"),mins=Math.max(0,Math.round(((lease.expiresAt||0)-Date.now()/1000)/60));
          head.append(homeNode("strong","goal-title",lease.resource),homeNode("span","upcoming-meta",`${lease.ownerLabel||"owner"} · ${mins}m left`));
          const btn=homeNode("button","control","Release");btn.type="button";btn.disabled=state.leasesBusy===lease.id;btn.onclick=()=>confirmLeaseRelease(lease,btn);head.append(btn);li.append(head);list.append(li)}body.append(list)}}
      return homeSection("leases","Resource Leases",items.length,"lease",body,true)}
    """#
}
