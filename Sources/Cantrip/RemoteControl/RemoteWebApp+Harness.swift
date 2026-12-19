import Foundation

extension RemoteControlServer {
    static func applyingHarnessWebAssets(_ template: String) -> String {
        template
            .replacingOccurrences(of: "__HARNESS_WEB_STYLES__", with: harnessWebStyles)
            .replacingOccurrences(of: "__HARNESS_SANDBOX_HTML__", with: harnessSandboxHTML)
            .replacingOccurrences(of: "__HARNESS_EFFICIENCY_HTML__", with: harnessEfficiencyHTML)
            .replacingOccurrences(of: "__HARNESS_WEB_SCRIPT__", with: harnessWebScript)
    }

    static let harnessEfficiencyHTML = """
    <dialog id="efficiencyDialog" aria-labelledby="efficiencyTitle"><div class="eff-head"><div class="grow"><strong id="efficiencyTitle">Efficiency &amp; Evals</strong><div id="efficiencyMeta" class="muted">Real local telemetry</div></div><select id="efficiencyDays" aria-label="Telemetry period"><option value="7">7d</option><option value="14">14d</option><option value="30">30d</option></select><button id="efficiencyRunEvals" type="button" class="control primary">Run Evals</button><button id="efficiencyClose" type="button" class="control">Done</button></div><div id="efficiencyError" role="alert" style="color:var(--orange);font-size:12px"></div><div id="efficiencyEmpty" class="eff-empty hidden"></div><div id="efficiencyKPIs" class="eff-kpis"></div><div class="eff-tabs" role="tablist" aria-label="Telemetry breakdown"><button type="button" role="tab" aria-selected="true" class="control eff-tab active" data-by="model">By Model</button><button type="button" role="tab" aria-selected="false" class="control eff-tab" data-by="tier">By Tier</button><button type="button" role="tab" aria-selected="false" class="control eff-tab" data-by="tab">By Tab</button><button type="button" role="tab" aria-selected="false" class="control eff-tab" data-by="hook">By Hook</button></div><div id="efficiencyBreakdown" class="eff-list" role="tabpanel"></div><div class="eff-eval-head"><strong>Deterministic Eval Suite</strong><span id="efficiencyEvalSummary" class="muted">Not run yet</span></div><div id="efficiencyEvalCases" class="eff-list"></div></dialog>
    """

    static let harnessSandboxHTML = """
    <fieldset id="sandboxBox" class="hidden"><legend>Seatbelt Sandbox (this tab)</legend>
    <label>Sandbox mode<select id="sandboxMode"><option value="inherit">Use project default</option><option value="off">Off</option><option value="workspace-write">Workspace Write</option><option value="workspace-write-offline">Workspace Offline</option></select></label>
    <span id="sandboxMeta" class="muted"></span>
    <div id="sandboxError" role="alert" style="color:var(--orange);font-size:12px"></div>
    <div class="tab-actions"><button id="sandboxTestBtn" type="button" class="control">Sandbox Test</button></div>
    <ul id="sandboxChecks" class="sandbox-checks"></ul>
    <details><summary class="muted">View Seatbelt Profile</summary><pre id="sandboxProfilePre"></pre></details>
    </fieldset>
    """

