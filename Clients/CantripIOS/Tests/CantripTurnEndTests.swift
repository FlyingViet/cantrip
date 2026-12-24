import XCTest
@testable import Hermes

final class CantripTurnEndTests: XCTestCase {
    private func message(_ extra: String = "") throws -> CantripRemoteMessage {
        try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(
            #"{"id":"m-1","role":"error","text":"You've hit your limit","thinking":"","activities":[]\#(extra)}"#.utf8))
    }

    func testTheMacsReasonDecodesNextToTheMessageAndIsOptional() throws {
        XCTAssertNil(try message().turnEnd, "an older Mac sends none")
        let limited = try message(#","turnEnd":{"reason":"usageLimit","label":"Usage limit reached","code":"rate_limit"}"#)
        XCTAssertEqual(limited.turnEnd, CantripTurnEnd(reason: "usageLimit", label: "Usage limit reached", code: "rate_limit"))
        XCTAssertEqual(limited.presentedText, "You've hit your limit")
        let newer = try message(#","turnEnd":{"reason":"solarFlare","label":"The sun did it"}"#)
        XCTAssertEqual(newer.turnEnd?.label, "The sun did it", "a reason this build doesn't know still shows")
        XCTAssertNil(try message(#","turnEnd":{"reason":"unknown"}"#).turnEnd?.label)
    }

    func testARowRedrawsWhenTheReasonArrives() throws {
        func revision(_ message: CantripRemoteMessage) -> Int {
            CantripTranscriptRow.revision(forFamiliarMessage: message, isLive: false, threadLine: nil,
                                          canReply: false, canPinToDuoPane: false, spacesCount: 0)
        }
        XCTAssertNotEqual(revision(try message()), revision(try message(#","turnEnd":{"reason":"cancelled","label":"Stopped"}"#)))
    }
}
