import Foundation

/// Post-write corruption gate for the file tools. Tool-call content sometimes
/// arrives corrupted in transit (model long-argument degradation and/or
/// streaming chunk loss — observed live three times: dropped imports, leaked
/// `+` diff markers, truncation around 6KB). The write tools verify what
/// landed and roll back on failure, so corruption can never persist.
///
/// Design rules:
/// - FALSE POSITIVES ARE WORSE THAN MISSES: a wrongly-rejected valid write
///   blocks the agent. Heuristics are limited to one high-precision signature
///   (mass leaked diff markers); everything else uses a REAL parser for the
///   language, or passes.
/// - Parsers must be fast and side-effect-free (parse/format-check modes).
///   A missing parser binary, timeout, or crash = verification SKIPPED, never
///   a rejection.
/// Which interpreter judges a file.
///
/// A file should be checked by the interpreter that will actually RUN it, not
/// by whichever copy of the language the machine happens to expose first. The
/// host knows that: Naseem runs Python from its own venv, so it names that
/// venv here. Without it the verifier falls back to the newest copy on the
/// machine, which is a decent guess and nothing more.
public struct WriteVerifierConfig: Sendable, Equatable {
    /// File extension → absolute path of the interpreter to use for it.
    public var interpreters: [String: String]
    public init(interpreters: [String: String] = [:]) { self.interpreters = interpreters }
    public static let `default` = WriteVerifierConfig()
}

/// Why a write was refused — and, crucially, whether resending it could
/// possibly help.
public enum WriteRejection: Sendable, Equatable {

    /// The bytes were damaged on the way in (leaked diff markers, truncation).
    /// Resending really can fix this.
    case transitCorruption(String)

    /// The bytes arrived intact and the language rejected them. Resending the
    /// same content fails identically — saying "corrupted, resend" here is how
    /// an agent ends up in a loop with no way out.
    case syntax(reason: String, judgedBy: String)

    public var reason: String {
        switch self {
        case .transitCorruption(let r): return r
        case .syntax(let r, _): return r
        }
    }

    /// What to tell the model to do about it.
    public var guidance: String {
        switch self {
        case .transitCorruption:
            return """
            The file was NOT changed (original restored). The content arrived corrupted \
            in transit — resend the write; for large files write in chunks: an initial \
            write_file under ~4KB, then append:true pieces, each under ~4KB.
            """
        case .syntax(_, let judgedBy):
            return """
            The file was NOT changed (original restored). This is NOT transit corruption: \
            the content arrived intact and \(judgedBy) rejected it, so resending the same \
            content will fail in exactly the same way. Fix the syntax. If the code is \
            correct for a newer version of the language, write for the version above — \
            that is the one this machine will run the file with.
            """
        }
    }
}

public enum WriteVerifier {

    /// Files above this size skip external-parser verification (perf guard).
    public static let maxVerifiedBytes = 2_000_000

    /// Per-extension parse commands (syntax check only, no mutation).
    /// Each is (executable-resolution names, arguments-before-path).
    /// `versionArgs` names the flag that prints the binary's version. When a
    /// machine has several copies of an interpreter, the NEWEST one decides —
    /// see `resolve`.
    private static let parsers: [String: (names: [String], args: [String], versionArgs: [String]?)] = [
        "dart": (["dart"], ["format", "--output=none"], ["--version"]),
        "swift": (["swiftc"], ["-parse"], nil),
        "py": (["python3"], ["-m", "py_compile"], ["-V"]),
        "js": (["node"], ["--check"], ["--version"]),
        "mjs": (["node"], ["--check"], ["--version"]),
    ]

    /// Extensions treated as code for the leaked-diff-marker heuristic.
    private static let codeExtensions: Set<String> = [
        "dart", "swift", "py", "js", "ts", "tsx", "jsx", "mjs", "java", "kt",
        "c", "cc", "cpp", "h", "hpp", "m", "mm", "rs", "go", "rb", "json",
    ]

    /// Reason only, for callers that do not act on the distinction.
    public static func corruptionReason(path: String, content: String,
                                        config: WriteVerifierConfig = .default) async -> String? {
        await rejection(path: path, content: content, config: config)?.reason
    }

