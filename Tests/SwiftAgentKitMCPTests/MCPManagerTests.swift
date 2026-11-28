import XCTest
import SwiftAgentKit
import MCP
@testable import SwiftAgentKitMCP

final class MCPManagerTests: XCTestCase {

    func testManagerCreatesWithNoConnections() async {
        let manager = MCPManager()
        let servers = await manager.connectedServers()
        XCTAssertTrue(servers.isEmpty)
    }

    func testConfigStdioEquality() {
        let config = MCPClientConfig.stdio(command: "npx", args: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"])
        switch config {
        case .stdio(let command, let args, _):
            XCTAssertEqual(command, "npx")
            XCTAssertEqual(args, ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"])
        case .http:
            XCTFail("Expected stdio config")
        }
    }

    func testConfigHTTP() {
        let url = URL(string: "http://localhost:8080")!
        let config = MCPClientConfig.http(endpoint: url)
        switch config {
        case .http(let endpoint, _):
            XCTAssertEqual(endpoint, url)
        case .stdio:
            XCTFail("Expected http config")
        }
    }

    /// A server that exits at once must fail `connect` right away. Before the
    /// MCP fork's fix the client's loop spun at 100% CPU on the ended stream
    /// and `connect` only gave up at the timeout.
    func testServerThatExitsAtOnceFailsQuickly() async {
        let manager = MCPManager(connectTimeout: 30)
        let started = Date()
        do {
            _ = try await manager.connect(.stdio(command: "/usr/bin/true", args: []))
            XCTFail("connected to a server that exited")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 5, "failed at the timeout, not when the server exited")
        }
        let servers = await manager.connectedServers()
        XCTAssertTrue(servers.isEmpty)
    }

    func testMCPServerInfo() {
        let info = MCPServerInfo(name: "test-server", version: "1.0.0")
        XCTAssertEqual(info.name, "test-server")
        XCTAssertEqual(info.version, "1.0.0")
    }

    func testMCPResourceInfo() {
        let res = MCPResourceInfo(
            uri: "file:///tmp/test.txt",
            name: "Test File",
            description: "A test resource",
            serverName: "fs-server"
        )
        XCTAssertEqual(res.uri, "file:///tmp/test.txt")
        XCTAssertEqual(res.name, "Test File")
        XCTAssertEqual(res.description, "A test resource")
        XCTAssertEqual(res.serverName, "fs-server")
    }

    func testMCPManagerErrorDescription() {
        let error = MCPManagerError.resourceNotFound("file:///missing")
        XCTAssertEqual(error.localizedDescription, "MCP resource not found: file:///missing")
    }

    func testListResourcesEmpty() async {
        let manager = MCPManager()
        let resources = try? await manager.listResources()
        XCTAssertTrue(resources?.isEmpty ?? false)
    }

    func testResourcesContextBlockEmpty() async throws {
        let manager = MCPManager()
        let block = try await manager.resourcesContextBlock()
        XCTAssertEqual(block, "")
    }

    func testExecutableResolverFindsCommandOnPATH() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-resolver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("test-mcp")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let resolved = try MCPExecutableResolver.resolve(
            "test-mcp",
            environment: ["PATH": directory.path]
        )
        XCTAssertEqual(resolved.standardizedFileURL, executable.standardizedFileURL)
    }