    static let harnessWebStyles = """
    .sandbox-pill{display:inline-flex;align-items:center;gap:4px;min-height:28px;padding:3px 9px;border-radius:999px;font-size:11.5px;font-weight:600;white-space:nowrap;border:1px solid var(--line);background:var(--surface)}
    .sandbox-pill.write{color:#1d4ed8;border-color:rgba(37,99,235,.42);background:rgba(37,99,235,.10)}
    .sandbox-pill.offline{color:#4338ca;border-color:rgba(79,70,229,.45);background:rgba(79,70,229,.12)}
    .sandbox-pill.off{color:#9a4d00;border-color:rgba(217,119,6,.55);background:rgba(217,119,6,.08)}
    @media(prefers-color-scheme:dark){.sandbox-pill.write{color:#93c5fd;border-color:rgba(147,197,253,.38);background:rgba(59,130,246,.16)}.sandbox-pill.offline{color:#a5b4fc;border-color:rgba(165,180,252,.42);background:rgba(99,102,241,.18)}.sandbox-pill.off{color:#fbbf24;border-color:rgba(251,191,36,.52);background:rgba(245,158,11,.10)}}
    @media(pointer:coarse){.sandbox-pill{min-height:44px;padding:0 12px}}
    #sandboxBox{display:grid;gap:8px;padding:10px 12px;border:1px solid var(--line);border-radius:10px;margin:0}
    #sandboxBox legend{font-weight:600;font-size:12.5px;padding:0 4px}
    #sandboxProfilePre{max-height:150px;overflow:auto;margin:6px 0 0;padding:8px;border-radius:8px;background:var(--surface);font:11px/1.4 ui-monospace,Menlo,monospace;white-space:pre}
    .sandbox-checks{display:grid;gap:4px;font-size:12px;margin:4px 0 0;padding:0;list-style:none}
    .sandbox-checks li.pass{color:var(--green)}.sandbox-checks li.fail{color:var(--orange)}
    #efficiencyDialog{width:min(calc(100% - 24px),760px);max-height:90vh;overflow:auto;padding:18px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}
    #efficiencyDialog::backdrop{background:rgba(0,0,0,.38)}
    .eff-head{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-bottom:12px}
    .eff-head button,.eff-tabs button{min-height:44px}
    .eff-empty{padding:12px;border-radius:10px;border:1px solid var(--line);background:var(--surface);font-size:13px;margin-bottom:12px}
    .eff-kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(175px,1fr));gap:10px;margin-bottom:14px}
    .eff-kpi{padding:10px 12px;border-radius:10px;border:1px solid var(--line);background:var(--surface);display:grid;gap:3px}
    .eff-kpi-label{font-size:11.5px;color:var(--secondary);font-weight:600}
    .eff-kpi-val{font-size:16px;font-weight:700;font-variant-numeric:tabular-nums}
    .eff-kpi-sub{font-size:11.5px;color:var(--secondary)}
    .eff-tabs{display:flex;gap:6px;margin:10px 0 8px}
    .eff-tab.active{background:#1d4ed8;border-color:#1d4ed8;color:#fff}
    @media(prefers-color-scheme:dark){.eff-tab.active{background:#2563eb;border-color:#3b82f6;color:#fff}}
    .eff-list{display:grid;gap:6px;margin-bottom:14px}
    .eff-row{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:8px 10px;border-radius:8px;border:1px solid var(--line);background:var(--surface);font-size:12.5px}
    .eff-roi{font-size:10.5px;font-weight:700;padding:1px 6px;border-radius:999px;background:rgba(217,119,6,.18);color:var(--orange);margin-left:6px}
    .eff-eval-head{display:flex;align-items:center;justify-content:space-between;gap:8px;margin:8px 0}
    .eff-case{padding:8px 10px;border-radius:8px;border:1px solid var(--line);background:var(--surface);font-size:12.5px}
    .eff-case summary{cursor:pointer;display:flex;align-items:center;gap:6px;font-weight:600}
    .eff-case pre{margin:6px 0 0;font:11.5px/1.4 ui-monospace,Menlo,monospace;color:var(--secondary);white-space:pre-wrap}
    """

