import Foundation

extension RemoteControlServer {
    static let webAppStreamingScript = #"""
    // A host `resync` (too far behind for a frame replay): fetch one batched snapshot through the delta
    // endpoint and hold live text meanwhile, then merge it by offset so nothing is dropped or repeated.
    // The page coming back after a minute or more does the same (the visibilitychange handler).
    const sseResyncBuffers=new Map();let webHiddenAt=0;
    function beginWebResync(sessionID,messageID){const cached=historyCache.get(sessionID);
      if(cached?.messages?.length){if(messageID)markUnreconciledSSE(sessionID,messageID);const msgs=cached.messages,tail=[...msgs].reverse().find(m=>m.role==="assistant")||msgs[msgs.length-1];markUnreconciledSSE(sessionID,tail?.id)}else forceFullResync.add(sessionID);
      if(!sseResyncBuffers.has(sessionID))sseResyncBuffers.set(sessionID,{at:Date.now(),deltas:[]});refresh()}
    function holdForWebResync(sessionID,payload){const held=sseResyncBuffers.get(sessionID);if(!held)return false;
      if(Date.now()-held.at>15000||held.deltas.length>=4000){flushWebResync(sessionID);return false}held.deltas.push(payload);return true}
    function flushWebResync(sessionID){const held=sseResyncBuffers.get(sessionID);if(!held)return;sseResyncBuffers.delete(sessionID);for(const p of held.deltas)applyWebSSEEvent(sessionID,"textDelta",p)}
    // The host sends Swift Character offsets, not JavaScript UTF-16 offsets.
    const webGraphemes=typeof Intl.Segmenter==="function"?new Intl.Segmenter(undefined,{granularity:"grapheme"}):null;
    function webTextLength(text){
      if(!/[^\x00-\x7f]|\r\n/.test(text))return text.length;
      if(!webGraphemes)return null;
      let n=0;for(const _ of webGraphemes.segment(text))n++;return n}
    // Re-segment only the join on a normal append: a new scalar can extend the last
    // character (combining marks, ZWJ, CRLF). Do not retain a separate copy of history.
    const webTextLengths=new WeakMap();
    function mergeWebText(message,delta,offset){
      const text=String(message.text||""),length=webTextLengths.get(message)??webTextLength(text);
      if(length===null||offset>length)return null;
      if(offset<length){
        let overlap=length-offset;
        if(!webGraphemes){
          if(webTextLength(delta)===null)return null;
          delta=delta.slice(overlap)
        }else{
          const segments=webGraphemes.segment(delta);
          let start=delta.length;
          for(const {index} of segments)if(overlap--===0){start=index;break}
          delta=delta.slice(start)}}
      if(!delta)return message;
      const next={...message,text:text+delta};
      if(webGraphemes){
        const last=text?webGraphemes.segment(text).containing(text.length-1).segment:"";
        webTextLengths.set(next,length-(last?1:0)+webTextLength(last+delta))}
      return next}

