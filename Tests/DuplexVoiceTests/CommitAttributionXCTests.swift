import XCTest
@testable import Cantrip

/// Claude Code sessions Cantrip starts get settings that hide commit and PR attribution, whose
/// `Co-Authored-By: Claude … <noreply address>` trailer the public-repo privacy scan rejects.
final class CommitAttributionXCTests: XCTestCase {
    func testClaudeSettingsHideCommitAndPRAttribution() throws {
        let json = CommitAttribution.claudeSettingsJSON(adding: ["claudeMdExcludes": ["/x/CLAUDE.md"]])
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["attribution"] as? [String: String], ["commit": "", "pr": ""])
        XCTAssertEqual(object["includeCoAuthoredBy"] as? Bool, false)
        XCTAssertEqual(object["claudeMdExcludes"] as? [String], ["/x/CLAUDE.md"])
        print("CLAUDE-SETTINGS \(json)")
    }
}
