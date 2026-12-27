import AppKit
import WebKit
import XCTest
@testable import Cantrip

/// The browser client's Live pane, in a real page: a question, a permission ask and a child tab's action are listed
/// with their chat cards, answered on the chat's own path, and gone once answered here or on another device.
@MainActor
final class WaitingPromptsWebXCTests: XCTestCase {
    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: ((Error?) -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?(nil) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done?(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { done?(error) }
    }

    private var webView: WKWebView!
    private var window: NSWindow!

    override func setUp() async throws {
        _ = NSApplication.shared
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 700), configuration: configuration)
        window = NSWindow(contentRect: webView.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        let delegate = Loaded()
        webView.navigationDelegate = delegate
        try await withCheckedThrowingContinuation { (loaded: CheckedContinuation<Void, Error>) in
            delegate.done = { error in delegate.done = nil; error.map { loaded.resume(throwing: $0) } ?? loaded.resume() }
            webView.loadHTMLString(RemoteControlServer.webApp, baseURL: URL(string: "http://127.0.0.1:9"))
        }
        _ = try await webView.callAsyncJavaScript(Self.fixture, contentWorld: .page)
    }

    override func tearDown() async throws { window.close(); webView = nil; window = nil }

    /// A Mac with two open tabs whose list loses a prompt as soon as it is answered.
    private static let fixture = """
    window.check=(value,message)=>{if(!value)throw Error(message)};pair(false);if(timer)clearTimeout(timer);timer=null;
    window.confirm=()=>true;window.requestAnimationFrame=callback=>setTimeout(callback,0);
    window.settle=()=>new Promise(resolve=>setTimeout(resolve,60));
    const expiresAt=Date.now()/1000+600,ask=(id,kind,title,more={})=>({id,kind,source:"Agent",title,detail:"",choices:[],allowsFreeform:false,expiresAt,...more});
    window.question=ask("q1","question","Which color?",{choices:["Blue","Red"],allowsFreeform:true});
    window.permission=ask("p1","approval","Run make test?");
    window.child={id:"c1",state:"finished",title:"Fix the build",prompt:"Fix it",branch:"child/fix",statusLine:"Finished",updatedAt:1,actions:["open","retry","discard"],files:[]};
    window.host={revision:1,prompts:[{id:"q1",type:"input",sessionID:"asks",originTitle:"Asking tab",input:question},
      {id:"p1",type:"input",sessionID:"asks",originTitle:"Asking tab",input:permission},
      {id:"c1",type:"child",sessionID:"asks",originTitle:"Asking tab",child},{id:"x1",type:"later-kind",sessionID:"asks"}]};
    window.answered=id=>{host.prompts=host.prompts.filter(p=>p.id!==id);host.revision++};
    window.tab=(id,title)=>({id,title,isStreaming:false,messages:[],pendingInputCount:id==="asks"?host.prompts.filter(p=>p.type==="input").length:0,
      pendingInputs:id==="asks"?host.prompts.filter(p=>p.type==="input").map(p=>p.input):[]});
    window.posts=[];token="fixture";selected="other";
    api=async(path,options={})=>{
      if(options.method==="POST"){posts.push([path,options.body?JSON.parse(options.body):null]);const id=path.match(/(?:input|children)\\/([^/]+)/)?.[1];if(window.refuse)throw Error(window.refuse);answered(id);return {accepted:true}}
      if(path==="/api/v1/actions/open")return {actions:[],prompts:host.prompts,revision:"r"+host.revision};
      if(path==="/api/v1/sessions")return {sessions:[tab("other","Other tab"),tab("asks","Asking tab")],approvalsRevision:"r"+host.revision};
      return {session:tab(path.split("/")[4].split("?")[0],"Tab")}};
    window.live=()=>$("activityInspector").querySelector(".insp-approvals");
    window.inLive=label=>Array.from(live()?.querySelectorAll("button")||[]).filter(b=>b.textContent===label);
    window.listed=()=>Array.from(live()?.querySelectorAll("[data-prompt]")||[]).map(row=>row.dataset.prompt).join();
    window.openLive=async()=>{await refresh();await settle();$("toggleInspector").click();await settle()};
    """