    static let harnessWebScript = #"""
    let sandboxState=null;
    function sandboxLabel(m){return m==="workspace-write"?"Workspace Write":m==="workspace-write-offline"?"Workspace Offline":"Off"}
    function sandboxShort(m){return m==="workspace-write"?"Write":m==="workspace-write-offline"?"Offline":"Off"}
    function renderSandboxPill(session){const btn=$("tabSandboxPill");if(!btn)return;
      if(!session||!session.supportsSandbox||session.isLocalPrivate||session.isMuse){btn.classList.add("hidden");return}
      const mode=session.sandboxMode||"off";
      btn.classList.remove("hidden","write","offline","off");
      btn.classList.add(mode==="workspace-write"?"write":mode==="workspace-write-offline"?"offline":"off");
      btn.textContent=`🛡 ${sandboxShort(mode)}`;
      btn.title=`Seatbelt Sandbox: ${sandboxLabel(mode)} — open Tab Settings`;
      btn.setAttribute("aria-label",`Seatbelt sandbox ${sandboxLabel(mode)}`);
      btn.onclick=()=>editModelSettings(session)}
    async function loadTabSandbox(tabID){const box=$("sandboxBox");if(!box||!tabID)return;
      sandboxState={tabID,loading:true,data:null,report:null,error:""};renderTabSandbox();
      try{const data=await api(`/api/v1/sessions/${encodeURIComponent(tabID)}/sandbox`);
        if(!sandboxState||sandboxState.tabID!==tabID)return;
        sandboxState.data=data;sandboxState.error=""}
      catch(e){if(sandboxState&&sandboxState.tabID===tabID)sandboxState.error=e.message}
      finally{if(sandboxState&&sandboxState.tabID===tabID){sandboxState.loading=false;renderTabSandbox()}}}
    function renderTabSandbox(){const box=$("sandboxBox"),sel=$("sandboxMode"),meta=$("sandboxMeta"),err=$("sandboxError"),pre=$("sandboxProfilePre"),checks=$("sandboxChecks"),testBtn=$("sandboxTestBtn");
      if(!box)return;if(!sandboxState){box.classList.add("hidden");return}
      box.classList.remove("hidden");const d=sandboxState.data;
      if(sel&&d){const proj=sandboxLabel(d.projectDefault||"off");
        if(sel.options.length>=1)sel.options[0].textContent=`Use project default — ${proj}`;
        sel.value=d.tabOverride||"inherit";sel.disabled=Boolean(sandboxState.loading||sandboxState.saving)}
      if(meta)meta.textContent=d?(d.inheritedFromProject?`Inherited from project (${d.projectPath||"default"})`:d.verified?"Verified active via Seatbelt canary":`Effective: ${sandboxLabel(d.effectiveMode)}`):(sandboxState.loading?"Loading sandbox settings…":"");
      if(err)err.textContent=sandboxState.error||(d?.failClosedReason)||(d?.effectiveMode==="workspace-write-offline"&&d?.cloudBackendIncompatibleWithOffline?"Workspace Offline blocks all outbound network; switch Backend to Local Model or use Workspace Write.":"");
      if(pre)pre.textContent=d?.profile?.sbpl||"Seatbelt profile unavailable for this directory.";
      if(testBtn)testBtn.disabled=Boolean(sandboxState.testing);
      if(checks){checks.innerHTML="";if(sandboxState.report){for(const c of sandboxState.report.checks||[]){const li=document.createElement("li");li.className=c.passed?"pass":"fail";li.textContent=`${c.passed?"✓":"✗"} ${c.label} — ${c.actualOutcome}`;checks.append(li)}}}}
    if($("sandboxMode")){$("sandboxMode").onchange=async()=>{if(!sandboxState)return;const tabID=sandboxState.tabID,val=$("sandboxMode").value;
      sandboxState.saving=true;sandboxState.error="";renderTabSandbox();
      try{sandboxState.data=await api(`/api/v1/sessions/${encodeURIComponent(tabID)}/sandbox`,{method:"POST",body:JSON.stringify({mode:val==="inherit"?null:val})});await refresh()}
      catch(e){if(sandboxState&&sandboxState.tabID===tabID)sandboxState.error=e.message}
      finally{if(sandboxState&&sandboxState.tabID===tabID){sandboxState.saving=false;renderTabSandbox()}}}}
    if($("sandboxTestBtn")){$("sandboxTestBtn").onclick=async()=>{if(!sandboxState||sandboxState.testing)return;
      sandboxState.testing=true;sandboxState.error="";renderTabSandbox();
      try{const mode=sandboxState.data?.effectiveMode==="workspace-write"?"workspace-write":"workspace-write-offline";
        sandboxState.report=await api("/api/v1/sandbox/test",{method:"POST",body:JSON.stringify({mode})})}
      catch(e){if(sandboxState)sandboxState.error=e.message}
      finally{if(sandboxState){sandboxState.testing=false;renderTabSandbox()}}}}
    if($("policySandboxTestBtn")){$("policySandboxTestBtn").onclick=async()=>{const btn=$("policySandboxTestBtn"),out=$("policySandboxOut");
      if(!btn||!out)return;btn.disabled=true;out.textContent="Running kernel Seatbelt self-test…";
      try{const r=await api("/api/v1/sandbox/test",{method:"POST",body:JSON.stringify({mode:"workspace-write-offline"})});
        const ok=(r.checks||[]).filter(c=>c.passed).length;
        out.textContent=`${r.passed?"PASS":"FAIL"} · ${ok}/${(r.checks||[]).length} checks (${r.durationMS}ms): `+(r.checks||[]).map(c=>`${c.passed?"✓":"✗"} ${c.label}`).join(" · ")}
      catch(e){out.textContent=`Sandbox test failed: ${e.message}`}
      finally{btn.disabled=false}}}
    let effState={days:7,by:"model",summary:null,evalReport:null,running:false,error:""};
    function fmtEffPct(v){return v===null||v===undefined?null:`${(v*100).toFixed(1)}%`}
    function fmtEffMS(v){if(v===null||v===undefined)return null;if(v>=60000)return `${(v/60000).toFixed(1)}m`;if(v>=1000)return `${(v/1000).toFixed(1)}s`;return `${v}ms`}
    function fmtEffUSD(v){if(v===null||v===undefined)return null;return v<0.1?`$${v.toFixed(3)}`:`$${v.toFixed(2)}`}
    function fmtEffTok(i,o){if(i===null&&o===null||i===undefined&&o===undefined)return"Not recorded";const c=n=>n>=1e6?`${(n/1e6).toFixed(2)}M`:n>=1e3?`${(n/1e3).toFixed(1)}k`:String(n||0);return`${c(i||0)} in / ${c(o||0)} out`}
    function renderEfficiency(){const err=$("efficiencyError"),empty=$("efficiencyEmpty"),kpis=$("efficiencyKPIs"),br=$("efficiencyBreakdown"),es=$("efficiencyEvalSummary"),ec=$("efficiencyEvalCases"),runBtn=$("efficiencyRunEvals"),meta=$("efficiencyMeta");
      if(!kpis)return;if(err)err.textContent=effState.error||"";if(runBtn){runBtn.disabled=effState.running;runBtn.textContent=effState.running?"Running Evals…":"Run Evals"}
      const s=effState.summary;
      if(meta)meta.textContent=s?`Updated ${new Date(s.generatedAt).toLocaleTimeString()} · Real local telemetry`:"Loading real local telemetry…";
      kpis.innerHTML="";br.innerHTML="";
      if(s){const isEmpty=s.turnCount===0&&s.handoffCount===0&&s.hookEvaluations===0&&s.specialistConsultCount===0;
        if(empty){empty.classList.toggle("hidden",!isEmpty);empty.textContent=`No telemetry in this period (last ${s.days} days). Complete turns or run deterministic evals below.`}
        const tiles=[
          ["Tokens & Cache Hit",fmtEffTok(s.totalInputTokens,s.totalOutputTokens),fmtEffPct(s.cacheHitRate)?`${fmtEffPct(s.cacheHitRate)} cached`:(s.turnCount===0?"No telemetry in this period":"Not recorded by this backend")],
          ["Turn Pass & Cost",fmtEffPct(s.turnPassRate)||"Not enough data",[s.turnCount?`${s.succeededTurnCount||0}/${s.turnCount} solved`:"No turns",fmtEffUSD(s.costPerSolvedTurnUSD)?`${fmtEffUSD(s.costPerSolvedTurnUSD)}/solved`:null,s.smartRoutedTurnCount?`${s.smartRoutedTurnCount} smart`:null].filter(Boolean).join(" · ")],
          ["Median Wall Time",fmtEffMS(s.medianWallClockMS)||"Not enough data",s.p95WallClockMS?`p95 ${fmtEffMS(s.p95WallClockMS)} · ${s.turnCount} turns`:`${s.turnCount} turns recorded`],
          ["Turns / Handoff",s.avgTurnsToDone!=null?s.avgTurnsToDone.toFixed(1):"Not enough data",s.handoffCount?`${s.handoffCount} handoffs`:"No handoffs in period"],
          ["Done-When 1st-Pass",fmtEffPct(s.doneWhenFirstPassRate)||"Not enough data",s.doneWhenCheckedCount?`${s.doneWhenFirstPassCount}/${s.doneWhenCheckedCount} first try`:"No checked handoffs yet"],
          ["Hook Catch Rate",fmtEffPct(s.hookCatchRate)||"Not enough data",s.hookEvaluations?`${s.hookCatches}/${s.hookEvaluations} catches`:"No hook evaluations"],
          ["Fallbacks & Consults",fmtEffPct(s.fallbackRate)||"Not enough data",`${s.fallbackTurnCount} fallbacks · ${s.specialistConsultCount} consults${s.fallbackReasonSummary?` · ${s.fallbackReasonSummary}`:''}`]
        ];
        for(const[l,v,sub]of tiles){const d=document.createElement("div");d.className="eff-kpi";d.innerHTML=`<span class="eff-kpi-label"></span><span class="eff-kpi-val"></span><span class="eff-kpi-sub"></span>`;d.children[0].textContent=l;d.children[1].textContent=v;d.children[2].textContent=sub;kpis.append(d)}
        const rows=effState.by==="model"?s.byModel:effState.by==="tier"?(s.byTier||[]):effState.by==="tab"?s.byTab:s.byHook;
        if(!rows||!rows.length){const p=document.createElement("div");p.className="muted";p.textContent=`No ${effState.by} telemetry recorded in the last ${s.days} days.`;br.append(p)}
        else for(const r of rows){const row=document.createElement("div");row.className="eff-row";const left=document.createElement("div"),right=document.createElement("span");right.className="muted";
          if(effState.by==="model"){const cps=fmtEffUSD(r.costPerSolvedTurnUSD);left.textContent=`${r.backend} · ${r.model} — ${r.turns} turns, pass ${fmtEffPct(r.passRate)||"n/a"}, cache ${fmtEffPct(r.cacheHitRate)||"n/a"}${cps?`, ${cps}/solved`:""}, fallbacks ${r.fallbackCount}`;right.textContent=fmtEffMS(r.medianWallClockMS)||"n/a"}
          else if(effState.by==="tier"){const cps=fmtEffUSD(r.costPerSolvedTurnUSD);left.textContent=`${r.label} — ${r.turns} turns${r.smartRoutedTurns?` (${r.smartRoutedTurns} smart)`:""}, pass ${fmtEffPct(r.passRate)||"n/a"}, cache ${fmtEffPct(r.cacheHitRate)||"n/a"}${cps?`, ${cps}/solved`:""}`;right.textContent=fmtEffMS(r.medianWallClockMS)||"n/a"}
          else if(effState.by==="tab"){left.textContent=`${r.tabKey} (${r.tabKind}) — ${r.turns} turns, ${r.handoffs} handoffs, 1st-pass ${fmtEffPct(r.doneWhenFirstPassRate)||"n/a"}`;right.textContent=fmtEffMS(r.medianWallClockMS)||"n/a"}
          else{left.textContent=`${r.hookEvent} · ${r.hookKey} — ${r.evaluations} evals, ${r.catches} catches (${fmtEffPct(r.catchRate)||"0%"})`;if(r.lowROI){const b=document.createElement("span");b.className="eff-roi";b.textContent="Low ROI";left.append(b)}right.textContent=fmtEffMS(r.avgDurationMS)||"n/a"}
          row.append(left,right);br.append(row)}}
      if(ec){ec.innerHTML="";const rep=effState.evalReport;
        if(es)es.textContent=rep?`${rep.passed?"PASS":"FAIL"} · ${rep.passedCount}/${(rep.cases||[]).length} · ${rep.durationMS}ms`:"Not run yet";
        if(rep){for(const c of rep.cases||[]){const det=document.createElement("details");det.className="eff-case";if(!c.passed)det.open=true;
          const sum=document.createElement("summary");sum.textContent=`${c.passed?"✓":"✗"} [${c.suite}] ${c.label} (${c.durationMS}ms)`;
          const pre=document.createElement("pre");pre.textContent=c.detail;det.append(sum,pre);ec.append(det)}}
        else{const p=document.createElement("div");p.className="muted";p.textContent="Click Run Evals to verify policy rules, Seatbelt EPERM isolation, hooks, and Home protocol bloat ceilings.";ec.append(p)}}}
    async function loadEfficiency(){effState.error="";renderEfficiency();
      try{const[sum,lat]=await Promise.all([api(`/api/v1/telemetry/summary?days=${effState.days}&by=${effState.by}`),api("/api/v1/eval/latest")]);
        effState.summary=sum;effState.evalReport=lat.report||null;effState.running=Boolean(lat.running)}
      catch(e){effState.error=e.message}renderEfficiency()}
    if($("homeEfficiency")){$("homeEfficiency").onclick=()=>{$("efficiencyDialog")?.showModal();loadEfficiency()}}
    if($("efficiencyClose")){$("efficiencyClose").onclick=()=>$("efficiencyDialog")?.close()}
    if($("efficiencyDays")){$("efficiencyDays").onchange=()=>{effState.days=Number($("efficiencyDays").value)||7;loadEfficiency()}}
    document.querySelectorAll(".eff-tab").forEach(btn=>{btn.onclick=()=>{effState.by=btn.dataset.by||"model";document.querySelectorAll(".eff-tab").forEach(b=>{const active=b===btn;b.classList.toggle("active",active);b.setAttribute("aria-selected",active?"true":"false")});loadEfficiency()}});
    if($("efficiencyRunEvals")){$("efficiencyRunEvals").onclick=async()=>{if(effState.running)return;effState.running=true;effState.error="";renderEfficiency();
      try{effState.evalReport=await api("/api/v1/eval/run",{method:"POST",body:JSON.stringify({suite:"all"})})}
      catch(e){effState.error=e.message}finally{effState.running=false;renderEfficiency()}}}
    """#
}
