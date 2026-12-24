import AppKit
import WebKit

@MainActor
private final class RemoteTabPageDelegate: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var finished = false
    var error: Error?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {}

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.error = error
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        self.error = error
    }
}

extension SessionTabTests {
    @MainActor
    static func testRemoteTabScrolling(html: String, baseURL: URL) async throws {
        for sidebar in [false, true] {
            try await testRemoteTabLayout(html: html, baseURL: baseURL, sidebar: sidebar)
        }
    }

    @MainActor
    private static func testRemoteTabLayout(html: String, baseURL: URL, sidebar: Bool) async throws {
        _ = NSApplication.shared
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let delegate = RemoteTabPageDelegate()
        if sidebar {
            configuration.userContentController.add(delegate, name: "cantripRemoteUnpair")
        }
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 740, height: 500),
                                configuration: configuration)
        webView.navigationDelegate = delegate
        let window = NSWindow(contentRect: webView.frame, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        defer {
            webView.stopLoading()
            window.close()
        }
        webView.loadHTMLString(html, baseURL: baseURL)
        for _ in 0..<200 {
            if delegate.finished || delegate.error != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if let error = delegate.error { throw error }
        precondition(delegate.finished, "Remote web client failed to load within 10 seconds")

        _ = try await webView.evaluateJavaScript("""
        window.check=(value,message)=>{if(!value)throw Error(message)};
        check(typeof renderSessions==="function","Remote script must load");
        check(sidebarLayout===\(sidebar ? "true" : "false"),"Only the native Mac embed uses the sidebar");
        pair(false);
        window.tabs=Array.from({length:32},(_,index)=>({
          id:`tab-${index}`,title:`Remote project ${index} with a long name`,
          customTitle:"",isLocked:index===2,supportsTabMetadata:true
        }));
        window.nav=$("sessions");
        window.offset=sidebarLayout?"scrollTop":"scrollLeft";
        window.visible=tab=>{
          const bounds=tab.getBoundingClientRect(),viewport=nav.getBoundingClientRect();
          const start=sidebarLayout?"top":"left",end=sidebarLayout?"bottom":"right",size=sidebarLayout?"height":"width";
          const overlap=Math.min(bounds[end],viewport[end])-Math.max(bounds[start],viewport[start]);
          return overlap>=Math.min(bounds[size],viewport[size])-1;
        };
        window.wheel=options=>{
          const event=new WheelEvent("wheel",{bubbles:true,cancelable:true,...options});
          nav.lastElementChild.children[0].dispatchEvent(event);
          return event;
        };
        void 0;
        """)

        for (width, height) in [(320, 340), (440, 500), (740, 340), (740, 700), (1100, 700)] {
            window.setContentSize(NSSize(width: width, height: height))
            webView.frame.size = NSSize(width: width, height: height)
            _ = try await webView.evaluateJavaScript("""
            (()=>{
            expandedIdleGroups.clear();
            selected=null;renderSessions([]);selected=tabs[0].id;renderSessions(tabs);
            if(sidebarLayout){
              // Active (selected tab-0 + locked/pinned tab-2) surface cleanly above an auto-collapsed Idle (30) disclosure.
              check(nav.children.length===3,"Sidebar surfaces active/pinned tabs above collapsed Idle (30)");
              const idleHeader=nav.children[2];
              check(idleHeader.dataset.idleGroupId==="flat"&&idleHeader.children[0].getAttribute("aria-expanded")==="false","Idle disclosure starts collapsed");
              check(idleHeader.textContent.includes("Idle")&&idleHeader.textContent.includes("(30)"),"Idle disclosure shows collapsed count");
              // Expanding Idle reveals all 30 idle tabs so all 32 tabs remain scrollable.
              idleHeader.children[0].click();
              check(nav.children.length===33,"Expanding Idle reveals all 32 tabs plus the Idle header");
              check(nav.scrollHeight>nav.clientHeight&&nav.clientHeight>200,"Sidebar must scroll vertically within the window");
              check(nav.scrollWidth<=nav.clientWidth+1,"Sidebar titles wrap without horizontal overflow");
              const sidebar=$("sessionSidebar").getBoundingClientRect(),header=document.querySelector(".workspace").getBoundingClientRect();
              check(sidebar.left===0&&sidebar.top===0&&sidebar.bottom===innerHeight,"Expanded sidebar fills the left edge");
              check(header.left>=sidebar.right&&$("messages").getBoundingClientRect().left>=sidebar.right,"Sidebar must not overlap chat");
              check($("newSession").closest("#sessionSidebarHeader"),"New Tab lives in the sidebar");
              check(nav.children[1].getBoundingClientRect().top>=nav.children[0].getBoundingClientRect().bottom,"Tabs form a vertical list");
              for(const control of nav.querySelectorAll("button")){
                const bounds=control.getBoundingClientRect();
                check(bounds.width>0&&bounds.left>=sidebar.left&&bounds.right<=sidebar.right,"Row actions stay inside the sidebar");
              }
            }else{
              check(nav.children.length===32,"No tab count limit");
              check(nav.scrollWidth>nav.clientWidth&&nav.clientWidth>60,"Browser tab strip must overflow inside the window");
              check(nav.closest(".tools")&&$("sessionSidebar").classList.contains("hidden"),"Browser keeps the original top strip");
            }
            check(document.documentElement.scrollWidth<=innerWidth+1,"Tabs must not widen the whole page");
            for(const id of ["newSession","draft","send","mode","forget"]){
              const bounds=$(id).getBoundingClientRect();
              check(bounds.left>=0&&bounds.right<=innerWidth+1,`${id} must remain reachable`);
            }
            const lockedRow=Array.from(nav.children).find(n=>n.dataset.sessionId==="tab-2");
            check(lockedRow&&lockedRow.children[1].disabled,"Locked tabs cannot close");
            check(visible(nav.firstElementChild),"Initial selection must be visible");
            const horizontal=wheel({deltaX:80,deltaY:2});
            check(!horizontal.defaultPrevented,"Native horizontal trackpad scrolling stays native");
            check(!wheel({deltaY:80,ctrlKey:true}).defaultPrevented,"Pinch/zoom is not intercepted");
            check(!wheel({deltaY:80,shiftKey:true}).defaultPrevented,"Shift-wheel stays native");
            followOutput=true;
            if(sidebarLayout){
              check(!wheel({deltaY:80}).defaultPrevented&&!wheel({deltaY:-40}).defaultPrevented,"Sidebar retains native vertical wheel scrolling");
              nav.scrollTop=nav.scrollHeight;
            }else{
              check(wheel({deltaY:80}).defaultPrevented&&nav.scrollLeft>=79,"Mouse wheel scrolls the tabs");
              check(wheel({deltaY:-40}).defaultPrevented&&nav.scrollLeft<=41,"Reverse wheel scrolls back");
              const beforeLine=nav.scrollLeft;
              wheel({deltaY:2,deltaMode:1});
              check(Math.abs(nav.scrollLeft-beforeLine-32)<1,"Line-mode wheels use pixel distances");
              const beforePage=nav.scrollLeft;
              wheel({deltaY:1,deltaMode:2});
              check(Math.abs(nav.scrollLeft-beforePage-nav.clientWidth)<1,"Page-mode wheels use the strip width");
              for(let index=0;index<100;index++)wheel({deltaY:100});
            }
            check(followOutput,"Scrolling tabs must not disable transcript following");
            check(visible(nav.lastElementChild),"Scrolling must reach the final tab");
            window.lastButton=nav.lastElementChild.children[0];
            lastButton.focus();
            window.savedOffset=nav[offset];
            $("draft").value="Keep my unsent draft";
            for(let index=0;index<10;index++)renderSessions(tabs.map(tab=>({...tab})));
            check(nav.lastElementChild.children[0]===lastButton,"Polling must reuse existing tab controls");
            check(document.activeElement===lastButton,"Polling must retain keyboard focus");
            check(Math.abs(nav[offset]-savedOffset)<1,"Polling must not reset scrolling or snap to selection");
            check($("draft").value==="Keep my unsent draft","Polling preserves the draft");
            lastButton.click();renderSessions(tabs);
            const selectedRow=Array.from(nav.children).find(n=>n.dataset.sessionId===tabs[31].id);
            check(selected===tabs[31].id&&selectedRow&&visible(selectedRow),"Last tab must be selectable");
            check(lastButton.getAttribute("aria-current")==="true","Selection is accessible");
            nav[offset]=0;renderSessions(tabs);
            check(nav[offset]===0,"Browsing away from the selected tab survives refresh");
            selected=tabs[20].id;renderSessions(tabs);
            const row20=Array.from(nav.children).find(n=>n.dataset.sessionId===tabs[20].id);
            check(row20&&visible(row20),"Changed selection must scroll into view");
            window.added=[...tabs,{id:"created",title:"New remote tab",supportsTabMetadata:true}];
            selected="created";renderSessions(added);
            const createdRow=Array.from(nav.children).find(n=>n.dataset.sessionId==="created");
            check(createdRow&&visible(createdRow),"Newly created selection must scroll into view");
            window.renamed=added.map(tab=>({...tab,title:"Renamed remote project",isLocked:true}));
            renderSessions(renamed);
            check((nav.children[10].querySelector(".session-name")||nav.children[10].children[0]).textContent==="Renamed remote project","Existing titles update");
            check(nav.children[10].children[1].disabled,"Existing locks update");
            nav[offset]=200;window.beforeRemove=nav[offset];
            renderSessions(renamed.filter(tab=>tab.id!==tabs[0].id));
            check(Math.abs(nav[offset]-beforeRemove)<1,"Removing another tab retains the scroll offset");
            renderSessions([...renamed].reverse());
            check(nav.firstElementChild.dataset.sessionId==="created","Host ordering remains authoritative");
            nav.firstElementChild.children[2].click();
            check($("tabEditor").open&&$("tabLocked").checked,"Sidebar and strip retain tab settings");
            $("tabCancel").click();
            selected="legacy";renderSessions([{id:"legacy",title:"Old host"}]);
            check(nav.firstElementChild.children.length===2,"Legacy tabs omit unsupported metadata controls");
            check(nav[offset]===0&&!wheel({deltaY:80}).defaultPrevented,`A short list does not consume wheel events (${innerWidth}pt, sidebar=${sidebarLayout}, offset=${nav[offset]}, scroll=${nav.scrollWidth}, client=${nav.clientWidth})`);
            selected=null;renderSessions([]);
            check(nav.children.length===0&&nav[offset]===0,"Empty lists reset safely");
            if(sidebarLayout){
              pair(true);
              check($("sessionSidebar").getClientRects().length===0,"Pairing hides the sidebar with the rest of the app");
              pair(false);
              selected=tabs[0].id;renderSessions(tabs);
              $("messages").style.minHeight="2000px";
              const root=document.scrollingElement;
              root.scrollTop=120;
              check(root.scrollTop===120&&$("sessionSidebar").getBoundingClientRect().top===0,"Sidebar stays fixed while reading a long conversation");
              nav.scrollTop=nav.scrollHeight;
              check(root.scrollTop===120&&visible(nav.lastElementChild),"Browsing tabs does not move the conversation");
              const savedTop=nav.scrollTop;
              root.scrollTop=240;
              check(nav.scrollTop===savedTop,"Reading the conversation does not move the tab list");
              selected=tabs[2].id;renderSessions(tabs);
              check(visible(Array.from(nav.children).find(n=>n.dataset.sessionId===tabs[2].id))&&root.scrollTop===240,"Revealing a selected tab scrolls only the sidebar");
              $("messages").style.minHeight="";root.scrollTop=0;
              selected=null;renderSessions([]);
            }
            })();
            """)
            try await testRemoteProgress(webView: webView)
        }
        try await testRemoteTabReordering(webView: webView)
        try await testRemoteTabSections(webView: webView)
        try await testRecentExchangeWindow(webView: webView)
        try await testRemoteHistoryNavigation(webView: webView)
        try await testAutomaticHistoryNavigation(webView: webView)
        try await testHomeInputs(webView: webView)
        try await testHomeTasks(webView: webView)
        try await testRemoteBackendUpdates(webView: webView)
        print("Remote tabs (\(sidebar ? "Mac sidebar" : "browser strip")): WebKit scrolling, progress, polling, selection, focus, and controls passed at 320-1100pt widths and 340-700pt heights")
    }

    @MainActor
    private static func testRecentExchangeWindow(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        const originalAPI=api,originalFetch=fetch,originalToken=token,originalFrame=requestAnimationFrame;
        const settle=()=>new Promise(resolve=>setTimeout(resolve,100));
        window.requestAnimationFrame=callback=>setTimeout(callback,0);
        const group=i=>[
          {id:`p${i}`,role:"user",text:`Prompt ${i}`,activities:[]},
          {id:`a${i}`,role:"assistant",text:`Answer ${i}`,activities:[]},
          {id:`c${i}`,role:"assistant",text:`Continuation ${i}`,author:"Council",activities:[]}
        ];
        const all=Array.from({length:6},(_,i)=>group(i)).flat();
        const session={id:"recent-three",title:"Recent",historyRevision:"r1",historyStartID:"start",
          supportsPagedHistory:true,hasOlderMessages:false,messages:all};
        try{
          token="recent-test";historyCache.clear();expandedHistory.clear();historyPaused.clear();
          const paths=[];window.fetch=async path=>{paths.push(path);return {ok:true,status:200,headers:new Headers(),text:async()=>"{}"}};
          await originalAPI("/api/v1/sessions/example");
          await originalAPI("/api/v1/sessions/example?before=cursor");
          await originalAPI("/api/v1/sessions/example/messages",{method:"POST",body:"{}"});
          check(new URLSearchParams(paths[0].split("?")[1]).get("recentExchanges")===(sidebarLayout?"3":null),"Only native Mac recent reads request three complete exchanges");
          check(!paths[1].includes("recentExchanges")&&!paths[2].includes("recentExchanges"),"Older pages and writes keep their existing paging");
          selected=session.id;renderSessions([session]);render(cacheSession(session));await settle();
          const initial=historyCache.get(selected);
          check(initial.messages.length===(sidebarLayout?9:18),"Mac starts with three complete exchanges; browser retains its existing window");
          check($("messages").querySelectorAll("article").length===initial.messages.length,"Every retained prompt and reply renders");
          check(initial.messages[0].id===(sidebarLayout?"p3":"p0"),"The recent window starts at a prompt");
          const next={...session,historyRevision:"r2",messages:[...group(4),...group(5),...group(6)]};
          check(cacheSession(next).messages[0].id===(sidebarLayout?"p3":"p0"),"Polling the open tab keeps the exchanges already on screen");
          selected="another";const updated=cacheSession(next);selected=session.id;
          check(updated.messages[0].id===(sidebarLayout?"p4":"p0"),"Polling a tab in the background rolls the Mac window to the newest three exchanges");
          render(updated);await settle();
          if(sidebarLayout){
            let reads=0;
            api=async path=>{
              reads++;check(path.includes("before=p4"),"Scrolling starts before the first retained prompt");
              return {session:{...session,messages:all.slice(0,12)}};
            };
            positionConversation(0);followOutput=false;await settle();
            $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));await settle();
            check(reads===1&&historyCache.get(selected).messages.length===21,"Scrolling restores earlier complete exchanges without gaps");
            check(!followOutput,"Expanded history does not jump back to the latest answer");
            const polled=cacheSession({...session,historyRevision:"r3",messages:[...group(5),...group(6),...group(7)]});
            check(polled.messages.length===24&&polled.messages[0].id==="p0","Polling must not collapse history after expansion");
            selectTab("another");selectTab(session.id);
            check(historyCache.get(selected).messages.length===24,"Switching cached tabs keeps expanded history");
            const huge=cacheSession({...session,id:"huge",messages:[
              ...group(0),...group(1),{id:"p2",role:"user",text:"Long exchange",activities:[]},
              ...Array.from({length:130},(_,i)=>({id:`long-${i}`,role:"assistant",text:"Continuation",activities:[]})),
              ...group(3)
            ]});
            check(huge.messages.length===137&&huge.messages[0].id==="p1","A 120-message cutoff must not drop one of the three exchanges");
          }
          const legacyMessages=Array.from({length:150},(_,i)=>({id:`legacy-${i}`,role:"assistant",text:"Old reply",activities:[]}));
          const ungrouped=cacheSession({...session,id:"ungrouped",messages:legacyMessages});
          check(ungrouped.messages.length===120&&ungrouped.hasOlderMessages,"Ungrouped paged history stays bounded");
          const legacy=cacheSession({...session,id:"legacy",supportsPagedHistory:false,messages:legacyMessages});
          check(legacy.messages.length===150&&!legacy.hasOlderMessages,"Unpaged hosts must not hide inaccessible history");
        }finally{
          api=originalAPI;window.fetch=originalFetch;token=originalToken;window.requestAnimationFrame=originalFrame;
          if(timer)clearTimeout(timer);timer=null;historyCache.clear();expandedHistory.clear();historyPaused.clear();
          $("historyError").textContent="";selected=null;render(null);renderSessions([]);
        }
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    @MainActor
    private static func testAutomaticHistoryNavigation(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        const originalAPI=api,originalToken=token,originalFrame=requestAnimationFrame;
        const settle=()=>new Promise(resolve=>setTimeout(resolve,100));
        window.requestAnimationFrame=callback=>setTimeout(callback,0);
        const root=document.scrollingElement;
        const message=i=>({id:String(i),role:i%2===0?"user":"assistant",text:("Message "+i+" full content. ").repeat(i%2===0?1:200),activities:[]});
        const session={id:"automatic",title:"Automatic",historyRevision:"r1",historyStartID:"start",
          supportsPagedHistory:true,hasOlderMessages:true,messages:[message(28),message(29),message(30),message(31)]};
        let reads=0,release;
        try{
          token="auto-test";selected=session.id;historyCache.clear();expandedHistory.clear();historyPaused.clear();
          api=async path=>{
            reads++;
            check(path.includes("before="+(reads===1?"28":"10")),"Automatic loads keep a stable group cursor");
            if(reads===1)await new Promise(resolve=>release=resolve);
            return {session:{...session,messages:reads===1?Array.from({length:18},(_,i)=>message(i+10)):Array.from({length:10},(_,i)=>message(i)),hasOlderMessages:reads===1}};
          };
          renderSessions([session]);render(cacheSession(session));await settle();
          check(reads===0&&canAutomaticallyLoadHistory(historyCache.get(selected)),"Opening a conversation never prefetches history");
          const idleHeight=$("olderHistory").getBoundingClientRect().height;
          check(idleHeight>0&&$("olderMessages").classList.contains("hidden")&&!$("olderHistoryText").textContent,"An idle paged tab shows no control, only reserved space");
          positionConversation(0);await settle();
          check(reads===0,"Remote's own positioning does not download history");
          readPrompt("Full prompt text. ".repeat(200));
          $("promptPage").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));
          await settle();check(reads===0,"Scrolling a dialog never downloads the underlying conversation");
          $("promptDone").click();await settle();
          const anchor=$("messages").firstElementChild.getBoundingClientRect().top;
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:20}));
          await settle();check(reads===0,"Scrolling downward does not load older history");
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));
          await settle();check(reads===1&&loadingHistory,"Upward scrolling triggers a history download");
          check($("olderHistory").dataset.state==="loading"&&$("olderHistoryText").textContent==="Loading older messages…"&&$("olderMessages").classList.contains("hidden"),"A small inline indicator shows while a page loads");
          check(Math.abs($("olderHistory").getBoundingClientRect().height-idleHeight)<1,"Showing progress does not move the conversation");
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));
          await settle();check(reads===1,"Repeated scroll events coalesce while downloading");
          release();await settle();
          const loaded=historyCache.get(selected);
          check(loaded.messages.length===22&&loaded.messages[0].id==="10","The whole page is kept");
          check(loaded.hasOlderMessages&&canAutomaticallyLoadHistory(loaded),"No ten-group cap: scrolling keeps loading");
          check($("olderMessages").classList.contains("hidden")&&$("olderHistory").dataset.state==="idle","No Load more control appears");
          const restored=$("messages").children[18].getBoundingClientRect().top;
          check(Math.abs(restored-anchor)<3,"Automatic loading preserves the visible prompt's position");
          check(reads===1,"A tall page leaves history above the reader, so the next page waits for scrolling");
          positionConversation(0);await settle();
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));
          await settle();check(reads===2&&historyCache.get(selected).messages.length===32,"Scrolling up again loads the rest of history");
          check(!canAutomaticallyLoadHistory(historyCache.get(selected))&&$("olderMessages").classList.contains("hidden"),"No control remains at the oldest message");
          check(Math.abs($("olderHistory").getBoundingClientRect().height-idleHeight)<1,"Reaching the start keeps the reserved row, so nothing shifts");
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));
          await settle();check(reads===2,"Nothing is requested at the start of history");

          const initial=cacheSession({...session,id:"initial",messages:Array.from({length:32},(_,i)=>message(i)),hasOlderMessages:false});
          check(initial.messages.length===(sidebarLayout?6:22)&&initial.messages[0].id===(sidebarLayout?"26":"10")&&initial.hasOlderMessages,"Oversized initial pages respect each layout's exchange window");
          check(canAutomaticallyLoadHistory(initial),"Already loaded groups never use up automatic loading");

          selected="failure";const failed={...session,id:selected,messages:[message(30),message(31)]};
          renderSessions([failed]);render(cacheSession(failed));await settle();
          let failures=0;api=async()=>{failures++;throw Error("Timeout")};
          positionConversation(0);await settle();
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));await settle();
          check(failures===1&&$("olderHistory").dataset.state==="failed"&&$("olderHistoryText").textContent.includes("Timeout")&&!$("olderMessages").classList.contains("hidden"),"A failed page shows inline with Retry");
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));await settle();
          check(failures===1,"Failure pauses automatic retries");
          let failRetry;api=async()=>{failures++;await new Promise(resolve=>failRetry=resolve);throw Error("Timeout")};
          $("olderMessages").click();await settle();
          check($("olderHistory").dataset.state==="loading"&&$("olderHistoryText").textContent==="Loading older messages…"&&!$("olderMessages").classList.contains("hidden")&&$("olderMessages").disabled,"Retry shows progress while keeping its button in place");
          failRetry();await settle();
          check(failures===2&&$("olderHistoryText").textContent.includes("Timeout")&&!$("olderMessages").disabled,"A repeated failure changes the status text again, so it is re-announced");
          api=async()=>({session:{...failed,messages:[message(28),message(29)],hasOlderMessages:false}});
          $("olderMessages").click();await settle();
          check(historyCache.get(selected).messages.length===4&&$("olderMessages").classList.contains("hidden")&&!$("olderHistoryText").textContent,"Retry recovers and hides itself");
          historyPaused.set(selected,"Couldn't load older messages: Timeout");
          check(canAutomaticallyLoadHistory(cacheSession({...failed,historyStartID:"reset",hasOlderMessages:true})),"A history reset clears the paused failure");

          selected="scrollbar";const dragged={...session,id:selected,messages:[message(30),message(31)]};let dragReads=0;
          api=async()=>{dragReads++;return {session:{...dragged,messages:[message(28),message(29)],hasOlderMessages:true}}};
          renderSessions([dragged]);render(cacheSession(dragged));await settle();
          // Hidden test pages skip rendering updates, so deliver the scroll events a visible page would.
          positionConversation(400);dispatchEvent(new Event("scroll"));
          check(dragReads===0,"Remote's own positioning is not mistaken for reading");
          root.scrollTop=0;dispatchEvent(new Event("scroll"));await settle();
          check(dragReads===1,"Dragging the scrollbar (or momentum after a render) to the top loads without a wheel or touch event");
          selected="reader";const reader={...session,id:selected,messages:[message(30),message(31)]};let readerRelease;
          api=async()=>{await new Promise(resolve=>readerRelease=resolve);return {session:{...reader,messages:[message(28),message(29)],hasOlderMessages:true}}};
          renderSessions([reader]);render(cacheSession(reader));await settle();
          $("olderHistoryReader").focus();await settle();
          check(loadingHistory&&document.activeElement===$("olderHistoryReader")&&$("olderHistoryReader").getAttribute("aria-disabled")==="true","Screen reader focus on the history row loads and keeps focus while loading");
          readerRelease();await settle();
          check(historyCache.get(selected).messages.length===4&&document.activeElement===$("olderHistoryReader"),"Focus stays on the row after the page is inserted");
          $("olderHistoryReader").blur();

          selected="chained";const short=i=>({id:"s"+i,role:i%2===0?"user":"assistant",text:"Short "+i,activities:[]});
          const chained={...session,id:selected,messages:[short(100),{...short(101),text:"Short 101 latest reply. ".repeat(400)}]};
          let pages=0,inFlight=0,overlap=0;
          api=async()=>{pages++;if(++inFlight>1)overlap++;await new Promise(resolve=>setTimeout(resolve,10));inFlight--;
            return {session:{...chained,messages:[short(100-pages*2),short(101-pages*2)],hasOlderMessages:pages<45}}};
          renderSessions([chained]);render(cacheSession(chained));await settle();
          positionConversation(0);await settle();
          const reading=()=>Array.from($("messages").querySelectorAll("article")).find(row=>row.textContent.includes("Short 100"));
          const readingTop=reading().getBoundingClientRect().top;
          // Hidden test pages throttle timers, so wait until no page has started for several turns.
          const quiet=async()=>{let last=-1,stable=0;for(let i=0;i<300&&stable<4;i++){await settle();if(pages===last&&!loadingHistory)stable++;else{stable=0;last=pages}}};
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));
          await quiet();
          check(pages>1,"Short pages keep loading without another gesture");
          check(pages<45&&root.scrollTop>=Math.max(600,innerHeight)-1,`Loading pauses once a screen of history is above the reader: ${pages} pages, scroll ${root.scrollTop}`);
          check(Math.abs(reading().getBoundingClientRect().top-readingTop)<3,"Chained pages keep the message being read in place");
          check(overlap===0,"Never more than one page request at a time");
          const paused=pages;
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:20}));await settle();
          check(pages===paused,"Scrolling down never loads older history");
          positionConversation(0);await settle();
          $("messages").dispatchEvent(new WheelEvent("wheel",{bubbles:true,deltaY:-20}));
          await quiet();
          check(pages>paused,"Scrolling up again continues through history");

          selected="delayed-growth";
          const delayedBase={...session,id:selected,messages:[message(40),message(41)]};
          renderSessions([delayedBase]);render(cacheSession(delayedBase));await settle();
          positionConversation(0);followOutput=false;await settle();
          const delayedAnchor=Array.from($("messages").querySelectorAll("article")).find(row=>row.textContent.includes("Message 40"));
          const delayedTop=delayedAnchor.getBoundingClientRect().top;
          let delayedReads=0,growAfterRender=true;
          api=async()=>{delayedReads++;return {session:{...delayedBase,messages:[message(38),message(39)],hasOlderMessages:false}}};
          window.requestAnimationFrame=callback=>setTimeout(()=>{
            callback();
            if(growAfterRender){
              growAfterRender=false;
              setTimeout(()=>{
                const inserted=Array.from($("messages").querySelectorAll("article")).find(row=>row.textContent.includes("Message 38"));
                check(inserted,"The newly inserted page rendered before it grew");
                inserted.style.paddingTop="260px";
              },0);
            }
          },0);
          await loadOlderMessages();await quiet();
          const delayedRestored=Array.from($("messages").querySelectorAll("article")).find(row=>row.textContent.includes("Message 40")).getBoundingClientRect().top;
          check(delayedReads===1&&Math.abs(delayedRestored-delayedTop)<3,
                `Delayed growth above the retained message keeps the anchor: ${delayedTop} -> ${delayedRestored}, scroll ${root.scrollTop}`);
        }finally{
          api=originalAPI;token=originalToken;window.requestAnimationFrame=originalFrame;
          if(timer)clearTimeout(timer);timer=null;historyCache.clear();expandedHistory.clear();historyPaused.clear();
          $("historyError").textContent="";selected=null;render(null);renderSessions([]);
        }
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    /// Cantrip Home background runs live in hidden sessions, so their approvals and questions
    /// are answered in a panel in the sticky header instead of opening the run as a tab.
    @MainActor
    private static func testHomeInputs(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        const originalAPI=api,originalToken=token,originalFrame=requestAnimationFrame;
        const settle=()=>new Promise(resolve=>setTimeout(resolve,100));
        window.requestAnimationFrame=callback=>setTimeout(callback,0);
        const expires=Date.now()/1000+600;
        const entries=[{runID:"run-1",sessionID:"run-session-1",label:"Daily follow-up tracker",requests:[
          {id:"req-approve",kind:"approval",source:"Cantrip Home",title:"Daily follow-up tracker wants to send a message",detail:"messages-send '+15551234567' 'On my way'",choices:[],allowsFreeform:false,expiresAt:expires},
          {id:"req-question",kind:"question",source:"Copilot",title:"Which inbox should I check?",detail:"",choices:["Work","Personal"],allowsFreeform:true,expiresAt:expires}]}];
        const calls=[];const buttons=label=>Array.from($("homeInputCards").querySelectorAll("button")).filter(b=>b.textContent===label);
        try{
          token="home-inputs";
          api=async(path,options={})=>{calls.push([path,options.method||"GET",options.body]);return path==="/api/v1/sessions"?{sessions:[],homeInputs:entries}:{accepted:true}};
          renderHomeInputs([]);
          check($("homeInputs").classList.contains("hidden"),"Nothing shows while no background run waits");
          renderHomeInputs(entries);
          check(!$("homeInputs").classList.contains("hidden")&&$("homeInputCards").children.length===2
                &&$("homeInputsTitle").textContent==="Cantrip Home needs your input (2)"
                &&$("homeInputs").closest("header.workspace")
                &&$("homeInputCards").textContent.includes("Daily follow-up tracker · background run")
                &&$("homeInputCards").textContent.includes("messages-send"),
                "Each waiting request shows in place, in the sticky header, with its run and detail");
          check(buttons("Approve once").length===1&&buttons("Deny").length===1&&buttons("Work").length===1
                &&buttons("Send").length===1&&buttons("Skip").length===1,"Approvals and questions get their own actions");
          const text=$("homeInputCards").querySelector("input[type=text]");text.value="Use work";renderHomeInputs(entries);
          check($("homeInputCards").querySelector("input[type=text]")===text&&text.value==="Use work"&&$("homeInputCards").children.length===2,
                "Polling keeps cards and typed answers");
          buttons("Approve once")[0].click();await settle();
          const approval=calls.find(c=>c[1]==="POST"&&c[0].includes("req-approve"));
          check(approval&&approval[0]==="/api/v1/sessions/run-session-1/input/req-approve"&&JSON.parse(approval[2]).decision==="approve",
                "Approving answers the hidden run's own session");
          check($("homeInputCards").children.length===1&&$("homeInputsStatus").textContent.includes("Approved")
                &&$("homeInputsTitle").textContent==="Cantrip Home needs your input",
                "The answered card leaves and the result is announced");
          renderHomeInputs(entries);
          check($("homeInputCards").children.length===1,"A stale poll never re-shows an answered request");
          buttons("Send")[0].click();await settle();
          const reply=calls.find(c=>c[1]==="POST"&&c[0].includes("req-question"));
          check(reply&&JSON.parse(reply[2]).decision==="submit"&&JSON.parse(reply[2]).text==="Use work"
                &&$("homeInputs").classList.contains("hidden"),"Free-text answers send, and the panel hides when nothing waits");
          const late=[{...entries[0],requests:[{...entries[0].requests[0],id:"req-late"}]}];
          api=async(path,options={})=>{if(options.method==="POST")throw Error("This request already expired.");return {sessions:[],homeInputs:late}};
          renderHomeInputs(late);
          buttons("Deny")[0].click();await settle();
          check($("homeInputCards").children.length===1&&$("homeInputCards").textContent.includes("already expired")
                &&!buttons("Deny")[0].disabled,"A failed answer keeps the card usable and says why");
          renderHomeInputs([]);
          check($("homeInputs").classList.contains("hidden"),"A request that moved on disappears");
        }finally{
          api=originalAPI;token=originalToken;window.requestAnimationFrame=originalFrame;
          if(timer)clearTimeout(timer);timer=null;answeredHomeInputs.clear();renderHomeInputs([]);
          selected=null;render(null);renderSessions([]);
        }
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    /// The Tasks panel: task list, grouped workspace sections with live counts, remembered
    /// collapse state, search and record details.
    @MainActor
    /// Settings › Backends in the browser: the Mac's last CLI update (a warning when it went back), what one is waiting
    /// for, Update now posting `update` with the backend's id and showing the Mac's answer, and nothing from an older Mac.
    private static func testRemoteBackendUpdates(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        const originalAPI=api;const settle=()=>new Promise(resolve=>setTimeout(resolve,60));
        const signIn={mode:"terminal",command:"claude auth login",hint:"Sign in on the Mac."};
        const row=(id,name,update)=>({id,name,state:"ready",summary:"Signed in",signedIn:true,checkedAt:"2026-11-29T20:15:00Z",signIn,...(update?{update}:{})});
        const state={backends:[
          row("claude","Claude Code",{state:"idle",message:"Updated 2.1.322 → 2.1.332",at:"2026-11-29T20:12:00Z",outcome:"updated",auto:true,canUpdate:true}),
          row("codex","Codex",{state:"idle",message:"0.2.0 failed its check (it's signed out), so Cantrip went back to 0.1.0.",at:"2026-11-29T20:12:00Z",outcome:"rolledBack",auto:true,canUpdate:true}),
          row("antigravity","Antigravity",{state:"waiting",message:"Updates once a tab's Antigravity run finishes",auto:true,canUpdate:true}),
          row("copilot","Copilot CLI",null)]};
        try{
          $("backendsEditor").showModal();backendsState=state;renderBackends();
          const rows=[...$("backendsList").children],text=r=>r.textContent,lines=r=>[...r.querySelectorAll(".backend-lines span")];
          check(rows.length===4,"one row per backend");
          const claude=lines(rows[0]).find(l=>l.textContent.startsWith("Last update: Updated 2.1.322 → 2.1.332 ("));
          check(claude&&!claude.classList.contains("mcp-warn"),`the last update shows with its time: ${text(rows[0])}`);
          check(lines(rows[1]).some(l=>l.textContent.startsWith("Last update: 0.2.0 failed its check")&&l.classList.contains("mcp-warn")),"going back is a warning");
          check(text(rows[2]).includes("Updates once a tab's Antigravity run finishes"),"waiting says for what");
          check(!text(rows[3]).includes("Last update")&&![...rows[3].querySelectorAll("button")].some(b=>b.textContent==="Update now"),"an older Mac shows no update line or button");
          let posted=null;api=async(path,options)=>{posted=JSON.parse(options.body);return {...state,message:"Updating Claude Code…"}};
          const update=[...rows[0].querySelectorAll("button")].find(b=>b.textContent==="Update now");
          check(update&&update.getAttribute("aria-label")==="Update Claude Code now","Update now has its label");
          update.click();await settle();
          check(posted?.action==="update"&&posted?.id==="claude","Update now posts the backend's id");
          check($("backendsStatus").textContent==="Updating Claude Code…","the Mac's answer shows");
        }finally{api=originalAPI;clearTimeout(backendsTimer);backendsState=null;$("backendsEditor").close();$("backendsList").replaceChildren();$("backendsStatus").textContent=""}
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    private static func testHomeTasks(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        const originalAPI=api,originalToken=token;
        const settle=()=>new Promise(resolve=>setTimeout(resolve,60));
        const stages=["Applied","Recruiter conversation scheduled","Recruiter screen complete","Technical interview scheduled","Interviewing","Final round","Offer","Rejected","Withdrawn"];
        const record=(id,company,stage,extra={})=>({id,values:{company,role:"Senior Software Engineer",stage,latestUpdate:`${company} update`,...extra},createdAt:0,updatedAt:0});
        const fields=[{key:"company",label:"Company",kind:"text",required:true,options:null},{key:"role",label:"Role",kind:"text",required:true,options:null},
          {key:"stage",label:"Current stage",kind:"choice",required:true,options:stages},{key:"latestUpdate",label:"Latest update",kind:"longText",required:true,options:null},
          {key:"nextInterviewAt",label:"Upcoming interview",kind:"dateTime",required:false,options:null},{key:"levelsFyiURL",label:"Levels.fyi source",kind:"url",required:false,options:null}];
        const list={titleField:"company",subtitleFields:["role","latestUpdate"],badgeField:"stage",dateField:"nextInterviewAt",groupField:"stage",groups:[
          {title:"In progress",values:stages.slice(1,7),collapsed:false},{title:"Applied",values:["Applied"],collapsed:false},{title:"Done",values:["Rejected","Withdrawn"],collapsed:true}]};
        const records=[record("r1","Halvern","Recruiter conversation scheduled",{nextInterviewAt:"2026-10-16T17:00:00Z"}),record("r2","Larkfen","Technical interview scheduled"),
          record("r3","Pershale","Applied",{levelsFyiURL:"https://www.levels.fyi/companies/pershale"}),record("r4","Rillmont","Technical interview scheduled"),record("r5","Plumridge","Applied"),
          record("r6","Brackenley","Rejected"),record("r7","Deltrove","Recruiter screen complete"),record("r8","Ronu","Rejected"),record("r9","Byvo","Withdrawn")];
        const schedule={kind:"weekdays",summary:"Every day at 8:00 AM and 10:00 PM",timeZone:"America/Los_Angeles",startAt:null,intervalMinutes:null,weekdays:[1,2,3,4,5,6,7],hour:8,minute:0};
        const tracker={id:"T-TRACKER",title:"Daily interview tracker",prompt:"Track interviews.",schedule,hasSchedule:true,enabled:true,createdAt:0,updatedAt:0,nextRunAt:800000000,lastRunAt:null,
          state:"succeeded",activeRunID:null,runs:[{id:"run",startedAt:0,finishedAt:0,status:"succeeded",summary:"Upcoming interviews: Halvern Fri\\nApplied, waiting (2 companies)"}],
          workspace:{recordLabel:"interview application",recordLabelPlural:"interview applications",icon:"briefcase.fill",fields,list,
            detailSections:[{title:"Application",fields:["company","stage","levelsFyiURL"]}],records}};
        const plain={...tracker,id:"T-PLAIN",title:"Bills",runs:[],workspace:{...tracker.workspace,recordLabel:"bill",recordLabelPlural:"bills",
          list:{titleField:"company",subtitleFields:[],badgeField:null,dateField:null},records:records.slice(0,3)}};
        const briefing={...tracker,id:"T-BRIEF",title:"Morning briefing",workspace:null,runs:[{id:"b",startedAt:0,finishedAt:0,status:"succeeded",summary:"All clear."}]};
        let snapshot={tasks:[tracker,plain,briefing],revision:"rev-1",error:null};const calls=[];
        const titles=()=>Array.from($("tasksBody").querySelectorAll(".record-group")).map(g=>g.querySelector(".group-title").textContent);
        const counts=()=>Array.from($("tasksBody").querySelectorAll(".group-count")).map(n=>Number(n.textContent));
        const open=()=>Array.from($("tasksBody").querySelectorAll(".record-group")).map(g=>g.open);
        const companies=group=>Array.from(group.querySelectorAll(".record-title")).map(n=>n.textContent);
        const group=title=>Array.from($("tasksBody").querySelectorAll(".record-group")).find(g=>g.querySelector(".group-title").textContent===title);
        try{
          token="home-tasks";localStorage.removeItem("cantrip.workspaceGroups.T-TRACKER");
          api=async(path,options={})=>{calls.push([path,options.method||"GET"]);if(path==="/api/v1/home/tasks")return JSON.parse(JSON.stringify(snapshot));throw Error("unexpected "+path)};
          check($("homeTasks").closest(".tools")&&$("homeTasks").classList.contains("hidden"),"Tasks waits for a Mac that has Cantrip Home");
          api=async(path,options={})=>{calls.push([path,options.method||"GET"]);
            if(path==="/api/v1/sessions")return {sessions:[],home:{id:"7EAE0CE5-8C8B-4652-9FD0-214867A90E5D",title:"Cantrip Home",isCantripHome:true,messages:[],historyRevision:"h"}};
            // Like the Mac: tasks take ?revision= and reply unchanged while nothing changed.
            if(path.startsWith("/api/v1/home/tasks")){const asked=new URLSearchParams(path.split("?")[1]||"").get("revision");
              return asked===snapshot.revision?{unchanged:true}:JSON.parse(JSON.stringify(snapshot))}
            return {session:{id:"7EAE0CE5-8C8B-4652-9FD0-214867A90E5D",title:"Cantrip Home",messages:[]}}};
          await refresh();await settle();
          check(!$("homeTasks").classList.contains("hidden"),"A Mac with Cantrip Home shows Tasks");
          const button=$("homeTasks").getBoundingClientRect();
          check(button.width>0&&button.right<=innerWidth+1,"Tasks stays reachable in the tool row");
          $("homeTasks").click();await settle();
          check($("tasksPanel").open&&$("tasksTitle").textContent==="Tasks","Tasks opens as a dialog");
          const cards=Array.from($("tasksBody").querySelectorAll(".task-card"));
          check(cards.length===3&&cards[0].textContent.includes("9 interview applications")&&cards[0].textContent.includes("Every day at 8:00 AM")
                &&cards[0].querySelector(".task-run").textContent.includes("Applied, waiting"),"Each task shows its schedule, record count and latest run");
          cards[0].click();await settle();
          check($("tasksTitle").textContent==="Daily interview tracker"&&!$("tasksBack").classList.contains("hidden")&&document.activeElement===$("tasksTitle"),"Opening a task moves focus to its title");
          check(titles().join()==="In progress,Applied,Done"&&counts().join()==="4,2,3","Sections follow the declared groups with their counts");
          check(open().join()==="true,true,false","Done starts collapsed");
          check(companies(group("In progress")).join()==="Halvern,Larkfen,Rillmont,Deltrove"&&companies(group("Done")).join()==="Brackenley,Ronu,Byvo","Records keep the saved order within each section");
          const halvern=group("In progress").querySelector(".record");
          check(halvern.querySelector(".record-badge").textContent==="Recruiter conversation scheduled"&&halvern.querySelector(".record-subtitle").textContent.includes("Latest update: Halvern update")
                &&halvern.querySelector(".record-date").textContent.startsWith("Upcoming interview: "),"Rows show the title, badge, subtitles and date");
          check(group("Done").querySelector(".record-badge").classList.contains("rejected")&&group("Applied").querySelector(".record-badge").classList.contains("applied"),"Badges use lifecycle tones");
          check(group("Done").querySelector("summary").textContent.includes("3 interview applications"),"Headers name the count for screen readers");
          group("Done").querySelector("summary").click();await settle();
          group("In progress").querySelector("summary").click();await settle();
          check(open().join()==="false,true,true","Headers collapse and expand their sections");
          check(JSON.stringify(JSON.parse(localStorage.getItem("cantrip.workspaceGroups.T-TRACKER")))===JSON.stringify({Done:false,"In progress":true}),"This browser remembers each section the user toggled");
          const pershale=group("Applied").querySelector(".record");pershale.querySelector("summary").click();await settle();
          check(pershale.open&&pershale.querySelector(".record-details").textContent.includes("Application")
                &&pershale.querySelector(".record-details a")?.href==="https://www.levels.fyi/companies/pershale","Record details show their sections and links");
          pershale.querySelector("summary").focus();
          snapshot={...snapshot,revision:"rev-2",tasks:[{...tracker,workspace:{...tracker.workspace,records:records.map(r=>r.id==="r2"?{...r,values:{...r.values,stage:"Rejected"}}:r)}},plain,briefing]};
          await loadTasks();await settle();
          check(counts().join()==="3,2,4"&&companies(group("Done")).join()==="Larkfen,Brackenley,Ronu,Byvo","Counts follow records as they change stage");
          check(open().join()==="false,true,true"&&group("Applied").querySelector(".record").open,"Polling keeps collapsed sections and open records");
          check(document.activeElement?.closest(".record")?.querySelector(".record-title").textContent==="Pershale","Polling keeps keyboard focus");
          $("tasksSearch").value="pers";$("tasksSearch").dispatchEvent(new Event("input"));await settle();
          check(titles().join()==="Applied"&&counts().join()==="1"&&open().join()==="true"&&$("tasksStatus").textContent==="1 interview application found","Search shows only sections with matches, expanded");
          group("Applied").querySelector("summary").click();await settle();
          check(group("Applied").open&&!JSON.parse(localStorage.getItem("cantrip.workspaceGroups.T-TRACKER")).Applied,"Search never changes the remembered sections");
          $("tasksSearch").value="";$("tasksSearch").dispatchEvent(new Event("input"));await settle();
          check(open().join()==="false,true,true","Clearing search restores the remembered sections");
          check($("tasksPanel").scrollWidth<=$("tasksPanel").clientWidth+1,"The panel never scrolls sideways");
          $("tasksBack").click();await settle();
          check($("tasksTitle").textContent==="Tasks"&&document.activeElement?.dataset.focusKey==="task:T-TRACKER","Back returns focus to the task");
          Array.from($("tasksBody").querySelectorAll(".task-card"))[1].click();await settle();
          check(!$("tasksBody").querySelector(".record-group")&&$("tasksBody").querySelectorAll(".record").length===3,"Workspaces without groups stay a flat list");
          $("tasksBack").click();await settle();Array.from($("tasksBody").querySelectorAll(".task-card"))[2].click();await settle();
          check($("tasksSearch").classList.contains("hidden")&&$("tasksBody").textContent.includes("Every day at 8:00 AM")&&$("tasksBody").textContent.includes("All clear."),"Tasks without a workspace show their schedule and runs");
          $("tasksDone").click();await settle();
          check(!$("tasksPanel").open&&tasksState===null&&!$("tasksBody").children.length,"Closing stops polling");
          const before=calls.length;await new Promise(resolve=>setTimeout(resolve,150));
          check(calls.length===before,"No polling after close");
        }finally{
          if($("tasksPanel").open)$("tasksPanel").close();closeTasks();localStorage.removeItem("cantrip.workspaceGroups.T-TRACKER");
          api=originalAPI;token=originalToken;if(timer)clearTimeout(timer);timer=null;$("homeTasks").classList.add("hidden");
          selected=null;render(null);renderSessions([]);
        }
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    @MainActor
    private static func testRemoteHistoryNavigation(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        const originalAPI=api,originalToken=token,originalFrame=requestAnimationFrame;
        const settle=()=>new Promise(resolve=>setTimeout(resolve,100));
        // A hidden WebKit page otherwise defers the render's scroll restoration indefinitely.
        window.requestAnimationFrame=callback=>setTimeout(callback,0);
        const message=id=>({id,role:"assistant",text:("Message "+id+" with full paragraphs. ").repeat(600),activities:[]});
        let current={id:"history",title:"History",historyRevision:"r1",historyStartID:"start",
          supportsPagedHistory:true,hasOlderMessages:true,messages:[message("3"),{...message("4"),isPreview:true}]};
        try{
          token="history-test";selected=current.id;historyCache.clear();expandedHistory.clear();
          renderSessions([current]);render(cacheSession(current));await settle();
          const recentRows=$("messages").querySelectorAll("article");
          check(recentRows[0].querySelector(".prose").textContent===message("3").text.trim(),"Recent messages render their complete text without a detail fetch");
          check(!Array.from(recentRows[0].querySelectorAll("button")).some(b=>b.textContent==="Load full message and details"),"Complete messages need no download button");
          const root=document.scrollingElement;positionConversation(0);followOutput=false;await settle();
          const previous=$("messages").querySelector("article").getBoundingClientRect().top;
          api=async path=>{
            check(path.includes("before=3"),"Older messages use the stable first-message cursor");
            return {session:{...current,messages:[message("1"),message("2")],hasOlderMessages:false}};
          };
          await loadOlderMessages();await settle();
          check(historyCache.get(selected).messages.map(m=>m.id).join()==="1,2,3,4","History loads once in chronological order");
          const restored=$("messages").querySelectorAll("article")[2].getBoundingClientRect().top;
          check(Math.abs(restored-previous)<3,`Prepending history retains the visible message position: ${previous} -> ${restored}, scroll ${root.scrollTop}`);
          check(!followOutput&&$("olderMessages").classList.contains("hidden"),"Reading old history must not jump to latest");
          api=async()=>({message:{id:"4",text:"Full downloadable message",thinking:"Full reasoning",
            activities:[{title:"Tool",output:"Complete tool output"}]}});
          const details=Array.from($("messages").querySelectorAll("button")).find(b=>b.textContent==="Load full message and details");
          check(details,"Older hosts' compact messages retain a full-details fallback");details.click();await settle();
          check($("promptReader").open&&$("promptPage").textContent.includes("Complete tool output"),"Full details remain readable");
          $("promptDone").click();
          api=async path=>{
            if(path==="/api/v1/sessions")return {sessions:[{...current,title:"Renamed",historyRevision:"r2"}]};
            throw Error("Detail timeout");
          };
          await refresh();
          check(document.documentElement.dataset.cantripConnected==="true","A healthy tab list keeps connection status independent");
          check($("historyError").textContent.includes("conversation"),"Detail failures are visible");
          check(historyCache.get(selected).messages.length===4,"A failed detail load retains already loaded history");
          const shortMessage=index=>({id:String(index),role:[0,1,4].includes(index)?"user":"assistant",
            text:`Prompt or response ${index}`,activities:[]});
          current={...current,id:"prompt-boundary",messages:Array.from({length:122},(_,index)=>shortMessage(index))};
          $("historyError").textContent="";
          selected=current.id;renderSessions([current]);render(cacheSession(current));await settle();
          const firstID=sidebarLayout?"0":"1";
          check(historyCache.get(selected).messages.length===(sidebarLayout?122:121)&&historyCache.get(selected).messages[0].id===firstID,"Mac keeps three whole exchanges; browser retains its rolling boundary prompt");
          const firstRow=$("messages").querySelector("article");
          check(firstRow.classList.contains("user")&&firstRow.textContent.includes("Prompt or response "+firstID),"The boundary prompt renders before its response");
          positionConversation(0);followOutput=false;await settle();
          const promptTop=firstRow.getBoundingClientRect().top;
          const earlier=sidebarLayout?[{...shortMessage(-2),role:"user"},shortMessage(-1)]:[shortMessage(0)];
          let olderReads=0;
          api=async path=>{
            olderReads++;check(path.includes("before="+firstID),"Older history pages before the retained prompt");
            return {session:{...current,messages:earlier,hasOlderMessages:false}};
          };
          check(olderReads===0,"Rendering never fetches earlier output");
          await loadOlderMessages();await settle();
          check(olderReads===1&&historyCache.get(selected).messages.map(m=>m.id).join()===Array.from({length:sidebarLayout?124:122},(_,i)=>String(i-(sidebarLayout?2:0))).join(),"Explicit paging restores the preceding history exactly once");
          const restoredPromptTop=$("messages").querySelectorAll("article")[earlier.length].getBoundingClientRect().top;
          check(Math.abs(restoredPromptTop-promptTop)<3,`Paging preserves the retained prompt's scroll anchor: ${promptTop} -> ${restoredPromptTop}, scroll ${root.scrollTop}`);
          const updated=cacheSession({...current,messages:Array.from({length:120},(_,i)=>shortMessage(i+4))});
          check(updated.messages.length===(sidebarLayout?126:124)&&updated.messages[0].id===(sidebarLayout?"-2":"0"),"Polling retains explicitly loaded prompts");
          const longTurn={...current,id:"long-turn",hasOlderMessages:false,messages:Array.from({length:130},(_,index)=>({...shortMessage(index),role:index===0?"user":"assistant"}))};
          const retained=cacheSession(longTurn);
          check(retained.messages.length===130&&retained.messages[0].role==="user"&&!retained.hasOlderMessages,"One long turn retains its prompt without inventing older history");
          const reset=cacheSession({...longTurn,historyStartID:"reset",messages:[{...shortMessage(200),role:"user"},shortMessage(201)]});
          check(reset.messages.length===2&&reset.messages[0].id==="200","Reset removes stale prompts");
          const thoughtful={...current,id:"reasoning",hasOlderMessages:false,messages:[{id:"ask",role:"user",text:"Why?",activities:[]},
            {id:"why",role:"assistant",text:"Because.",thinking:"",reasoning:[{title:"Plan"}],reasoningBytes:5000,activities:[]}]};
          selected=thoughtful.id;renderSessions([thoughtful]);render(cacheSession(thoughtful));await settle();
          const reasoningChip=()=>$("messages").querySelector(".reasoning-chip"),reasoningBody=()=>$(reasoningChip().getAttribute("aria-controls"));
          let reasoningReads=0;
          api=async path=>{reasoningReads++;check(path.startsWith("/api/v1/sessions/reasoning/messages/why/reasoning"),`Reasoning loads from its route: ${path}`);
            return {reasoning:[{title:"Plan",text:"The full plan, loaded on open"}],reasoningBytes:5000}};
          check(reasoningChip()?.textContent.includes("Reasoning")&&reasoningChip().getAttribute("aria-expanded")==="false"&&reasoningBody().classList.contains("hidden")&&reasoningReads===0,"Summarized reasoning shows collapsed without a download");
          reasoningChip().click();await settle();
          check(reasoningReads===1&&reasoningBody().textContent.includes("The full plan, loaded on open"),"Opening the reasoning loads its text");
          render(cacheSession(thoughtful));await settle();
          check(reasoningReads===1&&!reasoningBody().classList.contains("hidden")&&reasoningBody().textContent.includes("The full plan, loaded on open"),"Polls keep the loaded reasoning open without reading it again");
        }finally{
          api=originalAPI;token=originalToken;window.requestAnimationFrame=originalFrame;
          if(timer)clearTimeout(timer);timer=null;historyCache.clear();expandedHistory.clear();
          $("historyError").textContent="";selected=null;render(null);renderSessions([]);
        }
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    @MainActor
    private static func testRemoteTabReordering(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        const originalAPI=api,originalRefresh=refresh;
        const settle=()=>new Promise(resolve=>setTimeout(resolve,20));
        let serverTabs=["a","b","c"].map(id=>({id,title:"Duplicate title",supportsTabMetadata:true,
          supportsTabReordering:true,isLocked:true,isStreaming:true,queuedCount:2}));
        let calls=[],release=null,fail=false;
        refresh=()=>Promise.resolve();
        api=(path,options)=>{
          calls.push({path,...JSON.parse(options.body)});
          return new Promise((resolve,reject)=>{release=()=>{
            if(fail){reject(Error("Connection lost"));return}
            const {targetID,placement}=JSON.parse(options.body),id=path.split("/")[4];
            const source=serverTabs.findIndex(s=>s.id===id),moved=serverTabs.splice(source,1)[0];
            const target=serverTabs.findIndex(s=>s.id===targetID);
            serverTabs.splice(target+(placement==="after"?1:0),0,moved);
            resolve({sessions:serverTabs.map(s=>({...s}))});
          }});
        };
        try{
          selected="b";renderSessions(serverTabs);$("draft").value="Unsent draft";
          const originalButton=nav.children[1].children[0];
          const transfer=new DataTransfer();
          nav.children[2].dispatchEvent(new DragEvent("dragstart",{bubbles:true,cancelable:true,dataTransfer:transfer}));
          check(draggedTabID==="c"&&transfer.getData("text/plain")==="cantrip-tab:c","Drag uses stable session IDs");
          renderSessions([...serverTabs].reverse());
          check(nav.firstElementChild.dataset.sessionId==="a","Polling does not rearrange targets during a drag");
          const target=nav.children[0],over=new DragEvent("dragover",{bubbles:true,cancelable:true,dataTransfer:transfer});
          target.dispatchEvent(over);
          check(over.defaultPrevented&&target.classList.contains("drop-target"),"Valid drop targets are highlighted");
          target.dispatchEvent(new DragEvent("drop",{bubbles:true,cancelable:true,dataTransfer:transfer}));
          check(calls.length===1&&calls[0].path==="/api/v1/sessions/c/move"&&calls[0].targetID==="a"&&calls[0].placement==="before","Drop sends one relative move");
          renderSessions([...serverTabs].reverse());
          check(nav.firstElementChild.dataset.sessionId==="a","Pending writes do not show an optimistic or stale order");
          release();await settle();
          check(Array.from(nav.children,s=>s.dataset.sessionId).join()==="c,a,b","Host response determines tab order");
          check(selected==="b"&&$("draft").value==="Unsent draft"&&nav.children[2].children[0]===originalButton,"Moving retains the selected tab, draft and existing controls");
          check(nav.children[0].draggable&&nav.children[0].children[1].disabled,"Locked working tabs can move but not close");

          editTab(serverTabs[0]);$("tabName").value="Unsaved name";
          check($("tabMoveEarlier").disabled&&!$("tabMoveLater").disabled,"Move actions respect list boundaries");
          $("tabMoveLater").click();release();await settle();
          check(serverTabs.map(s=>s.id).join()==="a,c,b"&&$("tabName").value==="Unsaved name","Settings moves preserve unsaved name edits");
          $("tabCancel").click();
          const key=sidebarLayout?"ArrowDown":"ArrowRight";
          nav.firstElementChild.children[0].dispatchEvent(new KeyboardEvent("keydown",{key,altKey:true,bubbles:true,cancelable:true}));
          release();await settle();
          check(serverTabs.map(s=>s.id).join()==="c,a,b","Keyboard moves use the visible list orientation");

          fail=true;const previous=calls.length;
          moveTabBy("b",-1);release();await settle();
          check(calls.length===previous+1&&!movingTab,"Uncertain moves are never replayed");
          check(Array.from(nav.children,s=>s.dataset.sessionId).join()==="c,a,b","Failed moves retain the confirmed order");
          check($("actionError").textContent.includes("may have reached"),"Uncertain moves report an actionable error");
          renderSessions([{id:"legacy",title:"Old host"}]);
          check(!nav.firstElementChild.draggable,"Older hosts do not advertise drag reordering");
        }finally{api=originalAPI;refresh=originalRefresh;draggedTabID=null;movingTab=false;selected=null;renderSessions([])}
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    @MainActor
    private static func testRemoteProgress(webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
        // Offscreen WebKit pauses animation frames; let disclosure/scroll events settle instead.
        const settle=()=>new Promise(resolve=>setTimeout(resolve,50));
        const running={id:"working",title:"Active project",isStreaming:true,status:"Running focused tests",
          queuedCount:2,supportsTabMetadata:true,isLocked:true,messages:[
            {id:"prompt",role:"user",text:"Update this project"},
            {id:"reply",role:"assistant",text:"Preparing the update",thinking:"Inspecting the relevant code",
             activities:[{id:"tool",toolName:"bash",title:"Running focused tests",state:"running",input:"make test"}]}
          ]};
        const ready={id:"ready",title:"Other project",isStreaming:false,queuedCount:0,messages:[]};
        selected=running.id;connection(true);renderSessions([running,ready]);render(running);await settle();
        const progress=$("sessionProgress"),label=$("sessionProgressText");
        const canvasAlpha=(canvas,x,y)=>canvas.getContext("2d").getImageData(x,y,1,1).data[3];
        const hasVisiblePixels=canvas=>{const d=canvas.getContext("2d").getImageData(0,0,canvas.width,canvas.height).data;for(let i=3;i<d.length;i+=4)if(d[i]>24)return true;return false};
        if(!sidebarLayout){
          check(progress.classList.contains("hidden")&&!nav.querySelector(".mascot-thinking-indicator")&&!document.querySelector(".brain-indicator"),"Browser keeps its existing tab presentation without brain SVG");
          const browserMascot=$("messages").querySelector(".run-status .mascot-thinking-indicator");
          check(browserMascot&&browserMascot.tagName==="CANVAS"&&browserMascot.getAttribute("aria-hidden")==="true","Browser shows a decorative thinking mascot canvas");
          check(canvasAlpha(browserMascot,0,0)===0&&canvasAlpha(browserMascot,browserMascot.width-1,0)===0&&hasVisiblePixels(browserMascot),"Browser thinking mascot renders with a transparent background");
        }else{
          const tab=nav.firstElementChild,button=tab.children[0],mascot=button.querySelector(".mascot-thinking-indicator");
          const status=button.querySelector(".session-status"),pinnedMascot=progress.querySelector(".mascot-thinking-indicator");
          check(!document.querySelector(".brain-indicator"),"Legacy brain indicator is completely removed");
          check(label.textContent==="Running focused tests · 2 queued"&&status.textContent===label.textContent,"Host activity and queue count appear in the sidebar and pinned status");
          check(button.getAttribute("aria-label").includes("Active project — Running focused tests · 2 queued · Locked"),"Tab accessibility includes title, activity, queue and lock");
          check(progress.getAttribute("role")==="status"&&progress.getAttribute("aria-live")==="polite","Selected progress is announced accessibly");
          check(mascot&&mascot.tagName==="CANVAS"&&mascot.getAttribute("aria-hidden")==="true","Thinking mascot canvas renders without duplicating accessible status");
          check(canvasAlpha(mascot,0,0)===0&&canvasAlpha(mascot,mascot.width-1,mascot.height-1)===0&&hasVisiblePixels(mascot),"Thinking mascot has transparent corners (no circle or backdrop fill) and visible mascot artwork");
          const reduced=matchMedia("(prefers-reduced-motion: reduce)").matches;
          check(getComputedStyle(mascot).animationName===(reduced?"none":"cantrip-think-bob"),"Active thinking mascot animates unless Reduce Motion is enabled");
          check(getComputedStyle(pinnedMascot).visibility==="visible"&&canvasAlpha(pinnedMascot,0,0)===0&&hasVisiblePixels(pinnedMascot),"Current progress has a visible transparent thinking mascot");
          check(!$("messages").querySelector(".run-status .spinner")&&!$("messages").querySelector(".run-status .mascot-thinking-indicator"),"Mac progress is pinned rather than duplicated at the transcript bottom");
          check(!$("stop").classList.contains("hidden"),"Stop remains available while working");
          const tool=()=>$("messages").querySelector(".activity-strip"),toolSpinner=()=>tool().querySelector(".activity-strip-glyph.running .spinner");
          if(tool().getAttribute("aria-expanded")==="false")tool().click(); // The page remembers it between window sizes.
          await settle();
          check(toolSpinner()&&$(tool().getAttribute("aria-controls")).textContent.includes("Running focused tests"),"Detailed tool activity stays available");
          $("draft").value="Keep my draft";button.focus();
          const textNode=status.firstChild,pinnedText=label.firstChild;
          for(let index=0;index<10;index++){renderSessions([{...running},{...ready}]);render({...running})}
          check(button===nav.firstElementChild.children[0]&&mascot===button.querySelector(".mascot-thinking-indicator"),"Polling preserves controls and running animation nodes");
          check(status.firstChild===textNode&&label.firstChild===pinnedText,"Unchanged polls do not rewrite or reannounce progress text");
          check(document.activeElement===button&&$("draft").value==="Keep my draft","Progress polling preserves focus and drafts");
          check(tool().getAttribute("aria-expanded")==="true"&&$(tool().getAttribute("aria-controls")).textContent.includes("Running focused tests"),"Progress polling preserves open tool details");
          $("messages").style.minHeight="2000px";document.scrollingElement.scrollTop=160;await settle();
          const bounds=progress.getBoundingClientRect();
          check(bounds.top>=0&&bounds.bottom<=innerHeight&&bounds.left>=$("sessionSidebar").getBoundingClientRect().right,"Pinned progress remains visible and separate from the sidebar while reading older output");
          check(document.documentElement.scrollWidth<=innerWidth+1,"Progress must fit narrow windows");
          connection(false);
          check(label.textContent==="Reconnecting… Last known: Running focused tests · 2 queued","Disconnect labels stale progress explicitly");
          check(status.textContent.startsWith("Last known:")&&button.getAttribute("aria-label").includes("Last known:"),"Background tab status also marks stale data");
          check(getComputedStyle(mascot).animationName==="none"&&getComputedStyle(pinnedMascot).animationName==="none","Disconnect pauses activity animation");
          check(getComputedStyle(toolSpinner()).animationName==="none","Stale tool activity must not keep animating");
          render(running);connection(true);
          check(label.textContent==="Running focused tests · 2 queued"&&!status.textContent.includes("Last known:"),"Reconnect restores identical snapshots without waiting for a transcript change");
          const preparing={...running,status:"Preparing context...",queuedCount:0};
          renderSessions([preparing,ready]);render(preparing);
          check(label.textContent==="Preparing context..."&&status.textContent==="Preparing context...","Activity updates without a tab change");
          const fallback={...running,status:"",queuedCount:0};
          renderSessions([fallback,ready]);render(fallback);
          check(label.textContent==="Working…","Streaming without a status still shows progress");
          const literal={...running,status:"<img src=x onerror=alert(1)>",title:"<script>not markup</script>"};
          renderSessions([literal,ready]);render(literal);
          check(label.textContent.includes("<img")&&!progress.querySelector("img")&&!button.querySelector("script"),"Host titles and status stay plain text");
          const longStatus={...running,status:"Processing a detailed project task ".repeat(30)};
          renderSessions([longStatus,ready]);render(longStatus);
          check(label.getBoundingClientRect().height<=parseFloat(getComputedStyle(label).lineHeight)*2+1,"Long status is capped at two lines rather than covering the conversation");
          check(progress.title===longStatus.status+" · 2 queued","Full status remains available on hover and in accessible text");
          const privTab={...running,id:"private-local",title:"Private Local",isLocalPrivate:true,status:"Thinking…",queuedCount:0};
          const prevHostPack=hostMascotActivePack;
          hostMascotActivePack={id:"custom-red",builtIn:false,kind:"vector",palette:{bgTop:"#000000",bgBottom:"#000000",primary:"#FF0000",secondary:"#FF0000",accent:"#FF0000",eye:"#FF0000",cheek:"#FF0000",ink:"#FF0000"},vectorSpec:{archetype:"spiritFox",earStyle:"tallFox",eyeStyle:"luminous",tailStyle:"waveFox",markStyle:"diamondRune",accessory:"none"}};
          selected=privTab.id;renderSessions([running,privTab,ready]);render(privTab);
          const normalCanvas=nav.children[0].children[0].querySelector(".mascot-thinking-indicator");
          const privCanvas=nav.children[1].children[0].querySelector(".mascot-thinking-indicator");
          paintThinkingMascot(normalCanvas);paintThinkingMascot(privCanvas);
          const normalPx=Array.from(normalCanvas.getContext("2d").getImageData(0,0,normalCanvas.width,normalCanvas.height).data);
          const privPx=Array.from(privCanvas.getContext("2d").getImageData(0,0,privCanvas.width,privCanvas.height).data);
          check(privCanvas.dataset.localPrivate==="true"&&pinnedMascot.dataset.localPrivate==="true","Private Local marks its thinking mascot isolated");
          check(normalPx.join(",")!==privPx.join(","),"Custom host mascot does not leak into Private Local thinking indicator");
          hostMascotActivePack=prevHostPack;selected=running.id;
          for(const [session,expected] of [
            [{...running,isStreaming:false,status:null,queuedCount:0},"Ready"],
            [{...running,isStreaming:false,status:null,queuedCount:3},"Ready · 3 queued"],
            [{...running,isStreaming:false,status:null,queuedCount:0,canResume:true},"Paused"]
          ]){
            renderSessions([session,ready]);render(session);
            check(label.textContent===expected&&status.textContent===expected,"Completion, queued and resumable states stay accurate");
            check(getComputedStyle(mascot).visibility==="hidden"&&getComputedStyle(mascot).animationName==="none","Finished work no longer animates");
            check($("stop").classList.contains("hidden"),"Finished work removes Stop");
          }
          check(!$("resume").classList.contains("hidden"),"Paused work retains Resume");
          renderSessions([running,ready]);
          const readyRow=()=>Array.from(nav.children).find(n=>n.dataset.sessionId===ready.id);
          if(!readyRow())nav.querySelector("[data-idle-group-id]").children[0].click();
          readyRow().children[0].click();
          check(selected===ready.id&&label.textContent==="Ready","Selecting another tab immediately switches progress");
          renderSessions([running,ready]);render(ready);
          check(nav.firstElementChild.dataset.streaming==="true"&&progress.dataset.streaming==="false","Background work remains visible without marking the selected tab busy");
          selected="legacy";renderSessions([{id:"legacy",title:"Older host"}]);
          check(label.textContent==="Ready"&&!nav.firstElementChild.children[0].title.includes("undefined"),"Older host snapshots do not leak missing fields");
          $("messages").style.minHeight="";document.scrollingElement.scrollTop=0;
        }
        selected=null;renderSessions([]);render(null);await settle();
        check(progress.classList.contains("hidden")&&label.textContent==="","Removing every tab clears selected progress");
        """, arguments: [:], in: nil, contentWorld: .page)
    }
}