    /// nil = content looks fine (or is unverifiable — fail open); otherwise why
    /// it was refused, and whether resending it could help.
    public static func rejection(path: String, content: String,
                                 config: WriteVerifierConfig = .default) async -> WriteRejection? {
        let ext = (path as NSString).pathExtension.lowercased()

        // 1. High-precision transit-corruption signature: many lines carrying
        //    a leaked unified-diff `+` prefix in a non-patch code file.
        if codeExtensions.contains(ext), ext != "diff", ext != "patch" {
            let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            let leaked = lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("++") }.count
            if leaked >= 5, lines.count > 0, Double(leaked) / Double(lines.count) > 0.2 {
                return .transitCorruption(
                    "content contains \(leaked) lines with leaked unified-diff '+' prefixes — "
                    + "this is patch syntax bleeding into file content (transit corruption)")
            }
        }

        // 2. JSON: parse in-process (fast, always available). Config files
        //    that allow comments (tsconfig, VS Code settings, .jsonc) are
        //    parsed as JSON with comments: refusing them cost a React run four
        //    steps (2026-10-05). A truly broken one is still refused.
        if ext == "json" || ext == "jsonc" {
            let commentsAllowed = allowsJSONComments(path: path)
            let text = commentsAllowed ? strippingJSONComments(content) : content
            if (try? JSONSerialization.jsonObject(with: Data(text.utf8),
                                                  options: [.fragmentsAllowed])) == nil {
                return .syntax(reason: commentsAllowed ? "content is not valid JSON (comments and trailing commas are fine in this file)"
                                                       : "content is not valid JSON",
                               judgedBy: "the JSON parser")
            }
            return nil
        }

