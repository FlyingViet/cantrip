import Foundation

extension RemoteControlServer {
    static func applyingSettingsWebAssets(_ template: String) -> String {
        template
            .replacingOccurrences(of: "__SETTINGS_WEB_STYLES__", with: webAppSettingsStyles)
            .replacingOccurrences(of: "__SETTINGS_WEB_SCRIPT__", with: webAppSettingsScript)
    }

    /// Responsive CSS for the 7-page Mac Settings dialog in the browser Remote:
    /// wide (`>= 640px`) sidebar + search + detail pane; narrow (`< 640px`) category list with
    /// top-left Back push navigation, 44px touch targets, WCAG contrast, and scope pills.
    static let webAppSettingsStyles = #"""
    #macSettingsEditor{width:min(calc(100% - 24px),860px);max-height:92vh;overflow:hidden;padding:0;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#macSettingsEditor[open]{display:flex;flex-direction:column}#macSettingsEditor::backdrop{background:rgba(0,0,0,.35)}#macSettingsEditor button,#macSettingsEditor .backend-link{min-height:44px}#macSettingsEditor :focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    .settings-top{flex:none;padding:0 18px;border-bottom:1px solid var(--line);background:Canvas}.settings-top .tasks-bar{position:static;padding:10px 0}.settings-pending{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin:0 0 8px;padding:6px 10px;border:1px solid var(--orange);border-radius:10px;background:var(--surface);font-variant-numeric:tabular-nums}
    #macSettingsBody{flex:1;min-height:0;overflow:hidden;display:flex;flex-direction:column}
    .settings-shell{flex:1;min-height:0;display:flex;overflow:hidden}
    .settings-sidebar{flex:none;width:236px;overflow-y:auto;padding:12px;border-right:1px solid var(--line);display:flex;flex-direction:column;gap:8px;background:var(--surface)}
    .settings-search{width:100%;box-sizing:border-box;min-height:40px;padding:6px 10px;border:1px solid var(--line);border-radius:8px;background:Canvas;color:var(--text);font-size:14px}
    .settings-nav{display:flex;flex-direction:column;gap:4px}
    .settings-nav-btn{width:100%;display:flex;flex-direction:column;align-items:flex-start;gap:2px;padding:8px 10px;border:1px solid transparent;border-radius:9px;background:transparent;color:var(--text);text-align:left;cursor:pointer;font:inherit}
    .settings-nav-btn:hover{background:Canvas}.settings-nav-btn[aria-current="page"]{background:Canvas;border-color:var(--accent);font-weight:600}
    .settings-nav-sub{font-size:11.5px;color:var(--secondary);font-weight:400}
    .settings-detail{flex:1;min-width:0;overflow-y:auto;padding:14px 18px 22px}
    .settings-back-bar{display:none;align-items:center;gap:8px;margin:0 0 10px}
    .settings-back-btn{display:inline-flex;align-items:center;gap:4px}
    .settings-page>h3{margin:4px 0 8px;font-size:16px}.settings-section{margin:10px 0;padding:2px 12px;border:1px solid var(--line);border-radius:10px;background:var(--surface)}.settings-section-head{display:flex;align-items:center;justify-content:space-between;gap:8px;margin:10px 0 6px}.settings-section-head>h4{margin:0;font-size:13px}.settings-scope{font-size:11.5px;color:var(--secondary);padding:2px 7px;border-radius:999px;border:1px solid var(--line);white-space:nowrap}.settings-scope.warning{color:var(--orange);border-color:var(--orange)}
    .settings-section>summary{display:flex;align-items:center;gap:8px;min-height:44px;cursor:pointer}.settings-section>summary:before{content:"›";width:12px;color:var(--tertiary);font-size:17px;transition:transform .12s}.settings-section[open]>summary:before{transform:rotate(90deg)}.settings-section>summary .muted{margin-left:auto;max-width:55%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .settings-advanced-box{margin:12px 0;padding:4px 12px 8px;border:1px solid var(--line);border-radius:10px;background:var(--surface)}.settings-advanced-box>summary{min-height:44px;display:flex;align-items:center;gap:8px;font-weight:600;cursor:pointer}
    .settings-search-hit{width:100%;display:flex;flex-direction:column;gap:2px;padding:8px 10px;border:1px solid var(--line);border-radius:8px;background:Canvas;color:var(--text);text-align:left;cursor:pointer;font:inherit}.settings-search-hit .warn{color:var(--orange)}
    .settings-field{display:grid;gap:4px;padding:10px 0;border-top:1px solid var(--line)}.settings-section>.settings-section-head+.settings-field{border-top:0}.settings-field.highlighted{background:rgba(10,132,255,.12);border-radius:8px;padding:10px 8px}.settings-row{display:flex;flex-wrap:wrap;align-items:center;gap:8px 10px}.settings-row>label{flex:1 1 160px;min-width:0}
    .settings-field input[type=checkbox]{flex:none;width:22px;height:22px;margin:0}.settings-field input[type=range]{flex:1 1 160px}.settings-field .wide{flex:1 1 220px;min-width:0}.settings-field textarea.wide{flex-basis:100%;min-height:80px}.settings-field input[type=number],.settings-field input.port{width:110px}
    .settings-field select,.settings-field input:not([type=checkbox]):not([type=range]),.settings-field textarea{box-sizing:border-box;height:auto;max-width:100%;min-height:36px;padding:6px 8px;border:1px solid var(--line);border-radius:7px;background:Canvas;color:var(--text);font-size:14px}.settings-field :disabled{opacity:.55;cursor:default}
    .settings-help,.settings-note,.settings-footer{margin:0;color:var(--secondary);font-size:12px;overflow-wrap:anywhere}.settings-footer{padding:0 0 10px}.settings-problem{margin:0;color:var(--orange);font-size:12px}.settings-problem:empty{display:none}
    .settings-info{margin:0;overflow-wrap:anywhere}.settings-info .settings-label{color:var(--secondary)}.settings-info.warning,.settings-info.warning .settings-label{color:var(--orange)}.settings-info.error,.settings-info.error .settings-label{color:var(--red)}.settings-value{min-width:48px;text-align:right;font-variant-numeric:tabular-nums}
    .control.destructive{color:var(--red)}.settings-result{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-top:4px;padding:8px;border:1px solid var(--line);border-radius:8px}.settings-result>p,.settings-result>strong{flex-basis:100%;margin:0}.settings-result textarea{flex:1 1 220px;min-height:36px;font:12px ui-monospace,Menlo,monospace;user-select:all}
    @media(max-width:639px){.settings-shell{flex-direction:column}.settings-sidebar{width:auto;border-right:0;flex:1}.settings-shell[data-mobile="list"] .settings-detail{display:none}.settings-shell[data-mobile="detail"] .settings-sidebar{display:none}.settings-shell[data-mobile="detail"] .settings-back-bar{display:flex}}
    """#

    /// Client-side 7-page Settings projection, 10-to-7 migration, nested Advanced disclosures,
    /// scope badges, and prerequisite-aware unified Search for the browser Remote.
    static let webAppSettingsScript = #"""
    let macSettingsState=null,macSettingsSupported=false;
    const SETTINGS_V2_KEY="cantrip.settings.lastPage.v2",SETTINGS_LEGACY_KEY="cantrip.settings.lastPage";
    const SETTINGS_7_DESTINATIONS=[
      {id:"devices",title:"Devices",summary:"Remote Control, QR pairing, Watch and View Mac",legacy:"macs"},
      {id:"general",title:"General",summary:"Interface, startup, CLI and updates",legacy:"appearance"},
      {id:"models",title:"Models",summary:"Active backend, models, tiers and backups",legacy:"models"},
      {id:"workspace",title:"Workspace & Memory",summary:"Home, tabs, memory vault, Muse and resources",legacy:"home"},
      {id:"tools",title:"Tools & Integrations",summary:"MCP, Skills, Hooks, GitHub and OpenAI API",legacy:"tools"},
      {id:"voice",title:"Voice & Alerts",summary:"Full-Duplex Voice brain and spoken replies",legacy:"voice"},
      {id:"privacy",title:"Privacy & Safety",summary:"Location, personal context, Policy, Sandbox and Secrets",legacy:"location"}
    ];
    const SETTINGS_NATIVE_SEARCH=[
      {id:"native.desktop",title:"View Mac & Mac Permissions",subtitle:"Screen Recording, Accessibility, and remote desktop",destination:"devices",scope:"thisMac",keywords:["view mac","desktop","screen","accessibility","permissions"],action:"desktop"},
      {id:"native.usage",title:"Usage Limits",subtitle:"Plan quotas, usage percentages, and reset times",destination:"models",scope:"allTabs",keywords:["usage","limits","quota","reset","plan","copilot","claude","codex"]},
      {id:"native.backends",title:"Agent Backends & Sign-ins",subtitle:"Ready backends and Add another backend setup",destination:"models",scope:"allTabs",keywords:["backends","claude","copilot","codex","sign in"],action:"backends"},
      {id:"native.acpProfiles",title:"ACP Profiles",subtitle:"Agent Client Protocol stdio CLI profiles",destination:"models",scope:"allTabs",isAdvanced:true,keywords:["acp","profiles","agents","opencode","gemini","cursor","kiro","advanced"]},
      {id:"native.buildResources",title:"Build Resources",subtitle:"Heavy build queue, build root, and resource limits",destination:"workspace",scope:"allTabs",isAdvanced:true,keywords:["build","builds","resources","queue","slots","advanced"]},
      {id:"native.mcp",title:"Connectors",subtitle:"Discover apps and manage connected accounts",destination:"tools",scope:"allTabs",keywords:["mcp","servers","integrations","connectors"],action:"mcp"},
      {id:"native.skills",title:"Skills & Rules",subtitle:"Shared skills synced across all backends",destination:"tools",scope:"allTabs",keywords:["skills","rules","library"],action:"skills"},
      {id:"native.hooks",title:"Cantrip Hooks",subtitle:"Deterministic lifecycle hooks and repo trust",destination:"tools",scope:"allTabs",isAdvanced:true,keywords:["hooks","trust","automation","advanced"]},
      {id:"native.policy",title:"Agent Policy & Privacy Gate",subtitle:"Allow/ask/deny guardrails and Privacy Gate routing",destination:"privacy",scope:"allTabs",keywords:["policy","privacy","gate","enforce","observe","rules"],action:"policy"},
      {id:"native.secrets",title:"Secrets Broker",subtitle:"Zero-exposure Bitwarden & Keychain credential names",destination:"privacy",scope:"allTabs",keywords:["secrets","bitwarden","keychain","credentials"],action:"secrets"},
      {id:"native.sandbox",title:"Verified Seatbelt Sandbox",subtitle:"Per-tab macOS kernel sandbox enforcement",destination:"privacy",scope:"allTabs",isAdvanced:true,keywords:["sandbox","seatbelt","workspace-write","offline","advanced"]}
    ];
    function migrateWebSettingsPage(raw){
      const key=String(raw||"").trim().toLowerCase();
      if(SETTINGS_7_DESTINATIONS.some(d=>d.id===key))return key;
      if(key==="macs"||key==="connection")return "devices";
      if(key==="home"||key==="memory")return "workspace";
      if(key==="notifications"||key==="alerts")return "voice";
      if(key==="location"||key==="safety")return "privacy";
      if(key==="appearance"||key==="about")return "general";
      return null;
    }
    function restoreWebSettingsPage(){
      try{
        const v2=migrateWebSettingsPage(localStorage[SETTINGS_V2_KEY]);if(v2)return v2;
        const legacy=migrateWebSettingsPage(localStorage[SETTINGS_LEGACY_KEY]);if(legacy)return legacy;
      }catch{}
      return "devices";
    }
    function saveWebSettingsPage(id){
      const meta=SETTINGS_7_DESTINATIONS.find(d=>d.id===id);
      try{localStorage[SETTINGS_V2_KEY]=id;if(meta)localStorage[SETTINGS_LEGACY_KEY]=meta.legacy}catch{}
    }
    function macSettingsScopeLabel(scope,mac){
      const host=mac||"your Mac";
      if(scope==="thisMac")return "This Mac";
      if(scope==="allPairedDevices")return "Affects all paired devices";
      return `All tabs on ${host}`;
    }
    // Project 8 immutable wire page IDs onto 7 semantic destinations (single canonical editable occurrence, zero empty groups).
    function projectMacSettings(data,values,filterVisible=true){
      const buckets={};for(const d of SETTINGS_7_DESTINATIONS)buckets[d.id]={id:d.id,primary:[],advanced:[]};
      const add=(dest,adv,scope,wirePage,section,fields)=>{
        // The browser can look at a cluster but has no key to approve with, so it never offers to.
        fields=fields.filter(f=>f.key!=="cluster.enroll");
        const kept=filterVisible?fields.filter(f=>macSettingVisible(f,values)):fields;
        if(!kept.length)return;
        const item={id:`${wirePage}/${section.id}${adv?"/adv":""}`,wirePage,wireSection:section.id,scope,isAdvanced:adv,section:{...section,fields:kept}};
        (adv?buckets[dest].advanced:buckets[dest].primary).push(item);
      };
      for(const page of data?.pages||[]){
        for(const section of page.sections||[]){
          const key=`${page.id}/${section.id}`;
          if(key==="appearance/panel"||key==="about/startup"||key==="about/cli")add("general",false,"thisMac",page.id,section,section.fields||[]);
          else if(key==="models/defaults"){
            add("models",false,"allTabs",page.id,section,(section.fields||[]).filter(f=>f.key!=="allowActions"));
            add("privacy",false,"allTabs",page.id,{id:"autonomy",scopeLabel:section.scopeLabel,title:"Autonomy & action consent",footer:"Every tool call is still checked against Agent Policy and Privacy Gate."},(section.fields||[]).filter(f=>f.key==="allowActions"));
          }
          else if(key==="models/duplexVoice")add("voice",false,"thisMac",page.id,section,section.fields||[]);
          else if(key==="models/acp")add("models",true,"allTabs",page.id,section,section.fields||[]);
          else if(page.id==="models")add("models",false,"allTabs",page.id,section,section.fields||[]);
          else if(key==="home/home"||key==="home/tabs"||key==="memory/memory"||key==="tools/muse")add("workspace",false,"allTabs",page.id,section,section.fields||[]);
          else if(key==="home/childTabs"||key==="home/builds"||key==="about/simulators"||key==="about/storage")add("workspace",true,"allTabs",page.id,section,section.fields||[]);
          else if(key==="tools/endpoint"||key==="tools/skills")add("tools",false,"allTabs",page.id,section,section.fields||[]);
          else if(key==="tools/codeMode"||key==="tools/cli")add("tools",true,"allTabs",page.id,section,section.fields||[]);
          else if(key==="macs/remote"){
            const ports=new Set(["remoteControlPort","remoteLANPort"]);
            add("devices",false,"allPairedDevices",page.id,section,(section.fields||[]).filter(f=>!ports.has(f.key)));
            add("devices",true,"thisMac",page.id,{id:"remotePorts",scopeLabel:section.scopeLabel,title:"Network ports",footer:"Loopback HTTP port for Tailscale Serve and optional fixed LAN direct port."},(section.fields||[]).filter(f=>ports.has(f.key)));
          }
          else if(key==="macs/pairing"||key==="macs/watch"||key==="about/access")add("devices",false,"thisMac",page.id,section,section.fields||[]);
          else if(page.id==="macs")add("devices",false,"thisMac",page.id,section,section.fields||[]);
          else if(key==="location/mac"||key==="memory/context")add("privacy",false,"allTabs",page.id,section,section.fields||[]);
          else add(migrateWebSettingsPage(page.id)||"general",false,"allTabs",page.id,section,section.fields||[]);
        }
      }
      return buckets;
    }
    function filterWebSettingsDestinations(rawQuery){
      const terms=String(rawQuery||"").trim().toLowerCase().split(" ").filter(Boolean);
      if(!terms.length)return SETTINGS_7_DESTINATIONS;
      return SETTINGS_7_DESTINATIONS.filter(d=>{const hay=`${d.title} ${d.summary}`.toLowerCase();return terms.every(t=>hay.includes(t))});
    }
    function searchMacSettings(rawQuery,data,values){
      const terms=String(rawQuery||"").trim().toLowerCase().split(" ").filter(Boolean);
      if(!terms.length)return [];
      const mac=data?.mac||"your Mac",hits=[],seen=new Set(),allByKey={};
      for(const p of data?.pages||[])for(const s of p.sections||[])for(const f of s.fields||[])if(!allByKey[f.key])allByKey[f.key]=f;
      const matches=parts=>{const text=parts.join(" ").toLowerCase();return terms.every(t=>text.includes(t))};
      const projected=projectMacSettings(data,values,false);
      for(const d of SETTINGS_7_DESTINATIONS){
        for(const item of [...projected[d.id].primary,...projected[d.id].advanced]){
          const sLabel=item.section.scopeLabel||macSettingsScopeLabel(item.scope,mac);
          for(const f of item.section.fields){
            if(!matches([f.label,f.help||"",item.section.title||"",d.title,item.isAdvanced?"advanced":"",sLabel]))continue;
            const id="field."+f.key;if(seen.has(id))continue;seen.add(id);
            const vis=macSettingVisible(f,values);
            let prereq="",prereqKey=null;
            if(!vis&&f.visibleWhen){prereqKey=f.visibleWhen.key;prereq=`Requires ${allByKey[prereqKey]?.label||prereqKey} to be turned on`}
            hits.push({id,title:f.label,subtitle:prereq||(item.isAdvanced?`${d.title} › Advanced › ${item.section.title}`:`${d.title} › ${item.section.title}`),
              destination:d.id,isAdvanced:item.isAdvanced,sectionID:item.section.link?`${item.wirePage}/${item.wireSection}`:null,
              fieldKey:vis?f.key:prereqKey,scopeLabel:sLabel,prerequisiteHint:prereq||null});
          }
        }
      }
      for(const n of SETTINGS_NATIVE_SEARCH){
        const meta=SETTINGS_7_DESTINATIONS.find(d=>d.id===n.destination),sLabel=macSettingsScopeLabel(n.scope,mac);
        if(!matches([n.title,n.subtitle,meta?.title||"",sLabel,...n.keywords]))continue;
        if(seen.has(n.id))continue;seen.add(n.id);
        hits.push({id:n.id,title:n.title,subtitle:n.subtitle,destination:n.destination,isAdvanced:Boolean(n.isAdvanced),scopeLabel:sLabel,action:n.action||null});
      }
      return hits;
    }
    $("tabMacSettings").onclick=()=>{if(tabSaving||movingTab)return;$("tabEditor").close();editingTab=null;openMacSettings()};
    $("macSettingsDone").onclick=()=>$("macSettingsEditor").close();$("macSettingsReload").onclick=()=>loadMacSettings();
    $("macSettingsKeep").onclick=()=>answerMacSettingsPending("keep");$("macSettingsUndo").onclick=()=>answerMacSettingsPending("revert");
    $("macSettingsEditor").addEventListener("close",()=>{const state=macSettingsState;if(state){clearTimeout(state.timer);clearTimeout(state.tick)}macSettingsState=null});
    function openMacSettings(){
      macSettingsState={data:null,errors:{},error:"",queue:{},saving:false,loading:false,running:null,answering:false,result:null,
        open:new Set(),advancedOpen:new Set(),nodes:{},timer:null,tick:null,deadline:0,pendingID:null,
        activeDest:restoreWebSettingsPage(),mobileView:"detail",search:"",highlightKey:null};
      $("macSettingsError").textContent="";$("macSettingsStatus").textContent="";$("macSettingsPending").classList.add("hidden");$("macSettingsBody").replaceChildren(el("p","muted","Loading…"));$("macSettingsEditor").showModal();loadMacSettings();
    }
    // Another cluster member's own settings, read and changed through this Mac.
    function macSettingsPath(state){return `/api/v1/settings${state.device?`?device=${encodeURIComponent(state.device)}`:""}`}
    function openMacSettingsDevice(device){const state=macSettingsState;if(!state)return;Object.assign(state,{device,data:null,errors:{},error:"",queue:{},result:null,search:"",activeDest:device?"general":"devices",mobileView:"detail"});
      $("macSettingsBody").replaceChildren(el("p","muted","Loading…"));$("macSettingsStatus").textContent="";if(state.loading){state.loading=false}loadMacSettings()}
    function noteMacSettings(listed){macSettingsSupported=listed?.supportsSettings===true;$("tabMacSettings").classList.toggle("hidden",!macSettingsSupported);const state=macSettingsState;
      if(state?.data&&!state.device&&typeof listed?.settingsRevision==="string"&&listed.settingsRevision!==state.data.revision&&!state.saving&&!state.running&&!state.answering)loadMacSettings()}
    async function loadMacSettings(){const state=macSettingsState;if(!state||state.loading)return;clearTimeout(state.timer);state.loading=true;let retry=false;
      const device=state.device;try{const data=await api(macSettingsPath(state));if(macSettingsState!==state||state.device!==device)return;state.error="";showMacSettings(state,data)}
      catch(error){if(macSettingsState!==state||state.device!==device)return;retry=error.status!==404;
        state.error=error.status===404&&device?(error.message||"That device has sent no settings."):error.status===404?"Update Cantrip on the Mac to change its settings here.":state.data?`Can't reach the Mac (${error.message}). Still trying…`:(error.message||"The Mac's settings aren't available.");renderMacSettings()}
      finally{if(macSettingsState===state){state.loading=false;if(retry){clearTimeout(state.timer);state.timer=setTimeout(loadMacSettings,2000)}}}}
    function showMacSettings(state,data){if(!data||!Array.isArray(data.pages))return;state.data=data;const pending=data.pending,seconds=Math.max(0,Number(pending?.secondsLeft)||0);
      clearTimeout(state.timer);if(pending)state.timer=setTimeout(loadMacSettings,5000);state.deadline=pending?Date.now()+seconds*1000:0;if(pending&&pending.id!==state.pendingID)$("macSettingsStatus").textContent=`${pending.summary} is undone in ${seconds} seconds unless you keep it.`;
      state.pendingID=pending?.id||null;renderMacSettings()}
    function macSettingsValues(data){const values={};for(const page of data?.pages||[])for(const section of page.sections||[])for(const field of section.fields||[])values[field.key]=field.type==="secret"?field.isSet===true:field.value;return values}
    function macSettingVisible(field,values){const rule=field.visibleWhen;return !rule||!Array.isArray(rule.values)||rule.values.some(value=>value===values[rule.key])}
    function macSettingID(...parts){return "macSetting-"+parts.filter(Boolean).join("-").replace(/[^A-Za-z0-9_-]/g,"_")}
    function macSettingNumber(text){const trimmed=String(text).trim();return /^-?[0-9]+$/.test(trimmed)?Number(trimmed):trimmed}
    function macSettingAmount(field,value){return field.format==="percent"?`${Math.round(value*100)}%`:`${Number(value.toFixed(2))}${field.unit?" "+field.unit:""}`}
    async function loadMacHooksStatus(state){
      if(state.hooksLoading)return;
      state.hooksLoading=true;
      try{const h=await api("/api/v1/hooks");if(macSettingsState!==state)return;state.hooks=h;state.hooksError=""}
      catch(err){if(macSettingsState!==state)return;state.hooks=null;state.hooksError=err?.message||"Could not read Cantrip Hooks"}
      finally{if(macSettingsState===state){state.hooksLoading=false;renderMacSettings()}}
    }
    async function toggleMacHooks(state,enabled){
      state.hooksBusy=true;state.hooksError="";renderMacSettings();
      try{const h=await api("/api/v1/hooks",{method:"POST",body:JSON.stringify({enabled})});if(macSettingsState!==state)return;state.hooks=h}
      catch(err){if(macSettingsState!==state)return;state.hooksError=err?.message||"Could not update Cantrip Hooks"}
      finally{if(macSettingsState===state){state.hooksBusy=false;renderMacSettings()}}
    }
    async function loadMacSandboxStatus(state){
      try{const sb=await api("/api/v1/sandbox/status");if(macSettingsState!==state)return;state.sandbox=sb;state.sandboxError="";renderMacSettings()}
      catch(err){if(macSettingsState!==state)return;state.sandbox=null;state.sandboxError=err?.message||"Could not read sandbox status";renderMacSettings()}
    }
    async function loadMacUsageSummary(state){
      if(state.usageLoading)return;
      state.usageLoading=true;
      try{const u=await api("/api/v1/copilot/usage");if(macSettingsState!==state)return;state.usage=u;state.usageError=""}
      catch(err){if(macSettingsState!==state)return;state.usage=null;state.usageError=err?.message||"Usage limits unavailable"}
      finally{if(macSettingsState===state){state.usageLoading=false;renderMacSettings()}}
    }
    async function loadMacACPProfiles(state){
      if(state.acpLoading)return;
      state.acpLoading=true;
      try{const p=await api("/api/v1/acp/profiles");if(macSettingsState!==state)return;state.acp=p;state.acpError=""}
      catch(err){if(macSettingsState!==state)return;state.acp=null;state.acpError=err?.message||"ACP profiles unavailable"}
      finally{if(macSettingsState===state){state.acpLoading=false;renderMacSettings()}}
    }
    async function mutateMacACPProfiles(state,payload,onSuccess){
      state.acpBusy=true;state.acpError="";renderMacSettings();
      try{
        const res=await api("/api/v1/acp/profiles",{method:"POST",body:JSON.stringify(payload)});
        if(macSettingsState!==state)return;
        state.acp=res;state.acpMessage=res.message||"";
        if(typeof onSuccess==="function")onSuccess(res);
        await loadMacSettings();
      }catch(err){if(macSettingsState!==state)return;state.acpError=err?.message||"Could not update ACP profiles"}
      finally{if(macSettingsState===state){state.acpBusy=false;renderMacSettings()}}
    }
    function selectMacSettingsDestination(state,id,options={}){
      state.activeDest=id;saveWebSettingsPage(id);state.mobileView="detail";
      state.highlightKey=options.fieldKey||null;
      if(options.isAdvanced)state.advancedOpen.add(id);
      if(options.sectionID)state.open.add(options.sectionID);
      if(options.clearSearch)state.search="";
      if(id==="privacy"&&!state.sandbox&&!state.sandboxError)loadMacSandboxStatus(state);
      renderMacSettings();
    }
    function triggerWebNativeAction(action){
      if(action==="mcp"&&typeof openMCP==="function"){$("macSettingsEditor").close();openMCP()}
      else if(action==="skills"&&typeof openSkills==="function"){$("macSettingsEditor").close();openSkills()}
      else if(action==="backends"&&typeof openBackends==="function"){$("macSettingsEditor").close();openBackends()}
      else if(action==="policy"&&typeof openPolicy==="function"){$("macSettingsEditor").close();openPolicy()}
      else if(action==="secrets"&&typeof openSecrets==="function"){$("macSettingsEditor").close();openSecrets()}
      else if(action==="desktop"&&typeof openDesktop==="function"){$("macSettingsEditor").close();openDesktop()}
    }
    function renderMacSettingsSectionBox(state,item,mac){
      const section=item.section,id=`${item.wirePage}/${item.wireSection}`,title=el(section.link?"strong":"h4","",section.title||"");
      title.id=macSettingID("section",id);
      const scopeText=section.scopeLabel||macSettingsScopeLabel(item.scope,mac);
      let box;
      if(section.link){
        box=el("details","settings-section");box.open=state.open.has(id);
        box.ontoggle=()=>{if(box.open)state.open.add(id);else state.open.delete(id)};
        const summary=el("summary");summary.id=macSettingID("summary",id);state.nodes[summary.id]=summary;
        summary.append(title);if(section.summary)summary.append(el("span","muted",section.summary));box.append(summary);
      }else{
        box=el("div","settings-section");box.setAttribute("role","group");
        const head=el("div","settings-section-head");head.append(title,el("span",`settings-scope${item.scope==="allPairedDevices"&&!section.scopeLabel?" warning":""}`,scopeText));
        box.append(head);
      }
      box.setAttribute("aria-labelledby",title.id);
      for(const field of section.fields)box.append(macSettingField(state,field));
      if(section.footer)box.append(el("p","settings-footer",section.footer));
      return box;
    }
    function renderMacSettings(){const state=macSettingsState;if(!state)return;$("macSettingsError").textContent=state.error||"";renderMacSettingsPending(state);const data=state.data;if(!data){if(state.device&&state.error){const back=el("button","control settings-back-btn","‹ Back to all devices");back.type="button";back.onclick=()=>openMacSettingsDevice(null);$("macSettingsBody").replaceChildren(back)}return}
      $("macSettingsTitle").textContent=data.mac?`Mac Settings · ${data.mac}`:"Mac Settings";
      const active=document.activeElement,activeID=Object.keys(state.nodes).find(id=>state.nodes[id]===active),
        draft=activeID&&active._saved!==undefined&&active.value!==active._saved?{value:active.value,start:active.selectionStart,end:active.selectionEnd}:null;
      const body=$("macSettingsBody"),scroll=body.scrollTop,values=macSettingsValues(data),buckets=projectMacSettings(data,values,true);
      state.nodes={};
      const shell=el("div","settings-shell");shell.setAttribute("data-mobile",state.mobileView||"detail");
      const sidebar=el("aside","settings-sidebar");sidebar.setAttribute("aria-label","Settings categories");
      const searchInput=document.createElement("input");searchInput.type="search";searchInput.className="settings-search";
      searchInput.id="macSettingsSearch";searchInput.placeholder="Search settings";searchInput.setAttribute("aria-label","Search settings");
      searchInput.value=state.search||"";searchInput._saved=searchInput.value;state.nodes[searchInput.id]=searchInput;
      searchInput.oninput=()=>{state.search=searchInput.value;renderMacSettings()};
      if(state.device){const back=el("button","control settings-back-btn","‹ Back to all devices");back.type="button";back.id="macSettingsDeviceBack";state.nodes[back.id]=back;back.onclick=()=>openMacSettingsDevice(null);sidebar.append(back)}
      sidebar.append(searchInput);
      if((state.search||"").trim()){
        const destMatches=filterWebSettingsDestinations(state.search),hits=searchMacSettings(state.search,data,values);
        const list=el("div","settings-nav");list.setAttribute("role","list");
        if(!destMatches.length&&!hits.length)list.append(el("p","muted",`No settings match "${state.search}".`));
        else{
          for(const d of destMatches){
            const btn=el("button","settings-search-hit");btn.type="button";btn.id=macSettingID("hit-dest",d.id);state.nodes[btn.id]=btn;
            btn.append(el("strong","",d.title),el("span","settings-nav-sub",d.summary),el("span","settings-nav-sub","Category"));
            btn.onclick=()=>selectMacSettingsDestination(state,d.id,{clearSearch:true});
            list.append(btn);
          }
          for(const hit of hits){
            const btn=el("button","settings-search-hit");btn.type="button";btn.id=macSettingID("hit",hit.id);state.nodes[btn.id]=btn;
            btn.append(el("strong","",hit.title),el("span",hit.prerequisiteHint?"settings-nav-sub warn":"settings-nav-sub",hit.subtitle),el("span","settings-nav-sub",hit.scopeLabel));
            btn.onclick=()=>{if(hit.action)triggerWebNativeAction(hit.action);else selectMacSettingsDestination(state,hit.destination,{isAdvanced:hit.isAdvanced,sectionID:hit.sectionID,fieldKey:hit.fieldKey,clearSearch:true})};
            list.append(btn);
          }
        }
        sidebar.append(list);
      }else{
        const nav=el("nav","settings-nav");nav.setAttribute("aria-label","Settings destinations");
        for(const d of SETTINGS_7_DESTINATIONS){
          const btn=el("button","settings-nav-btn");btn.type="button";btn.id=macSettingID("dest",d.id);state.nodes[btn.id]=btn;
          if(state.activeDest===d.id)btn.setAttribute("aria-current","page");
          btn.append(el("span","",d.title),el("span","settings-nav-sub",d.summary));
          btn.onclick=()=>selectMacSettingsDestination(state,d.id);
          nav.append(btn);
        }
        sidebar.append(nav);
      }
      const detail=el("div","settings-detail");
      const backBar=el("div","settings-back-bar"),backBtn=el("button","control settings-back-btn","← Settings");
      backBtn.type="button";backBtn.id="macSettingsBack";state.nodes[backBtn.id]=backBtn;
      backBtn.onclick=()=>{state.mobileView="list";renderMacSettings()};backBar.append(backBtn);detail.append(backBar);
      const destMeta=SETTINGS_7_DESTINATIONS.find(d=>d.id===state.activeDest)||SETTINGS_7_DESTINATIONS[0];
      const bucket=buckets[destMeta.id];
      const pageNode=el("section","settings-page"),heading=el("h3","",destMeta.title);
      heading.id=macSettingID("page",destMeta.id);pageNode.setAttribute("aria-labelledby",heading.id);pageNode.append(heading);
      // Promote Usage Limits near the top of Models (and fetch once when opened).
      if(destMeta.id==="models"){
        if(!state.usage&&!state.usageError&&!state.usageLoading)loadMacUsageSummary(state);
        const uBox=el("div","settings-section"),uHead=el("div","settings-section-head");
        uHead.append(el("h4","","Usage Limits"),el("span","settings-scope",macSettingsScopeLabel("allTabs",data.mac)));
        const summaryParts=[];
        if(state.usage?.copilot?.premiumRequests?.percentUsed!=null)summaryParts.push(`Copilot: ${Math.round(state.usage.copilot.premiumRequests.percentUsed)}% used`);
        if(state.usage?.claude?.fiveHour?.percentUsed!=null)summaryParts.push(`Claude 5h: ${Math.round(state.usage.claude.fiveHour.percentUsed)}% used`);
        if(state.usage?.codex?.primary?.percentUsed!=null)summaryParts.push(`Codex: ${Math.round(state.usage.codex.primary.percentUsed)}% used`);
        const uText=state.usageError?state.usageError:(summaryParts.length?summaryParts.join(" · "):state.usage?"All backend plan quotas within limits.":"Checking usage limits…");
        const uRow=el("div","settings-row"),uBtn=el("button","control","Refresh Usage Limits");uBtn.type="button";uBtn.onclick=()=>loadMacUsageSummary(state);
        uRow.append(el("p","settings-help",uText),uBtn);uBox.append(uHead,uRow);pageNode.append(uBox);
      }
      for(const item of bucket.primary)pageNode.append(renderMacSettingsSectionBox(state,item,data.mac));
      const advancedExtras=[];
      // Native Web tool shortcuts & power controls inside their canonical destinations (never duplicating manifest fields).
      if(destMeta.id==="models"){
        if(state.advancedOpen.has("models")&&!state.acp&&!state.acpError&&!state.acpLoading)loadMacACPProfiles(state);
        const aBox=el("div","settings-section"),aHead=el("div","settings-section-head");
        aHead.append(el("h4","","ACP Agent Profiles (JSON-RPC stdio)"),el("span","settings-scope",macSettingsScopeLabel("allTabs",data.mac)));
        aBox.append(aHead);
        if(state.acpError)aBox.append(el("p","settings-problem",state.acpError));
        if(state.acpMessage)aBox.append(el("p","settings-help",state.acpMessage));
        const resetACPDraft=()=>{state.acpEditID=null;state.acpEditPresetID=null;state.acpDraftName="";state.acpDraftExe="";state.acpDraftArgs="";state.acpDraftWorkdir="";state.acpDraftEnv="";state.acpExistingEnvKeys=[];state.acpRemoveEnvKeys=new Set()};
        const list=state.acp?.profiles||[];
        if(!list.length){
          aBox.append(el("p","settings-help","No ACP profiles configured yet. Detect OpenCode, Gemini CLI, Cursor Agent, or Kiro, or add any custom ACP CLI below."));
        }else{
          for(const prof of list){
            const row=el("div","settings-field"),line=el("div","settings-row");
            const badge=prof.available?"Ready":"Not found";
            const isDef=state.acp?.defaultProfileID===prof.id;
            const envNote=prof.envKeys?.length?` · Env: ${prof.envKeys.join(", ")}`:"";
            line.append(el("strong","",prof.name),el("span","muted",`${prof.commandSummary||prof.executable} · ${badge}${envNote}`));
            const editBtn=el("button","control","Edit");editBtn.type="button";editBtn.disabled=state.acpBusy;
            editBtn.setAttribute("aria-label",`Edit ${prof.name}`);
            editBtn.onclick=()=>{
              state.acpEditID=prof.id;state.acpEditPresetID=prof.presetID||null;
              state.acpDraftName=prof.name;state.acpDraftExe=prof.executable;
              state.acpDraftArgs=(prof.arguments||[]).join(" ");
              state.acpDraftWorkdir=prof.workingDirectory||"";
              state.acpDraftEnv="";state.acpExistingEnvKeys=prof.envKeys||[];state.acpRemoveEnvKeys=new Set();
              state.acpError="";renderMacSettings();
            };
            const defBtn=el("button","control",isDef?"Default":"Set Default");
            defBtn.type="button";defBtn.disabled=state.acpBusy||isDef;
            defBtn.setAttribute("aria-label",isDef?`${prof.name} is default`:`Set ${prof.name} as default`);
            defBtn.onclick=()=>mutateMacACPProfiles(state,{action:"setDefault",id:prof.id});
            const delBtn=el("button","control destructive","Remove");delBtn.type="button";delBtn.disabled=state.acpBusy;
            delBtn.setAttribute("aria-label",`Remove ${prof.name}`);
            delBtn.onclick=()=>{
              const note=isDef?` Because "${prof.name}" is your default ACP agent, new ACP tabs will return to Automatic.`:"";
              if(!confirm(`Remove ACP agent "${prof.name}" from this Mac?${note}`))return;
              mutateMacACPProfiles(state,{action:"delete",id:prof.id},()=>{if(state.acpEditID===prof.id)resetACPDraft()});
            };
            line.append(editBtn,defBtn,delBtn);row.append(line);aBox.append(row);
          }
        }
        const formBox=el("div","settings-field");
        const mkInput=(id,labelText,val,placeholder,onVal)=>{
          const wrap=el("div","settings-row"),lbl=document.createElement("label");lbl.htmlFor=id;lbl.textContent=labelText;
          const inp=document.createElement("input");inp.id=id;inp.placeholder=placeholder;inp.value=val||"";inp.oninput=()=>onVal(inp.value);
          wrap.append(lbl,inp);return wrap;
        };
        formBox.append(
          mkInput("acpDraftName","Display name",state.acpDraftName,"OpenCode",v=>{state.acpDraftName=v}),
          mkInput("acpDraftExe","Executable",state.acpDraftExe,"opencode or /usr/local/bin/agent",v=>{state.acpDraftExe=v}),
          mkInput("acpDraftArgs","Arguments",state.acpDraftArgs,"acp",v=>{state.acpDraftArgs=v}),
          mkInput("acpDraftWorkdir","Working directory (optional)",state.acpDraftWorkdir,"/path/to/project",v=>{state.acpDraftWorkdir=v})
        );
        if((state.acpExistingEnvKeys||[]).length){
          const envKeep=el("div","settings-row");envKeep.append(el("span","muted","Saved env (uncheck to remove): "));
          for(const key of state.acpExistingEnvKeys){
            const lbl=document.createElement("label"),cb=document.createElement("input");cb.type="checkbox";
            cb.checked=!(state.acpRemoveEnvKeys&&state.acpRemoveEnvKeys.has(key));
            cb.onchange=()=>{if(!state.acpRemoveEnvKeys)state.acpRemoveEnvKeys=new Set();if(cb.checked)state.acpRemoveEnvKeys.delete(key);else state.acpRemoveEnvKeys.add(key)};
            lbl.append(cb,document.createTextNode(" "+key));envKeep.append(lbl);
          }
          formBox.append(envKeep);
        }
        const envRow=el("div","settings-row"),envLbl=document.createElement("label");envLbl.htmlFor="acpDraftEnv";envLbl.textContent="Environment (KEY=VALUE, one per line)";
        const envTa=document.createElement("textarea");envTa.id="acpDraftEnv";envTa.rows=2;envTa.placeholder="API_KEY=...";envTa.value=state.acpDraftEnv||"";
        envTa.oninput=()=>{state.acpDraftEnv=envTa.value};
        envRow.append(envLbl,envTa);formBox.append(envRow);
        const btnRow=el("div","settings-row");
        const saveBtn=el("button","control",state.acpEditID?"Save Changes":"Add Profile");saveBtn.type="button";saveBtn.disabled=state.acpBusy;
        saveBtn.onclick=()=>{
          const n=(state.acpDraftName||"").trim(),e=(state.acpDraftExe||"").trim(),a=(state.acpDraftArgs||"").trim(),w=(state.acpDraftWorkdir||"").trim();
          if(!n||!e){state.acpError="Enter both display name and executable.";renderMacSettings();return}
          const envMap={};
          for(const rawLine of String(state.acpDraftEnv||"").split(/\r?\n/)){
            const line=rawLine.trim();if(!line||line.startsWith("#"))continue;
            const idx=line.indexOf("=");if(idx<=0){state.acpError="Environment lines must use KEY=VALUE format.";renderMacSettings();return}
            envMap[line.slice(0,idx).trim()]=line.slice(idx+1);
          }
          const prof={name:n,executable:e,arguments:a?a.split(/\s+/):[]};
          if(state.acpEditID)prof.id=state.acpEditID;
          if(state.acpEditPresetID)prof.presetID=state.acpEditPresetID;
          if(w)prof.workingDirectory=w;
          if(Object.keys(envMap).length)prof.environment=envMap;
          if(state.acpRemoveEnvKeys&&state.acpRemoveEnvKeys.size)prof.removeEnvKeys=Array.from(state.acpRemoveEnvKeys);
          mutateMacACPProfiles(state,{action:"upsert",profile:prof},()=>resetACPDraft());
        };
        btnRow.append(saveBtn);
        if(state.acpEditID){
          const cancelBtn=el("button","control","Cancel Edit");cancelBtn.type="button";cancelBtn.disabled=state.acpBusy;
          cancelBtn.onclick=()=>{resetACPDraft();renderMacSettings()};btnRow.append(cancelBtn);
        }
        const detBtn=el("button","control","Auto-Detect Presets");detBtn.type="button";detBtn.disabled=state.acpBusy;
        detBtn.onclick=()=>mutateMacACPProfiles(state,{action:"detect"});
        btnRow.append(detBtn);formBox.append(btnRow);aBox.append(formBox);
        const presets=state.acp?.presets||[];
        if(presets.length){
          const pRow=el("div","settings-field");pRow.append(el("p","settings-help","Known presets (click to review/edit before saving):"));
          const pLine=el("div","settings-row");
          for(const pre of presets){
            const b=el("button","control",pre.installed?`Use ${pre.name} (Detected)`:`Use ${pre.name}`);
            b.type="button";b.disabled=state.acpBusy;b.setAttribute("aria-label",`Use ${pre.name} preset`);
            b.onclick=()=>{
              state.acpEditID=pre.id;state.acpEditPresetID=pre.id;state.acpDraftName=pre.name;
              state.acpDraftExe=pre.resolvedExecutable||pre.executable||pre.id;
              state.acpDraftArgs=(pre.arguments||[]).join(" ");state.acpDraftWorkdir="";state.acpDraftEnv="";
              state.acpExistingEnvKeys=[];state.acpRemoveEnvKeys=new Set();state.acpError="";renderMacSettings();
            };
            pLine.append(b);
          }
          pRow.append(pLine);aBox.append(pRow);
        }
        advancedExtras.push(aBox);
      }
      if(destMeta.id==="tools"){
        if(state.advancedOpen.has("tools")&&!state.hooks&&!state.hooksError&&!state.hooksLoading)loadMacHooksStatus(state);
        const hBox=el("div","settings-section"),hHead=el("div","settings-section-head");
        hHead.append(el("h4","","Cantrip Hooks"),el("span","settings-scope",macSettingsScopeLabel("allTabs",data.mac)));
        const hList=state.hooks?.hooks||[],trusted=state.hooks?.trustedRepos||[],pendingTrusts=state.hooks?.pendingRepoTrusts||[];
        const hText=state.hooksError?`Hooks unavailable: ${state.hooksError}`:state.hooks?`${state.hooks.enabled?"Enabled":"Disabled"} · ${hList.length} hook(s) · ${trusted.length} trusted repo(s)${pendingTrusts.length?` · ${pendingTrusts.length} pending approval`:""}`:"Expand to inspect and toggle Cantrip Hooks.";
        const hRow=el("div","settings-row");hRow.append(el("p","settings-help",hText));
        if(state.hooks){
          const tog=el("button","control",state.hooks.enabled?"Disable Hooks":"Enable Hooks");tog.type="button";tog.disabled=Boolean(state.hooksBusy);
          tog.onclick=()=>toggleMacHooks(state,!state.hooks.enabled);hRow.append(tog);
        }
        const refH=el("button","control","Refresh Hooks");refH.type="button";refH.disabled=Boolean(state.hooksLoading);refH.onclick=()=>loadMacHooksStatus(state);
        hRow.append(refH);hBox.append(hHead,hRow);advancedExtras.push(hBox);
      }
      const shortcuts=[];
      if(destMeta.id==="models")shortcuts.push(["Backends & Sign-ins","backends"]);
      if(destMeta.id==="tools")shortcuts.push(["Connectors","mcp"],["Skills & Rules","skills"]);
      if(destMeta.id==="devices")shortcuts.push(["View Mac & Permissions","desktop"]);
      if(destMeta.id==="privacy")shortcuts.push(["Agent Policy & Privacy Gate","policy"],["Secrets Broker","secrets"]);
      if(destMeta.id==="privacy"){
        const sb=el("div","settings-section"),head=el("div","settings-section-head");
        head.append(el("h4","","Verified Seatbelt Sandbox"),el("span","settings-scope",macSettingsScopeLabel("allTabs",data.mac)));
        const info=el("p","settings-help",state.sandboxError?`Sandbox status unavailable: ${state.sandboxError}`:state.sandbox?`${state.sandbox.available?"macOS Seatbelt available":"Seatbelt unavailable"} · ${(state.sandbox.tabs||[]).filter(t=>t.effectiveMode!=="off").length} active sandboxed tab(s) · Global fallback: Off (opt-in per tab or project).`:"Checking Seatbelt sandbox status…");
        const refreshSb=el("button","control","Refresh Sandbox Status");refreshSb.type="button";refreshSb.onclick=()=>loadMacSandboxStatus(state);
        const row=el("div","settings-row");row.append(info,refreshSb);sb.append(head,row);advancedExtras.push(sb);
        const lanCard=el("div","settings-section"),lHead=el("div","settings-section-head");
        lHead.append(el("h4","","Network & Pairing Security"),el("span","settings-scope warning",macSettingsScopeLabel("allPairedDevices",data.mac)));
        const jump=el("button","control","Manage LAN Listener & Revoke Pairing Codes");jump.type="button";jump.onclick=()=>selectMacSettingsDestination(state,"devices",{fieldKey:"revokePairingTickets"});
        const lRow=el("div","settings-row");lRow.append(el("p","settings-help","QR pairing codes use 5-minute single-use tickets. Manage Remote Control, ports, revocation, and token rotation in Devices."),jump);
        lanCard.append(lHead,lRow);pageNode.append(lanCard);
      }
      if(shortcuts.length){
        const group=el("div","settings-section"),head=el("div","settings-section-head");
        head.append(el("h4","","Related on this Mac"),el("span","settings-scope",macSettingsScopeLabel("allTabs",data.mac)));
        const row=el("div","settings-row");
        for(const [label,act] of shortcuts){
          const b=el("button","control",label);b.type="button";b.onclick=()=>triggerWebNativeAction(act);row.append(b);
        }
        group.append(head,row);pageNode.append(group);
      }
      if(bucket.advanced.length||advancedExtras.length){
        const adv=el("details","settings-advanced-box");adv.id=macSettingID("advanced",destMeta.id);
        adv.open=state.advancedOpen.has(destMeta.id);
        adv.ontoggle=()=>{if(adv.open){state.advancedOpen.add(destMeta.id);if(destMeta.id==="models"&&!state.acp&&!state.acpError&&!state.acpLoading)loadMacACPProfiles(state);if(destMeta.id==="tools"&&!state.hooks&&!state.hooksError&&!state.hooksLoading)loadMacHooksStatus(state)}else state.advancedOpen.delete(destMeta.id)};
        adv.append(el("summary","","Advanced"));
        for(const extra of advancedExtras)adv.append(extra);
        for(const item of bucket.advanced)adv.append(renderMacSettingsSectionBox(state,item,data.mac));
        pageNode.append(adv);
      }
      if(!bucket.primary.length&&!bucket.advanced.length&&!advancedExtras.length&&!shortcuts.length){
        pageNode.append(el("p","muted","No settings available for this section on the connected Mac."));
      }
      detail.append(pageNode);
      shell.append(sidebar,detail);
      body.replaceChildren(shell);body.scrollTop=scroll;
      const again=activeID&&state.nodes[activeID];if(again){if(draft){again.value=draft.value;try{again.setSelectionRange(draft.start,draft.end)}catch{}}again.focus()}}
    function macSettingField(state,field){const id=macSettingID(field.key),readOnly=field.readOnly===true,problem=state.errors[field.key],row=el("div",`settings-field ${field.type}${state.highlightKey===field.key?" highlighted":""}`),line=el("div","settings-row"),notes=[];
      const note=(className,text,part)=>{if(!text)return;const node=el("p",className,String(text));node.id=macSettingID(field.key,part);notes.push(node)};
      note("settings-help",field.help,"help");note("settings-note",field.scopeLabel,"scope");if(readOnly)note("settings-note",field.readOnlyReason||"Read-only here.","reason");note("settings-problem",problem,"problem");
      const label=()=>{const node=el("label","",field.label);node.htmlFor=id;return node};
      const own=(node,part)=>{node.id=part?macSettingID(field.key,part):id;state.nodes[node.id]=node;if(readOnly)node.disabled=true;
        if(!part){if(notes.length)node.setAttribute("aria-describedby",notes.map(item=>item.id).join(" "));if(problem)node.setAttribute("aria-invalid","true")}return node};
      const input=type=>{const node=document.createElement("input");node.type=type;return node};
      const button=(text,className,aria)=>{const node=el("button",className,text);node.type="button";if(aria)node.setAttribute("aria-label",aria);return node};
      switch(field.type){
        case "toggle":{const box=own(input("checkbox"));box.checked=field.value===true;box.onchange=()=>saveMacSetting(field.key,box.checked);line.append(box,label());break}
        case "choice":{const select=own(document.createElement("select")),choices=Array.isArray(field.choices)?field.choices:[],index=choices.findIndex(choice=>choice.value===field.value);
          if(index<0){const option=document.createElement("option");option.value="";option.disabled=true;option.textContent=field.value===undefined||field.value===null||field.value===""?"Not set":String(field.value);select.append(option)}
          choices.forEach((choice,position)=>{const option=document.createElement("option");option.value=String(position);option.textContent=choice.label??String(choice.value);option.disabled=choice.disabled===true;select.append(option)});
          select.value=index<0?"":String(index);
          select.onchange=()=>{const choice=choices[Number(select.value)];if(select.value!==""&&choice&&!choice.disabled)saveMacSetting(field.key,choice.value)};line.append(label(),select);break}
        case "integer":{const box=own(input("number"));if(field.min!=null)box.min=String(field.min);if(field.max!=null)box.max=String(field.max);box.step=String(field.step??1);box.inputMode="numeric";
          box.value=field.value==null?"":String(field.value);macSettingCommit(box,field.key,()=>macSettingNumber(box.value));line.append(label(),box);if(field.unit)line.append(el("span","muted",field.unit));break}
        case "port":{const box=own(input("text")),zero=field.zeroLabel;box.className="port";box.inputMode="numeric";box.autocomplete="off";box.maxLength=5;box.placeholder=zero||field.placeholder||"";
          box.value=field.value===0&&zero?"":field.value==null?"":String(field.value);macSettingCommit(box,field.key,()=>box.value.trim()===""&&zero?0:macSettingNumber(box.value));line.append(label(),box);break}
        case "number":{const box=own(input("range")),min=Number(field.min??0),max=Number(field.max??1),shown=el("output","settings-value");box.min=String(min);box.max=String(max);box.step=String(field.step??(max-min)/100);box.value=String(field.value??min);
          const show=()=>{shown.textContent=macSettingAmount(field,Number(box.value));box.setAttribute("aria-valuetext",shown.textContent)};show();shown.setAttribute("for",box.id);
          box.oninput=show;box.onchange=()=>saveMacSetting(field.key,Number(box.value));line.append(label(),box,shown);break}
        case "text":case "path":{const box=own(field.multiline?document.createElement("textarea"):input("text"));box.className="wide";box.autocomplete="off";if(field.type==="path")box.spellcheck=false;
          if(field.maxLength)box.maxLength=field.maxLength;if(field.placeholder)box.placeholder=field.placeholder;box.value=field.value==null?"":String(field.value);macSettingCommit(box,field.key,()=>box.value);line.append(label(),box);break}
        case "secret":{const set=el("span","muted",field.isSet?"Set":"Not set"),box=own(input("password")),save=own(button("Save","control",`Save ${field.label}`),"save"),clear=own(button("Clear","control",`Clear ${field.label}`),"clear");
          set.id=macSettingID(field.key,"state");box.setAttribute("aria-describedby",[set.id,...notes.map(item=>item.id)].join(" "));box.className="wide";box.autocomplete="new-password";box._saved="";
          if(field.maxLength)box.maxLength=field.maxLength;box.placeholder=field.isSet?"Type a new value to replace it":field.placeholder||"";clear.disabled=readOnly||field.isSet!==true;
          save.onclick=()=>{if(!box.value)return;const value=box.value;box.value="";saveMacSetting(field.key,value)};box.onkeydown=event=>{if(event.key==="Enter"){event.preventDefault();save.onclick()}};
          clear.onclick=()=>saveMacSetting(field.key,"");line.append(label(),set,box,save,clear);break}
        case "action":{const busy=state.running===field.key,run=own(button(busy?`${field.label}…`:field.label,field.destructive?"control destructive":"control"));if(busy)run.setAttribute("aria-busy","true");
          run.onclick=()=>runMacSettingAction(field);line.append(run);break}
        default:{const text=el("p",`settings-info${field.tone==="warning"||field.tone==="error"?" "+field.tone:""}`);text.id=id;text.append(el("span","settings-label",`${field.label}: `),field.value==null?"":String(field.value));line.append(text)}}
      row.append(line,...notes);if(state.result?.key===field.key)row.append(macSettingResult(state));return row}
    function macSettingCommit(box,key,read){box._saved=box.value;const commit=()=>{if(box.value===box._saved)return;box._saved=box.value;saveMacSetting(key,read())};
      box.onchange=commit;box.onkeydown=event=>{if(event.key==="Enter"&&(box.tagName!=="TEXTAREA"||event.metaKey||event.ctrlKey)){event.preventDefault();commit()}}}
    function macSettingResult(state){const result=state.result,box=el("div","settings-result");if(result.title)box.append(el("strong","",result.title));if(result.message)box.append(el("p","settings-note",result.message));
      const copyable=(text,name,part)=>{const area=document.createElement("textarea");area.readOnly=true;area.value=text;area.rows=1;area.spellcheck=false;area.id=macSettingID(result.key,part);area.setAttribute("aria-label",name);area.onfocus=()=>area.select();state.nodes[area.id]=area;
        const copy=el("button","control","Copy");copy.type="button";copy.id=macSettingID(result.key,part,"copy");copy.setAttribute("aria-label",`Copy the ${name.toLowerCase()}`);copy.onclick=()=>macSettingCopy(area);state.nodes[copy.id]=copy;box.append(area,copy)};
      if(typeof result.copy==="string")copyable(result.copy,result.title||"Text","copy");
      if(typeof result.link==="string"){copyable(result.link,"Link","link");const open=el("a","control backend-link","Open Link");open.href=result.link;open.target="_blank";open.rel="noopener";box.append(open)}
      if(typeof result.copy==="string"||typeof result.link==="string"){const hide=el("button","control","Hide");hide.type="button";hide.onclick=()=>{state.result=null;renderMacSettings();state.nodes[macSettingID(result.key)]?.focus()};box.append(hide)}
      return box}
    async function macSettingCopy(area){area.focus();area.select();try{await navigator.clipboard.writeText(area.value);$("macSettingsStatus").textContent="Copied."}catch{$("macSettingsStatus").textContent="Selected. Copy it with ⌘C or Ctrl+C."}}
    function saveMacSetting(key,value){const state=macSettingsState;if(!state?.data)return;state.queue[key]=value;delete state.errors[key];flushMacSettings(state)}
    async function flushMacSettings(state){if(state.saving||macSettingsState!==state||!Object.keys(state.queue).length)return;const changes=state.queue;state.queue={};state.saving=true;$("macSettingsStatus").textContent="Saving…";
      try{const data=await api(macSettingsPath(state),{method:"POST",body:JSON.stringify({revision:state.data.revision,changes})});if(macSettingsState!==state)return;
        state.errors={};state.error="";$("macSettingsStatus").textContent="Saved.";showMacSettings(state,data)}
      catch(error){if(macSettingsState===state)macSettingsFailure(state,error)}
      finally{state.saving=false;flushMacSettings(state)}}
    function macSettingsFailure(state,error){const body=error.data||{};$("macSettingsStatus").textContent="";state.error=body.error||error.message||"That didn't save.";
      if(error.status===409&&body.settings){state.errors={};showMacSettings(state,body.settings);return}
      if(error.status===422&&body.fields&&typeof body.fields==="object")state.errors={...state.errors,...body.fields};
      renderMacSettings()}
    async function runMacSettingAction(field){const state=macSettingsState;if(!state?.data||state.running)return;if(field.device){openMacSettingsDevice(field.device);return}if(field.confirmation&&!confirm(field.confirmation))return;
      state.running=field.key;state.result=null;state.error="";$("macSettingsStatus").textContent=`${field.label}…`;renderMacSettings();
      try{const data=await api(macSettingsPath(state),{method:"POST",body:JSON.stringify({action:field.key})}),result=data?.result&&typeof data.result==="object"?data.result:{};
        if(typeof result.pairingToken==="string"&&result.pairingToken)startTokenHandoff(result.pairingToken,data.pending);
        if(macSettingsState!==state)return;state.running=null;$("macSettingsStatus").textContent=result.message||`${field.label}: done.`;
        state.result=result.message||typeof result.copy==="string"||typeof result.link==="string"?{key:field.key,title:result.title,message:result.message,copy:result.copy,link:result.link}:null;showMacSettings(state,data)}
      catch(error){if(macSettingsState===state){state.running=null;macSettingsFailure(state,error)}}
      finally{if(macSettingsState===state&&state.running===field.key){state.running=null;renderMacSettings()}}}
    function renderMacSettingsPending(state){const pending=state.data?.pending;clearTimeout(state.tick);$("macSettingsPending").classList.toggle("hidden",!pending);if(!pending)return;
      const left=Math.max(0,Math.ceil((state.deadline-Date.now())/1000));$("macSettingsPendingText").textContent=left?`Keep ${pending.summary}? Undoes in ${left} s.`:`Undoing ${pending.summary}…`;
      $("macSettingsKeep").disabled=!left;$("macSettingsUndo").disabled=!left;state.tick=setTimeout(()=>{if(macSettingsState!==state)return;if(left)renderMacSettingsPending(state);else loadMacSettings()},1000)}
    async function answerMacSettingsPending(answer){const state=macSettingsState,pending=state?.data?.pending;if(!pending||state.answering)return;state.answering=true;const handoff=tokenHandoff?.id===pending.id?tokenHandoff:null;
      try{const data=await api("/api/v1/settings",{method:"POST",body:JSON.stringify({[answer]:pending.id})});if(handoff)endTokenHandoff(handoff,answer==="keep","",data);
        if(macSettingsState!==state)return;state.error="";$("macSettingsStatus").textContent=answer==="keep"?`Kept ${pending.summary}.`:`Undid ${pending.summary}.`;showMacSettings(state,data)}
      catch(error){if(handoff&&error.status===409)endTokenHandoff(handoff,true,"");if(macSettingsState===state)macSettingsFailure(state,error)}
      finally{if(macSettingsState===state)state.answering=false}}
    function startTokenHandoff(newToken,pending){const handoff={previous:token,token:newToken,id:pending?.id||null,until:Date.now()+Math.max(5,Number(pending?.secondsLeft)||60)*1000};
      tokenHandoff=handoff;token=newToken;try{localStorage.cantripToken=newToken}catch{}keepNewToken(handoff)}
    async function keepNewToken(handoff){for(let attempt=0;tokenHandoff===handoff;attempt++){await new Promise(resolve=>setTimeout(resolve,attempt===0?600:attempt<10?1000:3000));
        if(tokenHandoff!==handoff)return;if(Date.now()>handoff.until){endTokenHandoff(handoff,false,"The Mac went back to the old pairing token, so this device uses it again.");return}
        try{const data=await api("/api/v1/settings",handoff.id?{method:"POST",body:JSON.stringify({keep:handoff.id})}:{});endTokenHandoff(handoff,true,"",data);return}
        catch(error){if(error.status===409){endTokenHandoff(handoff,true,"",error.data?.settings);return}}}}
    function endTokenHandoff(handoff,kept,message,data){if(tokenHandoff!==handoff)return;tokenHandoff=null;
      if(!kept&&token===handoff.token){token=handoff.previous;try{localStorage.cantripToken=handoff.previous}catch{}}
      const state=macSettingsState;if(state){state.error=message;$("macSettingsStatus").textContent=kept?"This device stays paired with the new token.":message;if(data?.pages)showMacSettings(state,data);else loadMacSettings()}
      if(token)refresh()}
    """#
}
