import Foundation
import Testing
@testable import SwiftAgentKitTools

/// Long command output keeps its start and its end: a failing build or test
/// run prints its error last, and that is the part the agent needs.
struct ShellOutputEndsTests {
    @Test func shortOutputIsUntouched() {
        #expect(ShellTool.keepEnds(head: "hello\nworld", max: 100) == "hello\nworld")
        #expect(ShellTool.keepEnds(head: "ab", tail: "cd", max: 100) == "abcd")
    }

    @Test func longOutputKeepsTheStartAndMostlyTheEnd() {
        let text = (1...5000).map { "line \($0)" }.joined(separator: "\n")
        let kept = ShellTool.keepEnds(head: text, max: 1000)
        #expect(kept.hasPrefix("line 1\nline 2"))
        #expect(kept.hasSuffix("line 5000"))
        #expect(kept.contains("characters cut from the middle; the start and the end are kept"))
        #expect(!kept.contains("line 2500\n"))
        // 200 characters of start, 800 of end, plus the note.
        #expect(kept.count < 1000 + 120)
    }

    @Test func outputDroppedWhileRunningIsCountedAsApproximate() {
        let kept = ShellTool.keepEnds(head: "start\n", tail: "…\nerror: build failed", cutBytes: 50_000, max: 1000)
        #expect(kept.hasPrefix("start\n"))
        #expect(kept.hasSuffix("error: build failed"))
        #expect(kept.contains("about 50000 characters cut"))
    }

    /// The real path: a command printing far more than the tool keeps must
    /// still show its last line — before this change it was never captured.
    @Test func aLongRunningCommandStillShowsItsLastLine() async throws {
        let shell = ShellTool(maxOutputChars: 2000)
        let result = try await shell.execute(parameters: [
            "command": "seq 1 100000; echo 'error: the last line'",
        ])
        let out = result.result
        #expect(out.contains("error: the last line"), "\(out.suffix(300))")
        #expect(out.contains("\n1\n2\n3\n"), "\(out.prefix(300))")
        #expect(out.contains("cut from the middle"))
        #expect(out.count < 2000 + 200)
    }
}
