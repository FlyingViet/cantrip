@testable import Cantrip
import Foundation
import JavaScriptCore
import XCTest

/// The browser shows the same Devices page, from the hosts' shared fixture, and never offers to approve.
@MainActor
final class ClusterWebSettingsXCTests: XCTestCase {
    private func context() throws -> JSContext {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail("Settings JavaScript: \(error?.toString() ?? "")") }
        js.evaluateScript("""
        const localStorage={};let calls=[];function setTimeout(){return 0}function clearTimeout(){}
        function node(tag){return {tagName:tag,children:[],attributes:{},textContent:"",classList:{add(){},remove(){},toggle(){},contains(){return false}},
          append(...i){this.children.push(...i.filter(x=>x!=null).map(x=>typeof x==="string"?{textContent:x}:x))},replaceChildren(...i){this.children=[];this.append(...i)},setAttribute(k,v){this.attributes[k]=v},focus(){},addEventListener(){},showModal(){}}}
        const document={activeElement:null,createElement:node},elements={};const $=id=>elements[id]||(elements[id]=node("div"));
        function el(tag,cls="",text){const n=node(tag);n.className=cls;if(text!==undefined)n.textContent=text;return n}
        function all(n,out=[]){out.push(n);for(const c of n.children||[])all(c,out);return out}
        function text(n){return all(n).map(x=>x.textContent||"").join(" ")}
        function api(path){calls.push(path);return new Promise(()=>{})}
        """)
        js.evaluateScript(RemoteControlServer.webAppSettingsScript)
        return js
    }

    /// Each service opens to its own fields and says where it can run; its buttons work from the browser.
    func testEachServiceHasAPageWithLiveButtons() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/devices-page.json"))) as? [String: Any])
        let sections = try XCTUnwrap((fixture["cases"] as? [[String: Any]])?.compactMap { $0["sections"] as? [[String: Any]] }.first { $0.contains { ($0["id"] as? String)?.hasPrefix("service.") == true } })
        let js = try context()
        js.setObject(["version": 1, "revision": "r", "mac": "Desk", "pages": [["id": "macs", "title": "Devices", "sections": sections]]] as [String: Any], forKeyedSubscript: "manifest" as NSString)
        js.evaluateScript("""
        const drawn=projectMacSettings(manifest,{},true).devices.primary.filter(i=>i.wireSection.startsWith("service."));
        const state={open:new Set(),errors:{},nodes:{},result:null};
        const boxes=drawn.map(item=>renderMacSettingsSectionBox(state,item,"Desk"));
        const builds=all(boxes[0]).filter(n=>n.tagName==="button");
        """)
        func check(_ script: String, _ message: String) { XCTAssertEqual(js.evaluateScript(script)?.toBool(), true, message) }
        check(#"drawn.map(i=>i.section.title).join()==="Builds,Board,Media,Private,Signs,New"&&boxes.every(b=>b.tagName==="details")"#, "one page for each")
        check(#"text(boxes[0]).includes("Runs on")&&text(boxes[0]).includes("Any device")"#, "it says where it can run")
        check(#"text(boxes[4]).includes("No eligible host: Desk B has no signing")"#, "and why it runs nowhere")
        check(#"builds.map(b=>b.textContent).join()==="Move to Desk A,Restart,Stop"&&builds.every(b=>!b.disabled)"#, "its buttons are live")
    }

    /// An open upgrade can be paused, resumed and stopped from the browser; starting one needs an owner's device.
    func testAnUpgradeHasLiveControlsAndALockedStart() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/devices-page.json"))) as? [String: Any])
        let upgrades = (fixture["cases"] as? [[String: Any]] ?? []).compactMap { ($0["sections"] as? [[String: Any]])?.first { $0["id"] as? String == "upgrade" } }
            // The host's own window signs by itself; no client gets that page.
            .filter { !($0["fields"] as? [[String: Any]] ?? []).contains { ($0["signed"] as? [String: Any])?["byHost"] as? Bool == true } }
        XCTAssertGreaterThan(upgrades.count, 4)
        var seen: Set<String> = []
        for section in upgrades {
            let js = try context()
            js.setObject(["version": 1, "revision": "r", "mac": "Desk", "pages": [["id": "macs", "title": "Devices", "sections": [section]]]] as [String: Any], forKeyedSubscript: "manifest" as NSString)
            js.evaluateScript("""
            const state={open:new Set(),errors:{},nodes:{},result:null};
            const boxes=projectMacSettings(manifest,{},true).devices.primary.map(item=>renderMacSettingsSectionBox(state,item,"Desk"));
            const buttons=boxes.flatMap(b=>all(b)).filter(n=>n.tagName==="button");
            """)
            XCTAssertEqual(js.evaluateScript("boxes.length")?.toInt32(), 1)
            let live = (js.evaluateScript("buttons.filter(b=>!b.disabled).map(b=>b.textContent)")?.toArray() as? [String]) ?? []
            XCTAssertFalse(live.contains { $0.hasPrefix("Upgrade All Devices") }, "\(live)")
            seen.formUnion(live)
        }
        XCTAssertEqual(seen, ["Pause Upgrade", "Resume Upgrade", "Stop Upgrade"])
    }

    func testDrawsTheSharedDevicesPageLockedAndOpensAnotherDevice() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/devices-page.json"))) as? [String: Any])
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])
        let sections = try XCTUnwrap(cases.compactMap { $0["sections"] as? [[String: Any]] }.first { sections in
            sections.contains { $0["id"] as? String == "joinRequests" && ($0["fields"] as? [[String: Any]])?.contains { $0["readOnly"] as? Bool == true } == true }
        }, "a paired client's page with a join request")
        let js = try context()
        let manifest: [String: Any] = ["version": 1, "revision": "r", "mac": "Desk", "pages": [["id": "macs", "title": "Devices", "sections": sections]]]
        js.setObject(manifest, forKeyedSubscript: "manifest" as NSString)
        js.evaluateScript("""
        const drawn=projectMacSettings(manifest,{},true).devices.primary;
        const state={open:new Set(),errors:{},nodes:{},result:null};
        const boxes=drawn.map(item=>renderMacSettingsSectionBox(state,item,"Desk"));
        const buttons=boxes.flatMap(b=>all(b)).filter(n=>n.tagName==="button");
        """)
        func check(_ script: String, _ message: String) { XCTAssertEqual(js.evaluateScript(script)?.toBool(), true, message) }
        XCTAssertEqual(js.evaluateScript("drawn.length")?.toInt32(), Int32(sections.count), "every section, all on Devices")
        check(#"!buttons.some(b=>b.textContent.includes("Use This Device"))"#, "the browser has no key to enrol")
        check(#"buttons.filter(b=>b.textContent.startsWith("Approve ")).length>0&&buttons.filter(b=>/^(Approve |Remove )/.test(b.textContent)).every(b=>b.disabled)"#, "approvals are locked")
        check(#"boxes.some(b=>text(b).includes("Approve on a paired device."))"#, "and say where to go")
        check(#"boxes.some(b=>text(b).includes("All devices"))"#, "with the cluster's own scope labels")
        check(#"buttons.some(b=>b.textContent==="Cordon"&&!b.disabled)"#, "unsigned actions stay live")
        check(#"macSettingsPath({device:null})==="/api/v1/settings"&&macSettingsPath({device:"desk b"})==="/api/v1/settings?device=desk%20b""#, "a single device's requests are unchanged")
    }
}