    func testExecutableResolverFindsUserLocalBinForGUIEnvironment() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-home-\(UUID().uuidString)", isDirectory: true)
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let executable = bin.appendingPathComponent("npx")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let resolved = try MCPExecutableResolver.resolve(
            "npx",
            environment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: home
        )
        XCTAssertEqual(resolved.standardizedFileURL, executable.standardizedFileURL)
    }

    func testEnrichedEnvironmentMakesResolvedCommandDependenciesDiscoverable() {
        let home = URL(fileURLWithPath: "/Users/tester")
        let environment = MCPExecutableResolver.enrichedEnvironment(
            ["PATH": "/usr/bin:/bin", "CUSTOM": "value"],
            homeDirectory: home
        )

        XCTAssertEqual(environment["CUSTOM"], "value")
        XCTAssertEqual(
            environment["PATH"],
            "/Users/tester/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        )
    }

    func testWithMCPTimeoutReturnsFastResult() async throws {
        let value = try await withMCPTimeout(5) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testWithMCPTimeoutThrowsOnSlowOperation() async {
        do {
            _ = try await withMCPTimeout(0.05) {
                try await Task.sleep(nanoseconds: 2_000_000_000) // 2s, well past the 50ms timeout
                return 1
            }
            XCTFail("Expected a timeout error")
        } catch let error as MCPManagerError {
            if case .timedOut = error { /* expected */ } else {
                XCTFail("Expected .timedOut, got \(error)")
            }
        } catch {
            XCTFail("Expected MCPManagerError.timedOut, got \(error)")
        }
    }

    /// Live: connect to a real filesystem MCP server via stdio and verify tools
    /// are bridged. Gated on SAK_LIVE_TESTS=1 (needs npx; pre-warm the package so
    /// the connect completes within the default handshake timeout).
    ///   SAK_LIVE_TESTS=1 swift test --filter testLiveConnectsFilesystemServer
    func testLiveConnectsFilesystemServer() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAK_LIVE_TESTS"] == "1")

        let manager = MCPManager()
        defer { Task { await manager.disconnectAll() } }

        let tmp = NSTemporaryDirectory()
        _ = try await manager.connect(.stdio(
            command: "npx",
            args: ["-y", "@modelcontextprotocol/server-filesystem", tmp]
        ))

        let servers = await manager.connectedServers()
        XCTAssertFalse(servers.isEmpty, "expected a connected server")

        let tools = try await manager.bridgedTools()
        XCTAssertFalse(tools.isEmpty, "expected bridged tools from the filesystem server")
        XCTAssertTrue(
            tools.contains { $0.name.contains("directory") || $0.name.contains("file") },
            "expected a file/directory tool, got: \(tools.map(\.name))"
        )
    }

    func testRootsBecomeFileDirectoryURIs() {
        let roots = MCPManager.mcpRoots(from: [
            URL(fileURLWithPath: "/Users/someone"),
            URL(fileURLWithPath: "/tmp/with space/../out"),
        ])
        XCTAssertEqual(roots.map(\.uri), ["file:///Users/someone/", "file:///tmp/out/"])
        XCTAssertEqual(roots.map(\.name), ["someone", "out"])
    }

    func testManagerKeepsOfferedRoots() async {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        let manager = MCPManager(roots: [tmp])
        let roots = await manager.roots
        XCTAssertEqual(roots, [tmp])
        let none = await MCPManager().roots
        XCTAssertTrue(none.isEmpty)
    }

    /// Live: chrome-devtools-mcp saves a screenshot inside an offered root.
    /// Without roots it answers "is not within any of the configured workspace
    /// roots" for every path. Needs npx + Chrome; pre-warm the package.
    ///   SAK_LIVE_TESTS=1 swift test --filter testLiveChromeDevToolsWritesInsideRoot
    func testLiveChromeDevToolsWritesInsideRoot() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAK_LIVE_TESTS"] == "1")

        // Outside the temp directory: chrome-devtools-mcp always allows temp,
        // so a temp folder would pass with no roots at all.
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/mcp-roots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = MCPManager(roots: [dir])
        defer { Task { await manager.disconnectAll() } }
        _ = try await manager.connect(.stdio(
            command: "npx",
            args: ["-y", "chrome-devtools-mcp@latest", "--isolated", "--headless"]
        ))

        let tools = try await manager.bridgedTools()
        let list = try XCTUnwrap(tools.first { $0.name == "list_pages" })
        let pages = try await list.execute(parameters: [:]).result
        // "1: about:blank [selected]" — the id of the open page.
        let pageId = try XCTUnwrap(pages.split(separator: "\n")
            .lazy.compactMap { Int($0.prefix { $0.isNumber }) }.first, pages)
        let shot = try XCTUnwrap(tools.first { $0.name == "take_screenshot" })
        let file = dir.appendingPathComponent("shot.png")
        let result = try await shot.execute(parameters: ["pageId": pageId, "filePath": file.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "screenshot not written: \(result)")
    }

    func testExecutableResolverReportsMissingCommand() {
        XCTAssertThrowsError(
            try MCPExecutableResolver.resolve(
                "definitely-not-an-mcp-command",
                environment: ["PATH": ""],
                homeDirectory: URL(fileURLWithPath: "/nonexistent")
            )
        ) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "MCP executable not found: definitely-not-an-mcp-command. Install it or provide an absolute path."
            )
        }
    }

    func testMCPBridgeExtractsImagesFromContent() {
        let content: [Tool.Content] = [
            .text(text: "here is the page", annotations: nil, _meta: nil),
            .image(data: Data([0xAB, 0xCD]).base64EncodedString(), mimeType: "image/png", annotations: nil, _meta: nil),
        ]
        let images = MCPToolBridge.imagesFrom(content)
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images[0].mimeType, "image/png")
        XCTAssertEqual(images[0].base64, Data([0xAB, 0xCD]).base64EncodedString())
    }

    func testBridgedToolCarriesTheReadOnlyHint() {
        let client = Client(name: "test", version: "1")
        let reader = MCPToolBridge(tool: Tool(name: "search", description: "", inputSchema: .object([:]),
                                              annotations: .init(readOnlyHint: true)),
                                   client: client, serverName: "s")
        let writer = MCPToolBridge(tool: Tool(name: "create", description: "", inputSchema: .object([:]),
                                              annotations: .init(readOnlyHint: false)),
                                   client: client, serverName: "s")
        let silent = MCPToolBridge(tool: Tool(name: "other", description: "", inputSchema: .object([:])),
                                   client: client, serverName: "s")
        XCTAssertEqual(reader.readOnlyHint, true)
        XCTAssertEqual(writer.readOnlyHint, false)
        XCTAssertNil(silent.readOnlyHint)
    }
}
