import SwiftUI
import XCTest
@testable import Hermes

final class CantripTurnDiffTests: XCTestCase {
    func testDecodesMessageCheckpointAndBackwardCompatibleAbsence() throws {
        let withCheckpointJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "role": "assistant",
          "text": "Updated parser.",
          "thinking": "",
          "activities": [],
          "checkpoint": {
            "checkpointID": "22222222-2222-2222-2222-222222222222",
            "fileCount": 2,
            "additions": 14,
            "deletions": 3,
            "kind": "turn",
            "files": [
              {"path": "Sources/Foo.swift", "status": "modified", "additions": 10, "deletions": 3, "isBinary": false},
              {"path": "Sources/Bar.swift", "status": "added", "additions": 4, "deletions": 0, "isBinary": false}
            ]
          }
        }
        """
        let decoded = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(withCheckpointJSON.utf8))
        let summary = try XCTUnwrap(decoded.checkpoint)
        XCTAssertEqual(summary.checkpointID, "22222222-2222-2222-2222-222222222222")
        XCTAssertEqual(summary.fileCount, 2)
        XCTAssertEqual(summary.additions, 14)
        XCTAssertEqual(summary.deletions, 3)
        XCTAssertEqual(summary.pillLabel, "2 files")
        XCTAssertEqual(summary.files?.count, 2)
        XCTAssertEqual(summary.files?[1].statusBadge, "A")

        // Older hosts omitting `checkpoint` decode cleanly with nil.
        let legacyJSON = #"{"id":"33333333-3333-3333-3333-333333333333","role":"assistant","text":"Legacy reply","thinking":"","activities":[]}"#
        let legacy = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.checkpoint)
    }

    func testDecodesTurnDiffAndRevertConflictPayload() throws {
        let diffJSON = """
        {
          "checkpoint": {
            "id": "22222222-2222-2222-2222-222222222222",
            "checkpointID": "22222222-2222-2222-2222-222222222222",
            "sessionID": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            "messageID": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
            "beforeTree": "0123456789abcdef0123456789abcdef01234567",
            "afterTree": "fedcba9876543210fedcba9876543210fedcba98",
            "fileCount": 1,
            "additions": 2,
            "deletions": 1,
            "kind": "turn"
          },
          "files": [
            {
              "path": "Sources/App.swift",
              "status": "modified",
              "additions": 2,
              "deletions": 1,
              "isBinary": false,
              "truncated": false,
              "hunks": [
                {
                  "header": "@@ -10,3 +10,4 @@ func run()",
                  "oldStart": 10,
                  "oldCount": 3,
                  "newStart": 10,
                  "newCount": 4,
                  "lines": [
                    {"kind": "context", "oldLine": 10, "newLine": 10, "text": "let a = 1"},
                    {"kind": "removed", "oldLine": 11, "text": "let b = 2"},
                    {"kind": "added", "newLine": 11, "text": "let b = 3"},
                    {"kind": "added", "newLine": 12, "text": "let c = a + b"}
                  ]
                }
              ]
            }
          ],
          "truncated": false
        }
        """
        let diff = try JSONDecoder().decode(CantripTurnDiffResponse.self, from: Data(diffJSON.utf8))
        XCTAssertEqual(diff.files.count, 1)
        XCTAssertEqual(diff.files[0].hunks[0].lines.count, 4)
        XCTAssertTrue(diff.files[0].hunks[0].hasChanges)

        let conflictJSON = #"{"conflict":true,"conflictingFiles":["Sources/App.swift"],"error":"Newer edits exist"}"#
        let conflict = try JSONDecoder().decode(CantripRevertConflictPayload.self, from: Data(conflictJSON.utf8))
        XCTAssertEqual(conflict.conflict, true)
        XCTAssertEqual(conflict.conflictingFiles, ["Sources/App.swift"])
    }

    func testInlineReviewCommentBatchPromptFormatsSortedFileLineAndHunks() {
        let hunk = CantripTurnDiffHunk(
            header: "@@ -4,2 +4,3 @@ func parse()",
            oldStart: 4, oldCount: 2, newStart: 4, newCount: 3,
            lines: [
                CantripTurnDiffLine(kind: "context", oldLine: 4, newLine: 4, text: "guard !input.isEmpty else { return }"),
                CantripTurnDiffLine(kind: "added", oldLine: nil, newLine: 5, text: "let count = input.count"),
                CantripTurnDiffLine(kind: "context", oldLine: 5, newLine: 6, text: "print(count)"),
            ]
        )
        let snippet = CantripInlineDiffComment.snippet(in: hunk, around: 1, radius: 1)
        XCTAssertTrue(snippet.contains("+let count = input.count"))

        let comments = [
            CantripInlineDiffComment(
                filePath: "Sources/Z.swift", lineNumber: 42, lineKind: "added",
                hunkHeader: "@@ -40,1 +40,2 @@", hunkSnippet: "+return nil", note: "Handle empty array instead of returning nil"
            ),
            CantripInlineDiffComment(
                filePath: "Sources/A.swift", lineNumber: 5, lineKind: "added",
                hunkHeader: hunk.header, hunkSnippet: snippet, note: "Avoid shadowing count"
            ),
            CantripInlineDiffComment(
                filePath: "Sources/Empty.swift", lineNumber: 1, lineKind: "context",
                hunkHeader: "", hunkSnippet: "", note: "   "
            ),
        ]
        let prompt = CantripInlineDiffComment.formatReviewPrompt(comments)
        XCTAssertTrue(prompt.contains("1. `Sources/A.swift:5` — Avoid shadowing count"))
        XCTAssertTrue(prompt.contains("2. `Sources/Z.swift:42` — Handle empty array instead of returning nil"))
        XCTAssertFalse(prompt.contains("Empty.swift"))
        XCTAssertTrue(prompt.contains("```diff"))
        XCTAssertTrue(prompt.contains("@@ -4,2 +4,3 @@ func parse()"))
    }

    func testSyntaxHighlighterProducesAttributedTextAndRespectsLineLengthGuard() {
        let swiftLine = #"let msg: String = "hello" // greet 42"#
        let highlighted = CantripCodeSyntaxHighlighter.highlight(swiftLine, filePath: "Demo.swift", colorScheme: .dark)
        XCTAssertEqual(String(highlighted.characters), swiftLine)
        // Multiple styled runs must exist (keyword + type + string + comment).
        XCTAssertGreaterThan(highlighted.runs.count, 3)

        let hugeLine = String(repeating: "a", count: CantripCodeSyntaxHighlighter.maxHighlightChars + 50)
        let bounded = CantripCodeSyntaxHighlighter.highlight(hugeLine, filePath: "Minified.js", colorScheme: .light)
        XCTAssertEqual(String(bounded.characters).count, hugeLine.count)
        XCTAssertEqual(bounded.runs.count, 1)
    }
}