    private func run(_ script: String) async throws {
        do { _ = try await webView.callAsyncJavaScript(script, contentWorld: .page) } catch {
            XCTFail((error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? "\(error)")
        }
    }

    func testAQuestionAPermissionAskAndAChildActionShowInLiveAndAreGoneAfterTheAnswer() async throws {
        try await run("""
        await openLive();
        check(listed()==="q1,p1,c1","Everything waiting is listed, what stops work first, an unknown kind left out: "+listed());
        check(live()===$("activityInspector").querySelector(".insp-body").firstElementChild,"It is first in Live");
        check(live().querySelector("h3").textContent==="Waiting for you (3)","The heading counts it");
        check($("toggleInspector").getAttribute("aria-label")==="Inspector, 3 waiting for you","The button counts each once: "+$("toggleInspector").getAttribute("aria-label"));
        check(!$("activityInspector").textContent.includes("Needs Attention"),"No second row for the same tab");
        inLive("Blue")[0].click();await settle();await settle();
        check(listed()==="p1,c1","The answered question is gone: "+listed());
        answered("p1");await refresh();await settle();
        check(listed()==="c1","A permission ask answered on another device is gone: "+listed());
        inLive("Discard")[0].click();await settle();await settle();
        check(listed()===""&&live().classList.contains("hidden"),"The discarded child is gone");
        check($("toggleInspector").getAttribute("aria-label")==="Inspector","Nothing left to count");
        check(selected==="other","Answering in Live leaves the open tab alone");
        """)
    }

    func testAnAnswerInLiveIsTheOneTheChatSends() async throws {
        try await run("""
        await openLive();
        const press=async(find)=>{const kept=host.prompts;posts.length=0;find().click();await settle();await settle();const sent=JSON.stringify(posts);host.prompts=kept;host.revision++;await refresh();await settle();return sent};
        const inChat=(id,label)=>()=>Array.from($("messages").querySelector(`.input-card[data-id="${id}"]`).querySelectorAll("button")).find(b=>b.textContent===label);
        const fromLive=[await press(()=>inLive("Blue")[0]),await press(()=>inLive("Approve once")[0]),await press(()=>inLive("Deny")[0])];
        selectTab("asks");renderedPayload="";await refresh();await settle();
        const fromChat=[await press(inChat("q1","Blue")),await press(inChat("p1","Approve once")),await press(inChat("p1","Deny"))];
        check(fromLive.join()===fromChat.join(),"Live "+fromLive+" chat "+fromChat);
        check(fromLive[0]==='[["/api/v1/sessions/asks/input/q1",{"decision":"submit","text":"Blue"}]]',fromLive[0]);
        const discard=await press(()=>inLive("Discard")[0]),card=childResultCard("asks",child,null);document.body.append(card);
        const chat=await press(()=>Array.from(card.querySelectorAll("button")).find(b=>b.textContent==="Discard"));card.remove();
        check(discard===chat&&discard.includes("/api/v1/sessions/asks/children/c1/discard"),"Live "+discard+" chat "+chat);
        """)
    }

    func testATypedAnswerSurvivesARedrawAndARefusalSaysWhy() async throws {
        try await run("""
        await openLive();
        const field=()=>live().querySelector("input[type=text]");field().value="Teal";field().focus();
        answered("p1");await refresh();await settle();renderActivityInspector(lastRenderedSession);
        check(listed()==="q1,c1"&&field().value==="Teal"&&document.activeElement===field(),"The typed answer and its place stay");
        check(!canReloadUI(),"A page update waits for the typed answer");
        window.refuse="This request already expired.";inLive("Send")[0].click();await settle();await settle();
        check(live().textContent.includes("already expired")&&field().value==="Teal"&&!inLive("Send")[0].disabled,"A refused answer says why and can be sent again");
        window.refuse="";inLive("Send")[0].click();await settle();await settle();
        check(posts.at(-1)[1].text==="Teal"&&listed()==="c1","The typed answer is sent and the question leaves");
        """)
    }
}
