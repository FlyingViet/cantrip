import Foundation

extension RemoteControlServer {
    static let webAppReplyStyles = """
    .quoted-reply{display:grid;gap:2px;justify-items:start;max-width:84%;margin:0 0 4px auto;padding:6px 10px;border:0;border-left:2.5px solid var(--accent);border-radius:10px;background:var(--surface-2);color:var(--secondary);text-align:left;cursor:pointer;font-size:12px}.quoted-reply:disabled{cursor:default}.quoted-reply-head{font-size:11px;font-weight:600;color:var(--secondary)}.quoted-reply-excerpt{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;line-height:1.35}
    .reply-banner{display:flex;align-items:center;gap:8px;margin-top:6px;padding:6px 10px;border:1px solid var(--line);border-left:3px solid var(--accent);border-radius:10px;background:var(--surface)}.reply-banner-body{flex:1;min-width:0;display:grid;gap:2px}.reply-banner-head{font-size:11.5px;font-weight:600;color:var(--accent)}.reply-banner-excerpt{font-size:12px;color:var(--secondary);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    @keyframes jumpFlash{0%{background:color-mix(in srgb,var(--accent) 22%,transparent)}100%{background:transparent}}.jump-flash{animation:jumpFlash 1.2s ease-out;border-radius:10px}
    .child-reply-full{display:grid;gap:6px;width:100%;min-width:0}
    .agent-result{padding:8px 11px;border:1px solid var(--line);border-left:3px solid var(--accent);border-radius:12px;background:var(--surface);font-size:13px}
    .agent-result.completed{border-left-color:var(--green)}.agent-result.working,.agent-result.needsInput{border-left-color:var(--orange)}.agent-result.failed{border-left-color:var(--red)}.agent-result.cancelled{border-left-color:var(--tertiary)}
    .agent-result-row{display:flex;align-items:center;gap:8px;min-width:0}
    .agent-result-toggle{display:flex;align-items:center;gap:8px;flex:1;min-width:0;padding:2px 0;border:0;background:transparent;color:inherit;font:inherit;text-align:left;cursor:pointer}
    .agent-result-toggle:disabled{cursor:default}.agent-result-main{flex:1;min-width:0;display:grid;gap:2px}
    .agent-result-head{display:flex;flex-wrap:wrap;align-items:center;gap:6px;min-width:0}.agent-result-head strong{font-size:13px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .agent-status{display:inline-flex;align-items:center;gap:4px;padding:1px 7px;border-radius:999px;font-size:11px;font-weight:600;border:1px solid var(--line);color:var(--secondary)}
    .agent-status.completed{color:var(--green);border-color:color-mix(in srgb,var(--green) 40%,transparent)}.agent-status.working,.agent-status.needsInput{color:var(--orange);border-color:color-mix(in srgb,var(--orange) 40%,transparent)}.agent-status.failed{color:var(--red);border-color:color-mix(in srgb,var(--red) 40%,transparent)}
    .agent-result-sub{color:var(--secondary);font-size:11.5px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .agent-chevron{flex:none;color:var(--tertiary);font-size:15px;transition:transform .14s}.agent-result.open .agent-chevron{transform:rotate(90deg)}
    .agent-read-btn{flex:none;min-height:28px;padding:2px 9px;font-size:11.5px;font-weight:600;color:var(--accent)}
    .agent-result-body{margin-top:8px;padding-top:8px;border-top:1px solid var(--line);display:grid;gap:8px}
    .agent-result-body .prose>:first-child{margin-top:0}.agent-result-body .prose>:last-child{margin-bottom:0}
    .agent-result-actions{display:flex;flex-wrap:wrap;align-items:center;gap:8px;justify-content:flex-end}
    #agentOutputModal{width:min(calc(100% - 24px),740px);max-height:88vh;padding:0;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text);overflow:hidden}
    #agentOutputModal::backdrop{background:rgba(0,0,0,.45)}
    .agent-modal-head{display:flex;align-items:center;gap:10px;padding:12px 16px;border-bottom:1px solid var(--line);background:Canvas}
    .agent-modal-title{flex:1;min-width:0;display:grid;gap:2px}.agent-modal-title strong{font-size:15px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .agent-modal-body{max-height:calc(88vh - 110px);overflow:auto;padding:16px 18px}
    .agent-modal-body .prose>:first-child{margin-top:0}.agent-modal-body .prose>:last-child{margin-bottom:0}
    """

