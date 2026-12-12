import Foundation

extension RemoteControlServer {
    static func applyingHarnessWebAssets(_ template: String) -> String {
        template
            .replacingOccurrences(of: "__HARNESS_WEB_STYLES__", with: harnessWebStyles)
            .replacingOccurrences(of: "__HARNESS_SANDBOX_HTML__", with: harnessSandboxHTML)
            .replacingOccurrences(of: "__HARNESS_WEB_SCRIPT__", with: harnessWebScript)
    }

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
    """
}