    // Only a mounted live reply can own a frame. History, copy actions and reconciliation
    // always use historyCache, never the temporarily shortened DOM text node.
    let liveWebReply=null;
    const webReduceMotion=matchMedia("(prefers-reduced-motion: reduce)");
    function finishWebReply(){
      const live=liveWebReply;if(!live)return;
      liveWebReply=null;
      if(live.frame!=null)cancelAnimationFrame(live.frame);
      if(live.body.isConnected&&selected===live.sessionID){
        if(live.dirty)paintWebReply(live,performance.now(),true);
        else if(live.node)live.node.data=live.target}}
    function webReplyFrame(live){
      if(live.frame!=null)return;
      live.frame=requestAnimationFrame(()=>{
        live.frame=null;
        if(live!==liveWebReply||selected!==live.sessionID||!live.body.isConnected)return;
        const now=performance.now();
        if(now-live.lastPaint>=31)paintWebReply(live,now,webReduceMotion.matches||document.hidden);
        if(live.dirty||live.node)webReplyFrame(live)})}
    function queueWebReply(session,message,previous){
      if(document.hidden)return;
      const live=liveWebReply;
      if(!previous?.text||!live||live.sessionID!==session.id||live.id!==message.id||!live.body.isConnected){
        render(session);return}
      lastRenderedSession=session;renderedPayload=null;
      live.message=message;live.dirty=true;webReplyFrame(live)}
    function replaceWebReplyTail(body,staged,tail){
      let keep=0;
      while(keep<staged.childNodes.length&&body.childNodes[keep]?.isEqualNode(staged.childNodes[keep])&&
            !(tail&&staged.childNodes[keep].contains(tail)))keep++;
      const old=body.childNodes[keep],next=staged.childNodes[keep];
      if(old?.classList?.contains("prose")&&next?.classList?.contains("prose")){
        replaceWebReplyTail(old,next,tail);keep++}
      while(body.childNodes.length>keep)body.lastChild.remove();
      body.append(...Array.from(staged.childNodes).slice(keep))}
    function paintWebReply(live,now,flush){
      const parse=live.dirty&&(flush||now-live.lastParse>=50);
      if(!parse&&!live.node)return;
      if(parse){
        const staged=document.createElement("div");
        live.draw(staged,live.message);
        // Reuse completed paragraphs, code, tables and links. Never split Markdown source
        // or run its parser on intermediate reveal frames.
        let tail=staged.lastChild,old=live.body.lastChild;
        while(tail?.lastChild)tail=tail.lastChild;
        while(old?.lastChild)old=old.lastChild;
        const before=old?.data||"",next=tail?.data||"";
        live.node=null;
        if(!flush&&webGraphemes&&before&&next.startsWith(before)&&next.length>before.length&&
           next.length<=16384&&next.length-before.length<=512&&!tail.parentElement.closest("table")&&
           webGraphemes.segment(next).containing(before.length).index===before.length){
          const ends=Array.from(webGraphemes.segment(next.slice(before.length)),s=>before.length+s.index+s.segment.length);
          if(ends.length>1){
            live.window=Math.max(55,Math.min(130,live.window*0.6+Math.min(now-live.lastParse,180)*0.4));
            if(now>=live.deadline)live.deadline=now+live.window;
            live.ends=ends.slice(-96);live.node=tail;live.target=next;
            tail.data=next.slice(0,ends.at(-97)??before.length)}}
        const steps=live.body.querySelector(":scope>.work-notes>.work-notes-body>.steps");
        if(steps)(staged.querySelector(".work-notes-body")||staged).append(steps);
        replaceWebReplyTail(live.body,staged,live.node);
        live.dirty=false;live.lastParse=now}
      if(live.node){
        const ends=live.ends,dt=Math.min(34,now-live.lastPaint);
        let n=flush||now>=live.deadline?ends.length:Math.ceil(ends.length*dt/(live.deadline-now+dt));
        for(let i=n;i<=Math.min(n+2,ends.length);i++)if(/\s/.test(live.target[ends[i-1]-1])){n=i;break}
        live.node.data=live.target.slice(0,ends[n-1]);ends.splice(0,n);
        if(!ends.length)live.node=null}
      live.lastPaint=now;
      if(followOutput&&!touchScrolling&&!suppressScroll)positionConversation((document.scrollingElement||document.documentElement).scrollHeight)}
    webReduceMotion.addEventListener("change",()=>{if(webReduceMotion.matches&&liveWebReply)paintWebReply(liveWebReply,performance.now(),true)});

    function appendReply(row,message,settled,session,activityModel){
      const draw=(parent,msg)=>{
        const images=msg.images||[],text=(images.length&&msg.displayText)||msg.text||"";
        inlineImages=images.length&&!session.isLocalPrivate?{sessionID:session.id,images:new Map(images.map(image=>[image.id,image]))}:null;
        textOnlyImages=Boolean(session.isLocalPrivate);
        try{appendReplyText(parent,msg,text,settled,session,activityModel)}finally{inlineImages=null;textOnlyImages=false}};
      if(session.id===selected&&webLiveReplyID(session)===message.id){
        const body=document.createElement("div"),now=performance.now();
        draw(body,message);row.append(body);
        liveWebReply={body,draw,id:message.id,sessionID:session.id,lastParse:now,lastPaint:now,window:90,deadline:0}
      }else draw(row,message);
      const chip=webHasReasoning(message)?renderWebReasoningChip(message,Boolean(activityModel?.isLive)):null;
      const strip=activityModel?.hasActivity?renderWebActivityStrip(activityModel):null;
      if(chip)row.append(chip);
      if(strip){strip.dataset.messageId=message.id;row.append(strip)}
      // Keep the live text frame, disclosure controls and the reader's location mounted.
      // A new kind of disclosure still needs the normal anchored layout pass.
      if(strip&&activityModel.isLive&&liveWebReply?.id===message.id){
        const live=liveWebReply;
        live.updateProgress=(next,msg)=>{
          if(live.sessionID!==next.id||live.id!==msg.id||!live.body.isConnected||Boolean(chip)!==webHasReasoning(msg))return false;
          const folded=foldWebConsultations(next.messages);
          activityModel=buildWebTurnActivityModel(msg,folded.byOwner.get(msg.id)||[],next,true);
          lastRenderedSession=next;renderedPayload=null;live.message=msg;
          chip?.updateReasoning(msg);strip.updateActivity(activityModel);
          renderProgress(next);refreshWebActivityInspector(msg.id);
          const status=$("messages")?.querySelector(":scope>.run-status:last-child>span:last-child");
          if(status&&!sidebarLayout)status.textContent=next.status||"Working…";
          return true}}
      if(message.checkpoint&&message.checkpoint.fileCount>0&&!session.isLocalPrivate){row.append(renderWebCheckpointPill(session,message.checkpoint))}const nonBuildCards=(!session.isLocalPrivate&&Array.isArray(message.cards))?message.cards.filter(c=>c.type!=="build"&&c.type!=="transfer"):[];if(nonBuildCards.length)appendCards(row,nonBuildCards,message.id)}
    """#
}
