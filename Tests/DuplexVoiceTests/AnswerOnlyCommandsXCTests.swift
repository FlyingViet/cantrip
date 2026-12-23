import XCTest
@testable import Cantrip

/// An answer-only question runs commands that only read. Some of those start another program, or write a
/// file, when given one option or variable; that is refused, and the plain command beside it still runs.
final class AnswerOnlyCommandsXCTests: XCTestCase {
    func testAReadingCommandThatWouldStartAnotherProgramIsRefused() {
        let pairs = [ // refused, its allowed twin
            ("rg --pre ./run.sh TODO", "rg TODO"), ("rg --pre=./run.sh TODO", "rg --pre-glob '*.md' TODO"),
            ("rg --hostname-bin ./run.sh TODO", "rg --pretty TODO"), ("ag --pager ./run.sh TODO", "ag TODO"),
            ("tree -o out.txt", "tree -L 2"), ("file -C -m magic", "file README.md"),
            ("sort --compress-program=./run.sh big.txt", "sort -u big.txt"),
            ("GIT_EXTERNAL_DIFF=./run.sh git diff", "git diff"), ("FOO=1 GIT_PAGER=./run.sh git log", "FOO=1 git log"),
            ("PATH=/tmp/x; git status", "grep PATH= .env"), ("env GIT_SSH_COMMAND=./x git remote -v", "git remote -v"),
            ("RIPGREP_CONFIG_PATH=./rc rg TODO", "ls | rg TODO"), ("git log -1 && rg --pre ./run.sh TODO", "git log -1 && rg TODO"),
        ]
        for (refused, allowed) in pairs {
            XCTAssertFalse(TabAskPolicy.isReadOnlyCommand(refused), refused)
            XCTAssertTrue(TabAskPolicy.isReadOnlyCommand(allowed), allowed)
        }
    }
}