        // 3. Language parser, when available. Fail open on any infrastructure
        //    problem (missing binary, timeout, crash). Everything below waits on
        //    child processes (interpreter probes, the parser itself — up to 10 s),
        //    so it runs off the cooperative pool (see BlockingWork).
        return await BlockingWork.run { parserRejection(ext: ext, content: content, config: config) }
    }

    /// Files whose format is "JSON with comments" by convention.
    static func allowsJSONComments(path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name.hasSuffix(".jsonc") { return true }
        if (name.hasPrefix("tsconfig") || name.hasPrefix("jsconfig")) && name.hasSuffix(".json") { return true }
        if ["devcontainer.json", ".devcontainer.json", ".eslintrc.json", "deno.json", ".babelrc.json"].contains(name) { return true }
        return path.contains("/.vscode/") && name.hasSuffix(".json")
    }

    /// JSON with comments → JSON: drops // and /* */ comments outside strings
    /// and commas right before } or ].
    static func strippingJSONComments(_ text: String) -> String {
        var out = ""
        var chars = Array(text)
        var i = 0, inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\", i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1
            } else if c == "\"" {
                inString = true; out.append(c); i += 1
            } else if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" { i += 1 }
            } else if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
            } else {
                out.append(c); i += 1
            }
        }
        chars = Array(out)
        var result = ""
        var quoted = false, escaped = false
        for (j, c) in chars.enumerated() {
            if quoted {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { quoted = false }
            } else if c == "\"" {
                quoted = true
            } else if c == "," {
                var k = j + 1
                while k < chars.count, chars[k].isWhitespace { k += 1 }
                if k < chars.count, chars[k] == "}" || chars[k] == "]" { continue }
            }
            result.append(c)
        }
        return result
    }

    /// The blocking part of `rejection`: resolve an interpreter, run its parser.
    private static func parserRejection(ext: String, content: String,
                                        config: WriteVerifierConfig) -> WriteRejection? {
        // The host's interpreter wins: it is the one that will run the file.
        // Only when it is absent (or unusable) do we guess at the machine's own.
        let hosted = config.interpreters[ext].flatMap {
            FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        }
        guard content.utf8.count <= maxVerifiedBytes,
              let parser = parsers[ext],
              let executable = hosted ?? resolve(names: parser.names, versionArgs: parser.versionArgs)
        else { return nil }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("write-verify-\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do { try Data(content.utf8).write(to: tmp) } catch { return nil }

        var outcome = runParser(executable: executable, args: parser.args + [tmp.path])
        // A `.js` file may be an ES module (`import`, `export`, `import.meta`)
        // that the project runs as one — through `"type": "module"` or a
        // bundler — while this copy, outside the project, reads as a classic
        // script to a Node older than 22. Valid Vite code was refused that way
        // (2026-12-02). Refuse only what fails both as a script and as a module.
        if ext == "js", case .failed = outcome {
            let asModule = tmp.deletingPathExtension().appendingPathExtension("mjs")
            defer { try? FileManager.default.removeItem(at: asModule) }
            if (try? Data(content.utf8).write(to: asModule)) != nil,
               case .passed = runParser(executable: executable, args: parser.args + [asModule.path]) {
                outcome = .passed
            }
        }

        switch outcome {
        case .failed(let diagnostics):
            // Name the interpreter. A rejection is only as trustworthy as the
            // binary that made it, and the reader — model or person — cannot
            // judge it without knowing which one ran.
            let judge = executable
                + (versionString(of: executable, versionArgs: parser.versionArgs).map { " (\($0))" } ?? "")
            return .syntax(reason: "content failed the syntax check run by \(judge):\n\(diagnostics)",
                           judgedBy: judge)
        case .passed, .unavailable:
            return nil
        }
    }

    /// Whether a real parser exists for this extension on this machine —
    /// used by tests to skip environment-dependent assertions.
    public static func parserAvailable(forExtension ext: String) -> Bool {
        if ext == "json" { return true }
        guard let parser = parsers[ext.lowercased()] else { return false }
        return resolve(names: parser.names, versionArgs: parser.versionArgs) != nil
    }

    // MARK: - Process plumbing

    private enum ParseOutcome { case passed, failed(String), unavailable }

    /// Thread-safe accumulator for a pipe drained on the reader's queue.
    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock(); bytes.append(chunk); lock.unlock()
        }
        var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
    }

    private static let resolveLock = NSLock()
    nonisolated(unsafe) private static var resolved: [String: String?] = [:]

    private static func resolve(names: [String], versionArgs: [String]?) -> String? {
        for name in names {
            resolveLock.lock()
            if let cached = resolved[name] { resolveLock.unlock(); return cached }
            resolveLock.unlock()

            let found = newest(among: candidates(for: name), versionArgs: versionArgs)

            resolveLock.lock()
            resolved[name] = found
            resolveLock.unlock()
            if let found { return found }
        }
        return nil
    }

    /// Every copy of a binary this machine has: the usual install prefixes,
    /// whatever this process's PATH resolves to (version managers like fvm or
    /// asdf), and what the login shell resolves to.
    ///
    /// The login shell matters for an app started from the Dock: its own PATH
    /// is the bare system one, while the commands the agent runs go through
    /// `zsh -lc` and see the user's real PATH. On one Mac the verifier judged
    /// JavaScript with /usr/local/bin/node 21 while the project ran on
    /// ~/.local/bin/node 26, and refused valid code (2026-12-02).
    static func candidates(for name: String) -> [String] {
        var paths = ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
            .map { "\($0)/\(name)" }
            .filter { FileManager.default.isExecutableFile(atPath: $0) }
        for found in [which(name), loginShellWhich(name)].compactMap({ $0 }) where !paths.contains(found) {
            paths.append(found)
        }
        return paths
    }

    /// `command -v <name>` in a login shell, as the agent's shell commands
    /// see it. Bounded (5 s): a slow or broken profile must not hold up a
    /// write. Only an absolute path to an executable counts — an alias or a
    /// shell function is not something the verifier can run.
    static func loginShellWhich(_ name: String) -> String? {
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }),
              FileManager.default.isExecutableFile(atPath: "/bin/zsh") else { return nil }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/zsh")
        probe.arguments = ["-lc", "command -v \(name)"]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        probe.standardInput = FileHandle.nullDevice
        let collected = OutputBox()
        pipe.fileHandleForReading.readabilityHandler = { collected.append($0.availableData) }
        guard (try? probe.run()) != nil else {
            pipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        let deadline = Date().addingTimeInterval(5)
        while probe.isRunning && Date() < deadline { usleep(20_000) }
        pipe.fileHandleForReading.readabilityHandler = nil
        if probe.isRunning { probe.terminate(); probe.waitUntilExit(); return nil }
        collected.append(pipe.fileHandleForReading.readDataToEndOfFile())
        guard probe.terminationStatus == 0,
              let out = String(data: collected.data, encoding: .utf8) else { return nil }
        let path = out.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    /// Pick the newest of several copies.
    ///
    /// This is the fix for a real false rejection: macOS ships
    /// /usr/bin/python3 3.9, and a machine with a modern Python installed
    /// alongside it still hit the 3.9 one first, so any file using `match`
    /// (3.10) or `type` aliases (3.12) was reported to the model as corrupted
    /// content and rolled back. The file was fine; the judge was eleven
    /// releases out of date. Order on a list is not a judgement about which
    /// interpreter the user meant — the version is.
    static func newest(among candidates: [String], versionArgs: [String]?) -> String? {
        guard candidates.count > 1, let versionArgs else { return candidates.first }
        let ranked = candidates.map { (path: $0, version: parseVersion(versionString(of: $0, versionArgs: versionArgs) ?? "")) }
        // Nobody reported a version: fall back to list order rather than guess.
        guard ranked.contains(where: { !$0.version.isEmpty }) else { return candidates.first }
        return ranked.max(by: { lexicographicallyPrecedes($0.version, $1.version) })?.path
    }

    /// Compare version components, treating a missing component as zero, so
    /// 3.12 beats 3.9 and 3.12.1 beats 3.12.
    static func lexicographicallyPrecedes(_ a: [Int], _ b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let l = i < a.count ? a[i] : 0
            let r = i < b.count ? b[i] : 0
            if l != r { return l < r }
        }
        return false
    }

    /// The first dotted number in a version banner ("Python 3.12.8",
    /// "v22.3.0", "Dart SDK version: 3.5.0 (stable)"), as components.
    static func parseVersion(_ banner: String) -> [Int] {
        guard let match = banner.range(of: #"\d+(\.\d+)+"#, options: .regularExpression) else { return [] }
        return banner[match].split(separator: ".").compactMap { Int($0) }
    }

    /// Run a binary's version flag and return the banner, or nil.
    static func versionString(of executable: String, versionArgs: [String]?) -> String? {
        guard let versionArgs else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = versionArgs
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe          // python 3.9 and older print -V to stderr
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let banner = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (banner?.isEmpty ?? true) ? nil : banner
    }

    private static func which(_ name: String) -> String? {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        probe.arguments = [name]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        guard probe.terminationStatus == 0,
              let out = String(data: data, encoding: .utf8) else { return nil }
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    private static func runParser(executable: String, args: [String]) -> ParseOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        // Drain the pipe WHILE the parser runs. Reading only after it exits
        // deadlocks any parser whose diagnostics exceed the 64 KB pipe buffer:
        // it blocks on write, never exits, and the wait below times out.
        let collected = OutputBox()
        out.fileHandleForReading.readabilityHandler = { handle in
            collected.append(handle.availableData)
        }
        do { try process.run() } catch {
            out.fileHandleForReading.readabilityHandler = nil
            return .unavailable
        }

        // Bounded wait (10s) — a hung parser must never hang the write tool.
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            process.terminate()
            out.fileHandleForReading.readabilityHandler = nil
            return .unavailable
        }
        out.fileHandleForReading.readabilityHandler = nil
        collected.append(out.fileHandleForReading.readDataToEndOfFile())
        let data = collected.data
        guard process.terminationStatus != 0 else { return .passed }
        let diagnostics = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .failed(String(diagnostics.prefix(600)))
    }

    /// Retained for callers that only ever meant transit corruption.
    static var retryGuidance: String { WriteRejection.transitCorruption("").guidance }
}
