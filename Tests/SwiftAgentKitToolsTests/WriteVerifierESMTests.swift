import Testing
import Foundation
@testable import SwiftAgentKitTools

/// Valid ES-module JavaScript must survive the verifier whatever Node it
/// finds. A Vite `api.js` using `import.meta.env` was refused as broken by a
/// Node 21 that read it as a classic script (2026-12-02).
struct WriteVerifierESMTests {

    static let viteModule = """
    const API = import.meta.env.VITE_API_URL ?? 'http://localhost:8001'

    export async function fetchTasks() {
      const res = await fetch(`${API}/api/tasks`)
      return res.json()
    }
    """

    @Test func esModuleJavaScriptIsNotRefused() async throws {
        try #require(await BlockingWork.run { WriteVerifier.parserAvailable(forExtension: "js") })
        let verdict = await WriteVerifier.rejection(path: "/tmp/src/api.js", content: Self.viteModule)
        #expect(verdict == nil, "valid ES-module code was refused: \(verdict?.reason ?? "")")
    }

    /// The module retry, on a Node older than 22 when this machine has one
    /// (set as the host's interpreter so it is the one that judges).
    static let oldNode: String? = ["/usr/local/bin/node", "/opt/homebrew/bin/node", "/usr/bin/node"].first { path in
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = ["--version"]
        let pipe = Pipe(); p.standardOutput = pipe
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        let v = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (WriteVerifier.parseVersion(v).first ?? 99) < 22
    }

    @Test(.enabled(if: oldNode != nil, "needs a Node older than 22"))
    func oldNodeAcceptsTheModuleOnSecondTry() async throws {
        let old = try #require(Self.oldNode)
        let config = WriteVerifierConfig(interpreters: ["js": old])
        #expect(await WriteVerifier.rejection(path: "/tmp/src/api.js", content: Self.viteModule, config: config) == nil)
        let broken = await WriteVerifier.rejection(path: "/tmp/src/api.js", content: "export const x = ;\n", config: config)
        #expect(broken != nil)
    }

    @Test func classicScriptStillPasses() async throws {
        try #require(await BlockingWork.run { WriteVerifier.parserAvailable(forExtension: "js") })
        let script = "const fs = require('fs')\nmodule.exports = { read: p => fs.readFileSync(p, 'utf8') }\n"
        #expect(await WriteVerifier.rejection(path: "/tmp/lib.js", content: script) == nil)
    }

    /// The second try must not wave real errors through.
    @Test func brokenJavaScriptIsStillRefused() async throws {
        try #require(await BlockingWork.run { WriteVerifier.parserAvailable(forExtension: "js") })
        let verdict = await WriteVerifier.rejection(path: "/tmp/src/api.js", content: "export const x = ;\n")
        guard case .syntax = verdict else {
            Issue.record("a real syntax error must still be refused")
            return
        }
    }

    /// The login shell's answer is an absolute, runnable path — or nothing.
    @Test func loginShellResolvesAnAbsolutePath() async {
        let ls = await BlockingWork.run { WriteVerifier.loginShellWhich("ls") }
        #expect(ls?.hasPrefix("/") ?? false)
        #expect(await BlockingWork.run { WriteVerifier.loginShellWhich("no-such-binary-xyz") } == nil)
        #expect(await BlockingWork.run { WriteVerifier.loginShellWhich("ls; echo hi") } == nil,
                "names are never passed to the shell unchecked")
    }

    /// The login shell's copy joins the candidates, so newest-wins can see it.
    @Test func candidatesIncludeTheLoginShellCopy() async {
        let (fromShell, all) = await BlockingWork.run {
            (WriteVerifier.loginShellWhich("ls"), WriteVerifier.candidates(for: "ls"))
        }
        if let fromShell { #expect(all.contains(fromShell)) }
    }
}
