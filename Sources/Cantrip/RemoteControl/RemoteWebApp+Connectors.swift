import Foundation

extension RemoteControlServer {
    static let connectorWebScript = #"""
    const connectorStyles=el("style","",`
      #connectorNav,.connector-review{display:grid;gap:12px;margin-block:14px}
      #mcpEditor .control,#connectSuggestion{min-height:44px;height:auto;white-space:normal}
      #mcpEditor input:not([type=checkbox]),#mcpEditor select{border:1px solid var(--line);color:var(--text);background:var(--surface);padding:10px;border-radius:10px;min-width:0;max-width:none;width:100%;min-height:44px;font-size:16px}
      #mcpEditor :focus-visible{outline:2px solid var(--accent);outline-offset:2px}
      #connectorNav .mcp-head{display:grid;grid-template-columns:1fr 1fr 1.25fr}
      #connectorNav .mcp-head .control{min-width:0;line-height:1.25;height:100%}
      #mcpEditor label{display:flex;gap:8px;align-items:center;min-height:44px}
      #mcpEditor input[type=checkbox]{width:20px;height:20px}
      #mcpEditor fieldset{border:1px solid var(--line);border-radius:12px;min-width:0}
      #mcpList{overflow-wrap:anywhere}
      .connector-row{display:flex;align-items:center;gap:12px;border-top:1px solid var(--line);padding:14px 0}
      .connector-row p,.connector-review p{margin:4px 0;line-height:1.4}
      .connector-icon{display:grid;place-items:center;background:var(--surface-2);width:42px;height:42px;border-radius:12px;font-size:18px;font-weight:700;flex:none}
      #connectSuggestion{margin:6px 16px}#mcpError:not(:empty){padding:10px 0;color:var(--red)}
      @media(max-width:480px){.connector-row{display:grid;grid-template-columns:42px 1fr;align-items:start}.connector-row button{grid-column:2;justify-self:start}}
    `);
    document.head.append(connectorStyles);
    let connectorMode="Discover", connectorQuery="", connectorCategory="", connectorVersion=0, connectorBusy=false;
    const connectorButton=(label,run,primary=false)=>{
      const b=el("button",primary?"control primary":"control",label);b.type="button";b.onclick=run;return b
    };
    function openMCP(tab=null,query=""){
      connectorMode=query||!tab?"Discover":"Connected";connectorQuery=query;connectorCategory="";mcpTab=tab;
      $("mcpError").textContent="";$("connectorNav").replaceChildren();$("mcpList").textContent="Loading apps…";
      $("mcpEditor").showModal();loadMCP()
    }
    $("tabMCP").onclick=()=>{if(tabSaving||movingTab)return;const tab=editingTab;$("tabEditor").close();editingTab=null;openMCP(tab)};
    $("mcpDone").onclick=()=>$("mcpEditor").close();
    $("mcpEditor").addEventListener("close",()=>{
      ++connectorVersion;clearTimeout(mcpTimer);mcpState=null;connectorBusy=false;$("mcpList").replaceChildren();$("connectorNav").replaceChildren();
      if(!$("connectSuggestion").classList.contains("hidden")){suggestedTab=null;suggestConnector();$("draft").focus()}
    });
    async function loadMCP(){
      clearTimeout(mcpTimer);if(!$("mcpEditor").open||connectorBusy)return;
      const version=++connectorVersion;
      try{
        const next=await api("/api/v1/mcp"+(mcpTab?`?tab=${encodeURIComponent(mcpTab)}`:""));
        if(version!==connectorVersion)return;
        const redraw=!mcpState||mcpState.revision!==next.revision;
        mcpState=next;$("mcpError").textContent="";
        if(redraw||!$("connectorNav").childElementCount||!$("mcpList").querySelector(".mcp-row"))renderMCP();
        if(next.servers.some(s=>["connecting","awaitingApproval","needsLogin"].includes(s.state?.phase)))mcpTimer=setTimeout(loadMCP,1800)
      }catch(e){
        if(version!==connectorVersion)return;
        $("mcpError").textContent=e.message||"Unable to load apps.";
        $("mcpList").replaceChildren(connectorButton("Retry",loadMCP))
      }
    }
    async function mcpAction(body){
      if(connectorBusy)return;
      connectorBusy=true;const version=++connectorVersion;clearTimeout(mcpTimer);
      const list=$("mcpList");list.inert=true;$("connectorNav").inert=true;
      $("mcpError").textContent="";list.setAttribute("aria-busy","true");
      const progress=el("p","muted",body.action==="refreshDirectory"?"Loading apps…":"Saving…");progress.role="status";list.before(progress);
      try{
        const next=await api("/api/v1/mcp",{method:"POST",body:JSON.stringify(body)});
        if(version!==connectorVersion)return;
        next.tabDisabled=mcpState.tabDisabled||[];
        if(body.action==="setTab"){const off=new Set(next.tabDisabled);if(body.enabled)off.delete(body.name);else off.add(body.name);next.tabDisabled=[...off]}
        mcpState=next;
        if(["addConnector","editConnector"].includes(body.action)){connectorQuery="";connectorMode="Connected"}
        renderMCP();
        if(next.servers.some(s=>["connecting","awaitingApproval","needsLogin"].includes(s.state?.phase)))mcpTimer=setTimeout(loadMCP,1200)
      }catch(e){
        if(version===connectorVersion){$("mcpError").textContent=e.message||"Unable to update. Check the connection before trying again.";if(connectorMode==="Connected"&&!list.querySelector("form"))renderMCP()}
      }finally{
        progress.remove();if(version===connectorVersion)connectorBusy=false;
        list.inert=false;$("connectorNav").inert=false;list.removeAttribute("aria-busy")
      }
    }
    function renderMCP(){
      const nav=$("connectorNav"),list=$("mcpList");nav.replaceChildren();list.replaceChildren();
      if(!mcpState.supportsConnectors){nav.textContent="Update Cantrip on your Mac to browse apps.";renderConnected(mcpState.servers);return}
      const modes=el("div","mcp-head");
      for(const mode of ["Discover","Connected","Custom Connector"]){
        const button=connectorButton(mode,()=>{connectorMode=mode;connectorCategory=connectorQuery="";renderMCP()},mode===connectorMode);
        button.setAttribute("aria-pressed",String(mode===connectorMode));modes.append(button)
      }
      nav.append(modes);
      if(!mcpState.sharingEnabled)nav.append(el("p","muted","Choose Share with Every Backend in Connectors on your Mac before adding apps."));
      if(connectorMode==="Custom Connector"){reviewConnector(null);return}
      const search=el("input");search.type="search";search.placeholder="Search apps and accounts";search.value=connectorQuery;
      search.setAttribute("aria-label",search.placeholder);search.oninput=()=>{connectorQuery=search.value;filterConnectors()};nav.append(search);
      if(connectorMode==="Discover"){
        const select=el("select");select.setAttribute("aria-label","Category");select.add(new Option("All categories",""));
        for(const label of [...new Set(mcpState.directory.map(d=>d.category))].sort())select.add(new Option(label,label));
        select.value=connectorCategory;select.onchange=()=>{connectorCategory=select.value;filterConnectors()};nav.append(select)
      }
      filterConnectors()
    }
    function filterConnectors(){
      const list=$("mcpList"),q=connectorQuery.toLowerCase().trim();list.replaceChildren();
      if(connectorMode==="Connected"){
        renderConnected(mcpState.servers.filter(s=>[s.name,s.connector?.listing.title,s.connector?.account].join(" ").toLowerCase().includes(q)));
        return
      }
      const apps=mcpState.directory.filter(d=>(!connectorCategory||connectorCategory===d.category)&&[d.title,d.summary,d.provider,d.category].join(" ").toLowerCase().includes(q));
      const controls=el("div","mcp-head");
      controls.append(connectorButton("Load more apps",()=>mcpAction({action:"refreshDirectory",name:"registry"})));
      if(mcpState.composioConfigured)controls.append(connectorButton("Browse Composio",()=>mcpAction({action:"refreshDirectory",name:"composio"})));
      else controls.append(el("span","muted","Optional: set up Composio on your Mac."));
      if(!apps.length)list.append(el("p","muted","No matches. Try another name or load more apps."));
      let shown=0;
      function more(){
        for(const d of apps.slice(shown,shown+40)){
          const row=el("div","connector-row"),info=el("div","grow"),icon=el("span","connector-icon",d.title.slice(0,1));
          icon.setAttribute("aria-hidden","true");
          const provider=d.provider==="composio"?"Composio":new URL(d.endpoint).hostname;
          info.append(el("strong","",d.title),el("p","",d.summary),el("small","muted",`${d.recommended?"Recommended · ":""}${d.category} · ${provider}`));
          const add=connectorButton("Connect",()=>reviewConnector(d));add.setAttribute("aria-label",`Connect ${d.title}`);
          row.append(icon,info,add);list.append(row)
        }
        shown+=40;if(shown<apps.length){const next=connectorButton("Show more results",()=>{next.remove();more()});list.append(next)}
      }
      more();list.append(controls)
    }
    function reviewConnector(item,server=null){
      clearTimeout(mcpTimer);++connectorVersion;
      if(item)$("connectorNav").replaceChildren(connectorButton("‹ Back",renderMCP));
      const list=$("mcpList"),form=el("form","connector-review");list.replaceChildren(form);
      const field=(label,value="",type="text")=>{
        const input=el("input");input.type=type;input.value=value;input.required=true;input.autocomplete="off";
        input.id="connectorField"+form.elements.length;const caption=el("label","",label);caption.htmlFor=input.id;form.append(caption,input);return input
      };
      const check=(parent,label,checked)=>{
        const row=el("label"),box=el("input");box.type="checkbox";box.checked=checked;row.append(box,document.createTextNode(label));parent.append(row);return box
      };
      form.append(el("strong","",item?.title||"Custom Connector"));
      const title=item?null:field("App name"),url=item?null:field("Public HTTPS address without a key","","url");
      const account=field("Account label",server?.connector.account||"Personal");account.disabled=!!server;
      const endpoint=el("p");form.append(endpoint);
      const managed=item?.provider==="composio",read=item?.readOnlyEndpoint||managed?check(form,"Read only in Cantrip",server?.connector.readOnly??true):null;
      function update(){endpoint.textContent=managed?"Composio may grant broader access. Review permissions in your Mac browser. Usage may count toward your plan.":item?(read?.checked?item.readOnlyEndpoint:item.endpoint):"Your service must support a direct connection."}
      if(read)read.onchange=update;update();
      form.append(el("p","muted","Only connect providers you trust. A directory listing isn’t verification. This service receives tool arguments. Cantrip asks before changes. Sign-in opens on your Mac."));
      const scope=el("fieldset");scope.append(el("legend","","Use in"));form.append(scope);
      const useHome=!mcpTab||sessionItems.some(s=>s.id===mcpTab&&s.isCantripHome);
      const home=!server&&check(scope,"Home",useHome),tabs=!server&&check(scope,"Project tabs",!useHome);
      const agents=(mcpState.connectorAgents||[]).map(a=>[a.id,check(scope,a.name,server?.connector.agentIDs.includes(a.id)||false)]);
      if(server&&!agents.length)scope.hidden=true;
      const save=el("button","control primary",server?"Save access":"Approve & Connect");save.type="submit";save.disabled=!mcpState.sharingEnabled;form.append(save);
      form.onsubmit=e=>{
        e.preventDefault();const roles=[];if(home?.checked)roles.push("home");if(tabs?.checked)roles.push("tabs");
        const agentIDs=agents.filter(([,box])=>box.checked).map(([id])=>id);
        mcpAction({action:server?"editConnector":"addConnector",name:server?.name||item?.id||"custom",title:title?.value,endpoint:url?.value,account:account.value,readOnly:!!read?.checked,roles,agentIDs,approved:true})
      };
      $("mcpEditor").scrollTop=0;form.querySelector("input:not(:disabled)")?.focus()
    }
    // Offer a shortcut on the unsent draft only. Consent never submits or replays a message.
    let suggestedTab=null;
    async function suggestConnector(){
      const suggestion=$("connectSuggestion"),tab=selected;
      const matches=tab&&/\blinear\b/i.test($("draft").value)&&/\b(issues?|tickets?|tasks?|sprints?|projects?|backlog|cycles?)\b/i.test($("draft").value);
      if(matches&&suggestedTab===tab)return;
      suggestedTab=matches?tab:null;suggestion.classList.add("hidden");
      if(!matches)return;
      try{
        const state=await api("/api/v1/mcp?summary=1");
        if(tab!==suggestedTab||tab!==selected||!state.supportsConnectors||state.connected.some(name=>name.toLowerCase()==="linear"))return;
        suggestion.classList.remove("hidden");
        suggestion.onclick=()=>{if(tab===selected&&tab===suggestedTab)openMCP(tab,"Linear")}
      }catch{suggestion.title="Connectors unavailable. Check your Mac."}
    }
    $("draft").addEventListener("input",suggestConnector);
    """#
}