    static let webAppReplyScript = """
    function replyExcerpt(text,max=200){const clean=plainMentions(String(text||"")).replace(/!\\[([^\\]\\r\\n]*)\\]\\([^)\\r\\n]+\\)/g,"[Image: $1]").replace(/```/g,"").replace(/\\s+/g," ").trim();return clean.length<=max?clean:clean.slice(0,Math.max(1,max-1)).trim()+"…"}
    function selectedQuoteIn(node){if(!node||!window.getSelection)return null;const sel=window.getSelection();if(!sel||sel.isCollapsed||!sel.rangeCount)return null;if(!node.contains(sel.getRangeAt(0).commonAncestorContainer))return null;const q=sel.toString().replace(/\\r\\n/g,"\\n").trim();return q?q.slice(0,1200):null}
    function renderReplyBanner(){const banner=$("replyBanner"),target=selected?tabReplyTargets.get(selected):null;banner.classList.toggle("hidden",!target);if(!target)return;setText($("replyBannerHead"),`↩ Replying to ${target.author||"Cantrip"}`);setText($("replyBannerExcerpt"),target.excerpt)}
    function setReplyTarget(sessionID,target){if(!sessionID)return;if(target)tabReplyTargets.set(sessionID,target);else tabReplyTargets.delete(sessionID);if(sessionID===selected)renderReplyBanner();if(target)$("draft").focus()}
    function jumpToMessage(messageID){const node=$("messages").querySelector(`[data-message-id="${CSS.escape(messageID)}"]`);if(!node)return;followOutput=false;node.scrollIntoView({behavior:"smooth",block:"center"});node.classList.remove("jump-flash");void node.offsetWidth;node.classList.add("jump-flash")}
    function appendQuotedReply(row,replyTo){const button=document.createElement("button"),head=document.createElement("span"),excerpt=document.createElement("span");button.type="button";button.className="quoted-reply";button.disabled=Boolean(replyTo.sourceSessionID);head.className="quoted-reply-head";head.textContent=`↩ Replying to ${replyTo.author||"Cantrip"}`;excerpt.className="quoted-reply-excerpt";excerpt.textContent=replyTo.excerpt||"";button.setAttribute("aria-label",`Replying to ${replyTo.author||"Cantrip"}: ${replyTo.excerpt||""}`);if(!replyTo.sourceSessionID)button.onclick=()=>jumpToMessage(replyTo.messageID);button.append(head,excerpt);row.append(button)}
    function appendMessageTools(row,session,message,isLive){const canDel=canDeleteMessage(session,message),canRep=Boolean(session?.supportsMessageReplies)&&message.role==="assistant"&&!isLive&&!message.childResult&&!message.isPreview&&Boolean((message.displayText??message.text??"").trim());if(!canDel&&!canRep)return;const tools=document.createElement("div");tools.className="message-tools";
      if(canRep){const rep=document.createElement("button");rep.type="button";rep.className="control quiet";rep.textContent="↩ Reply";rep.title="Reply to this response (select text first to quote a specific part)";rep.onclick=()=>{const quote=selectedQuoteIn(row),raw=quote??message.displayText??message.text??"";setReplyTarget(session.id,{messageID:message.id,author:message.author||(session.isCantripHome?"Cantrip Home":"Cantrip"),excerpt:replyExcerpt(raw)||"Previous response",quote:quote||undefined})};tools.append(rep)}
      if(canDel){const button=document.createElement("button");button.type="button";button.className="control quiet";button.textContent="Delete…";button.title="Delete this message and its reply";button.setAttribute("aria-label",message.role==="user"?"Delete this message and its reply":"Delete this reply and its message");
        button.onclick=async()=>{if(!confirm("Delete this message?\\n\\nThis removes the message and its reply from this tab's history on the Mac, and the model won't have them anymore. This can't be undone."))return;button.disabled=true;$("actionError").textContent="";try{await api(`/api/v1/sessions/${session.id}/delete-message`,{method:"POST",body:JSON.stringify({messageID:message.id})});renderedPayload="";await refresh()}catch(error){$("actionError").textContent=`Delete failed: ${error.message}`;button.disabled=false}};
        tools.append(button)}
      row.append(tools)}
    function fillChildConversationBody(sessionID,child,body,open,session){body.replaceChildren();const cacheKey=`${sessionID}:${child.id}`,cached=childConversations.get(cacheKey);
      if(cached?.messages?.length){const childSession={id:child.id,isLocalPrivate:false,isStreaming:false,messages:cached.messages};
        for(const msg of cached.messages){if(msg.role==="freshStart")continue;
          if(msg.role==="user"){const wrap=document.createElement("div");wrap.style.display="grid";wrap.style.justifyItems="end";wrap.style.gap="4px";const text=msg.displayText??msg.text??"";if(text){const p=document.createElement("p");p.className="child-prompt";p.textContent=plainMentions(text);wrap.append(p)}if(msg.images?.length)appendAttachments(wrap,child.id,msg.images);body.append(wrap);continue}
          if(msg.role==="error"){const err=document.createElement("p");err.className="child-note";err.textContent=msg.text||"";body.append(err);continue}
          const item=document.createElement("div"),who=document.createElement("span");item.className="child-reply-full";who.className="child-who";who.textContent=msg.author||child.title;item.append(who);
          appendReply(item,msg,[],childSession);
          if(session?.supportsMessageReplies&&Boolean((msg.displayText??msg.text??"").trim())){const rep=document.createElement("button");rep.type="button";rep.className="control quiet child-link";rep.textContent="↩ Reply";rep.onclick=()=>{const quote=selectedQuoteIn(item),raw=quote??msg.displayText??msg.text??"";setReplyTarget(sessionID,{messageID:msg.id,sourceSessionID:child.id,author:`Child tab · ${child.title}`,excerpt:replyExcerpt(raw)||"Previous response",quote:quote||undefined})};item.append(rep)}
          body.append(item)}}
      else{if(cached?.loading){const note=document.createElement("p");note.className="child-note";note.textContent="Loading full conversation…";body.append(note)}
        else if(cached?.error){const note=document.createElement("p");note.className="child-note";note.textContent=`Couldn't load the full conversation: ${cached.error}`;body.append(note)}
        const prompt=document.createElement("p");prompt.className="child-prompt";prompt.textContent=child.prompt||"";body.append(prompt);
        for(const reply of child.replies||[]){const item=document.createElement("div"),who=document.createElement("span"),text=document.createElement("p");item.className="child-reply";who.className="child-who";who.textContent=child.title;appendInline(text,reply);item.append(who,text);body.append(item)}}
      if((child.files||[]).length)body.append(childFiles(child.files));
      if(open){const full=document.createElement("button");full.type="button";full.className="control quiet child-link";full.textContent="Open tab ↗";full.setAttribute("aria-label",`Open tab: ${child.title}`);full.onclick=()=>childAction(sessionID,child,"open",full);body.append(full)}}
    async function loadChildConversation(sessionID,child,body,open,session){const cacheKey=`${sessionID}:${child.id}`,existing=childConversations.get(cacheKey),running=["working","needsInput"].includes(child.state);
      if(existing?.loading)return;if(existing?.messages&&!running)return;
      const requestToken=token;childConversations.set(cacheKey,{...(existing||{}),loading:true,error:null});fillChildConversationBody(sessionID,child,body,open,session);
      try{const data=await api(`/api/v1/sessions/${sessionID}/children/${child.id}/conversation`);if(token!==requestToken)return;
        childConversations.set(cacheKey,{messages:data.conversation?.messages||[],loading:false,error:null})}
      catch(error){if(token!==requestToken)return;childConversations.set(cacheKey,{...(existing||{}),loading:false,error:error.message})}
      if(body.isConnected)fillChildConversationBody(sessionID,child,body,open,session)}
    function childResultCard(sessionID,child,session){const card=document.createElement("section"),open=sessionItems.some(s=>s.id===child.id);card.className=`child-card ${child.state}`;card.setAttribute("role","group");card.setAttribute("aria-label",`Child tab ${child.title}`);
      const thread=remember(document.createElement("details"),`child:${child.id}`),summary=document.createElement("summary"),lane=document.createElement("span"),tag=document.createElement("span"),tagText=document.createElement("span");thread.className="child-thread";
      lane.className="child-lane";lane.append(branchGlyph(),`Child tab · ${child.title}`);tag.className="child-tag";tagText.textContent=(child.prompt||"").split("\\n")[0];tag.append(tagText);summary.append(lane,tag);summary.title="Show the full conversation and generated images";thread.append(summary);
      const body=document.createElement("div");body.className="child-thread-body";fillChildConversationBody(sessionID,child,body,open,session);thread.append(body);card.append(thread);
      const said=child.summary||(child.state==="working"?"Working on it in its own tab.":"");if(said){const line=document.createElement("p");line.className="child-summary";appendInline(line,said);card.append(line)}
      if(child.state==="conflict")card.append(childQuestion(sessionID,child));
      const meta=document.createElement("div"),link=document.createElement("button");meta.className="child-meta";meta.append(childChip(child));
      link.type="button";link.className="control quiet child-link";
      const updateLink=()=>{if(open){link.textContent="Open tab ↗";link.setAttribute("aria-label",`Open tab: ${child.title}`)}else{link.textContent=thread.open?"Hide conversation":"Open conversation";link.setAttribute("aria-label",`${thread.open?"Hide conversation":"Open conversation"}: ${child.title}`)}};
      updateLink();
      thread.addEventListener("toggle",()=>{updateLink();if(thread.open&&session?.supportsChildConversation!==false)loadChildConversation(sessionID,child,body,open,session)});
      if(thread.open&&session?.supportsChildConversation!==false)loadChildConversation(sessionID,child,body,open,session);
      link.onclick=()=>{if(open)childAction(sessionID,child,"open",link);else thread.open=!thread.open};meta.append(link);
      const running=["working","needsInput"].includes(child.state),extra=running?{requeue:"Run in this tab instead"}:{retry:"Try Again",merge:"Merge Its Work",discard:"Discard"};
      if(child.state!=="conflict")for(const action of child.actions||[])if(extra[action]&&!(action==="discard"&&!child.branch)){const button=document.createElement("button");button.type="button";button.className="control child-action";button.textContent=extra[action];button.onclick=()=>childAction(sessionID,child,action,button);meta.append(button)}
      card.append(meta);return card}
    const agentStatusText={working:"Working",needsInput:"Needs Input",completed:"Complete",failed:"Failed",cancelled:"Stopped"};
    function appendSafeAgentMarkdown(parent,markdown){const prevImages=inlineImages,prevTextOnly=textOnlyImages;inlineImages=null;textOnlyImages=true;try{appendProse(parent,markdown)}finally{inlineImages=prevImages;textOnlyImages=prevTextOnly}}
    function openAgentOutputModal(result){let dlg=$("agentOutputModal");if(!dlg){dlg=document.createElement("dialog");dlg.id="agentOutputModal";dlg.setAttribute("aria-labelledby","agentModalName");document.body.append(dlg)}
      const tab=result.tabTitle||"Specialist Agent",status=agentStatusText[result.state]||"Updated",markdown=(result.fullOutput||result.detail||"").trim();
      const time=result.finishedAt?`Finished ${handoffClock(result.finishedAt)} · took ${handoffDuration(result.startedAt,result.finishedAt)}`:result.updatedAt?`Updated ${handoffClock(result.updatedAt)}`:"";
      dlg.replaceChildren();
      const head=document.createElement("div");head.className="agent-modal-head";
      const titles=document.createElement("div");titles.className="agent-modal-title";
      const name=document.createElement("strong");name.id="agentModalName";name.textContent=result.kind==="ask"?`Consulted @${tab}`:tab;
      const sub=document.createElement("span");sub.className="agent-result-sub";sub.textContent=[status,result.summary,time].filter(Boolean).join(" · ");
      titles.append(name,sub);
      const copyBtn=document.createElement("button");copyBtn.type="button";copyBtn.className="control";copyBtn.textContent="Copy";
      copyBtn.onclick=async()=>{try{await navigator.clipboard.writeText(markdown);copyBtn.textContent="Copied";setTimeout(()=>{copyBtn.textContent="Copy"},1500)}catch{}};
      const doneBtn=document.createElement("button");doneBtn.type="button";doneBtn.className="control primary";doneBtn.textContent="Done";doneBtn.onclick=()=>dlg.close();
      head.append(titles,copyBtn);
      if(result.kind!=="ask"&&result.tabID){const openBtn=document.createElement("button");openBtn.type="button";openBtn.className="control";openBtn.textContent="Open chat";openBtn.onclick=()=>{dlg.close();openHandoffTab(result.tabID)};head.append(openBtn)}
      head.append(doneBtn);
      const body=document.createElement("div");body.className="agent-modal-body";
      if(Array.isArray(result.consultedAgents)&&result.consultedAgents.length){const c=document.createElement("div");c.className="agent-result-sub";c.style.marginBottom="10px";c.textContent=`Consulted ${result.consultedAgents.map(a=>`@${a}`).join(", ")} (read-only)`;body.append(c)}
      if(markdown)appendSafeAgentMarkdown(body,markdown);
      dlg.append(head,body);if(!dlg.open)dlg.showModal()}
    function agentResultCard(result){const tab=result.tabTitle||"Specialist Agent",labelTitle=result.kind==="ask"?`Consulted @${tab}`:tab,status=agentStatusText[result.state]||"Updated",markdown=(result.fullOutput||result.detail||"").trim(),summary=(result.summary||"").trim(),hasOut=Boolean(markdown),canOpenModal=hasOut&&result.state!=="working",canOpenChat=result.kind!=="ask"&&Boolean(result.tabID),canExpand=hasOut||Boolean(summary)||Boolean(result.consultedAgents?.length);
      const key=`agent:${result.delegationID}`,isOpen=(result.state==="needsInput"&&canExpand)?true:expanded.has(key);
      const time=result.finishedAt?`Finished ${handoffClock(result.finishedAt)} · ${handoffDuration(result.startedAt,result.finishedAt)}`:result.updatedAt?`Updated ${handoffClock(result.updatedAt)}`:"";
      const card=document.createElement("section");card.className=`agent-result ${result.state}${isOpen?" open":""}`;card.setAttribute("role","group");card.setAttribute("aria-label",`${labelTitle}, ${status}${summary?`: ${summary}`:""}`);
      const row=document.createElement("div");row.className="agent-result-row";
      const headerEl=document.createElement(canExpand?"button":"div");headerEl.className="agent-result-toggle";if(canExpand){headerEl.type="button";headerEl.setAttribute("aria-expanded",String(isOpen))}
      const main=document.createElement("span");main.className="agent-result-main";
      const head=document.createElement("span");head.className="agent-result-head";
      const name=document.createElement("strong");name.textContent=labelTitle;
      const pill=document.createElement("span");pill.className=`agent-status ${result.state}`;pill.textContent=status;
      head.append(name,pill);main.append(head);
      const subText=[time,summary].filter(Boolean).join(" · ");let subEl=null;if(subText){subEl=document.createElement("span");subEl.className="agent-result-sub";subEl.textContent=subText;subEl.hidden=isOpen;main.append(subEl)}
      headerEl.append(main);
      if(canExpand){const chev=document.createElement("span");chev.className="agent-chevron";chev.setAttribute("aria-hidden","true");chev.textContent="›";headerEl.append(chev)}
      row.append(headerEl);
      let readBtn=null;if(canOpenModal){readBtn=document.createElement("button");readBtn.type="button";readBtn.className="control quiet agent-read-btn";readBtn.textContent="Read";readBtn.hidden=isOpen;readBtn.setAttribute("aria-label",`Read full output from ${tab}`);readBtn.onclick=()=>openAgentOutputModal(result);row.append(readBtn)}
      else if(canOpenChat){readBtn=document.createElement("button");readBtn.type="button";readBtn.className="control quiet agent-read-btn";readBtn.textContent="Open chat";readBtn.hidden=isOpen;readBtn.setAttribute("aria-label",`Open ${tab} chat`);readBtn.onclick=()=>openHandoffTab(result.tabID);row.append(readBtn)}
      card.append(row);
      const body=document.createElement("div");body.className="agent-result-body";body.hidden=!isOpen;
      const fillBody=()=>{if(body.dataset.filled)return;body.dataset.filled="1";
        if(Array.isArray(result.consultedAgents)&&result.consultedAgents.length){const c=document.createElement("div");c.className="agent-result-sub";c.textContent=`Consulted ${result.consultedAgents.map(a=>`@${a}`).join(", ")} (read-only)`;body.append(c)}
        if(summary){const s=document.createElement("div");s.className="handoff-summary";s.style.margin="0";s.textContent=result.kind==="ask"?`“${summary}”`:summary;body.append(s)}
        if(hasOut)appendSafeAgentMarkdown(body,markdown);
        const actions=document.createElement("div");actions.className="agent-result-actions";
        if(time){const t=document.createElement("span");t.className="agent-result-sub";t.style.marginRight="auto";t.textContent=time;actions.append(t)}
        if(canOpenModal){const full=document.createElement("button");full.type="button";full.className="control quiet";full.textContent="Open full view";full.onclick=()=>openAgentOutputModal(result);actions.append(full)}
        if(canOpenChat){const open=document.createElement("button");open.type="button";open.className="control quiet handoff-open";open.textContent="Open chat";open.onclick=()=>openHandoffTab(result.tabID);actions.append(open)}
        if(actions.childElementCount)body.append(actions)};
      if(isOpen)fillBody();
      if(canExpand)headerEl.onclick=()=>{const next=body.hidden;body.hidden=!next;card.classList.toggle("open",next);headerEl.setAttribute("aria-expanded",String(next));if(subEl)subEl.hidden=next;if(readBtn)readBtn.hidden=next;if(next){expanded.add(key);fillBody()}else expanded.delete(key)};
      card.append(body);return card}
    """
}
