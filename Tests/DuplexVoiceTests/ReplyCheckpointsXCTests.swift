import Foundation
import JavaScriptCore
import XCTest
@testable import Cantrip

/// A context checkpoint in a reply is shown as one collapsed "Checkpoint, part N" row, never as raw
/// text (`ReplyCheckpoints`, and the browser's copy of it).
final class ReplyCheckpointsXCTests: XCTestCase {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private struct Case {
        let name: String, reply: String, streaming: Bool, after: Int, pieces: NSArray
    }

    private func cases() throws -> [Case] {
        let data = try Data(contentsOf: Self.repo.appendingPathComponent("Specs/turn-events/reply-checkpoints.v1.json"))
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(document["cases"] as? [[String: Any]]).map {
            Case(name: try XCTUnwrap($0["name"] as? String), reply: try XCTUnwrap($0["reply"] as? String),
                 streaming: try XCTUnwrap($0["streaming"] as? Bool), after: try XCTUnwrap($0["after"] as? Int),
                 pieces: try XCTUnwrap($0["pieces"] as? NSArray))
        }
    }

    private func plain(_ pieces: [ReplyCheckpoints.Piece]) -> NSArray {
        pieces.map { piece -> [String: Any] in
            switch piece {
            case .text(let text): ["text": text]
            case .checkpoint(let row): ["part": row.part, "checkpoint": row.text, "complete": row.complete]
            }
        } as NSArray
    }

    /// The page's script on a document with just enough of a DOM to read the rows back.
    private func browser() throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "script error") }
        context.evaluateScript("""
        const document={createElement:tag=>({tag,style:{},children:[],textContent:"",open:false,append(...nodes){this.children.push(...nodes)}})};
        const openRows=new Set();
        function remember(details,key){details.key=key;details.open=openRows.has(key);return details}
        function statusIcon(state){return {tag:"icon",state,children:[],textContent:""}}
        function appendProse(parent,text){parent.append({tag:"prose",textContent:text,children:[]})}
        """)
        context.evaluateScript(RemoteControlServer.webAppReplyCheckpointScript)
        return context
    }

    func testAReplyIsItsTextAndANumberedMarkerForEachCheckpoint() {
        let reply = "Stopping here.\n\n```cantrip-checkpoint\nGoal: ship\nState: half\n```\n\nAll steps passed."
        let done = ReplyCheckpoints.extract(from: reply)
        XCTAssertEqual(done.visible, "Stopping here.\n\nAll steps passed.")
        XCTAssertEqual(done.checkpoints, [.init(part: 1, text: "Goal: ship\nState: half", complete: true)])
        XCTAssertEqual(done.checkpoints.first?.title, "Checkpoint, part 1")
        XCTAssertEqual(ReplyCheckpoints.fence, ContextCheckpoint.fence)
    }

    /// Every moment of a block being written: no part of it, or of its fence, is in the text.
    func testACheckpointBeingWrittenIsNeverRawText() {
        let intro = "Stopping here.\n\n"
        let block = "```cantrip-checkpoint\nGoal: ship\nState: half\n```"
        for length in 1...block.count {
            let live = ReplyCheckpoints.extract(from: intro + block.prefix(length), streaming: true)
            XCTAssertEqual(live.visible.trimmingCharacters(in: .newlines), "Stopping here.", "after \(length) characters")
            if length >= "```cantrip-checkpoint\n".count {
                XCTAssertEqual(live.checkpoints.map(\.part), [1], "after \(length) characters")
                XCTAssertEqual(live.checkpoints.first?.complete, length == block.count)
            }
        }
    }

    func testTheSwiftAndBrowserSplittersFollowTheSharedCases() throws {
        let context = try browser()
        let split = try XCTUnwrap(context.objectForKeyedSubscript("replyCheckpointPieces"))
        var recorded: [[String: Any]] = []
        for item in try cases() {
            let swift = plain(ReplyCheckpoints.pieces(in: item.reply, streaming: item.streaming, after: item.after))
            let web = try XCTUnwrap(split.call(withArguments: [item.reply, item.streaming, item.after])?.toArray() as NSArray?)
            XCTAssertEqual(swift, item.pieces, "Swift: \(item.name)")
            XCTAssertEqual(web, item.pieces, "browser: \(item.name)")
            recorded.append(["name": item.name, "splitter": "swift", "pieces": swift])
            recorded.append(["name": item.name, "splitter": "web", "pieces": web])
        }
        guard let folder = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !folder.isEmpty else { return }
        try JSONSerialization.data(withJSONObject: ["pieces": recorded], options: [.sortedKeys])
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("reply_checkpoints.json"), options: .atomic)
    }

    /// The web remote's row is a closed `<details>` (which screen readers announce as collapsed or
    /// expanded) named by its part; a row the reader opened stays open when the page redraws.
    func testTheWebRowIsCollapsedUntilOpenedAndHoldsTheWholeCheckpoint() throws {
        let context = try browser()
        let draw = """
        (()=>{const parent=document.createElement("div");
        appendReplyProse(parent,"Before\\n\\n```cantrip-checkpoint\\nGoal: ship\\nState: half\\n```\\n\\nAfter","m1",false,6);
        return JSON.stringify(parent.children.map(n=>n.tag==="details"?[n.tag,n.open,n.children[0].tag,n.children[0].children[1].textContent,n.children[1].textContent]:[n.tag,n.textContent]))})()
        """
        let row = { (open: Bool) in
            "[[\"prose\",\"Before\"],[\"details\",\(open),\"summary\",\"Checkpoint, part 7\",\"Goal: ship\\nState: half\"],[\"prose\",\"After\"]]"
        }
        XCTAssertEqual(context.evaluateScript(draw)?.toString(), row(false))
        context.evaluateScript("openRows.add('checkpoint:m1:7')")
        XCTAssertEqual(context.evaluateScript(draw)?.toString(), row(true))
        XCTAssertEqual(context.evaluateScript("latestWebNote('One\\n\\n```cantrip-checkpoint\\nGoal: a',5)")?.toString(),
                       "Checkpoint, part 1", "a folded note's preview names the checkpoint")
        XCTAssertTrue(RemoteControlServer.webApp.contains("function appendReplyProse("), "the page carries the script")
    }

    func testAnUnclosedCheckpointIsClosedBeforeTheReplyGoesOn() {
        let open = "A\n\n```cantrip-checkpoint\nGoal: ship"
        let next = open + ReplyCheckpoints.missingClose(in: open) + "\n\nThe answer."
        XCTAssertEqual(ReplyCheckpoints.pieces(in: next).last, .text("The answer."))
        XCTAssertEqual(ReplyCheckpoints.missingClose(in: next), "")
        XCTAssertEqual(ReplyCheckpoints.missingClose(in: "```bash\nls"), "")
    }
}
