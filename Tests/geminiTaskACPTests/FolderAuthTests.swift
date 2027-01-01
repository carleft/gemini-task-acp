import Foundation
import SQLite3

final class FolderAuthTests {
    func runAll() throws {
        try testFolderBookmarkResolvesConnectedFolders()
        testFolderTestArrayRequiresCustomPlist()
        try testT3ScratchDirectoryDetection()
        try testScratchAndWorkspaceSessionsCompleteWithoutFolderBlocking()
        try testGenericScratchAndUnauthorizedSessionsPassThrough()
        testConnectedFoldersFailsClosedWithoutAlias()
        try testExplicitAliasSkipsAmbiguousResolver()
    }

    func testConnectedFoldersFailsClosedWithoutAlias() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-auth-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        let dict: NSDictionary = [
            "user1_connected_folders_bookmarks": [:],
            "user2_connected_folders_bookmarks": [:],
        ]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))
        XCTAssertEqual(
            FolderAuthResolver.connectedFolders(environment: ["GEMINI_TASK_ACP_PLIST": plist.path], plist: plist.path),
            []
        )
    }

    func testExplicitAliasSkipsAmbiguousResolver() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("Gemini.plist")
        let bookmark = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let dict: NSDictionary = ["user9_connected_folders_bookmarks": ["projects": bookmark]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))
        let folders = FolderAuthResolver.connectedFolders(
            environment: ["GEMINI_TASK_ACP_PLIST": plist.path],
            alias: "user9",
            plist: plist.path
        )
        XCTAssertEqual(folders, [FolderAuthResolver.canonical(folder.path)])
    }

    func testFolderBookmarkResolvesConnectedFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("Projects")
        let ai = projects.appendingPathComponent("AI")
        try FileManager.default.createDirectory(at: ai, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("Gemini.plist")
        let bookmark = try projects.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let dict: NSDictionary = ["user9_connected_folders_bookmarks": ["projects": bookmark]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))
        let folders = FolderAuthResolver.connectedFolders(
            environment: ["GEMINI_TASK_ACP_PLIST": plist.path, "GEMINI_TASK_ACP_USER_ALIAS": "user9"],
            alias: "user9",
            plist: plist.path
        )
        XCTAssertEqual(folders, [FolderAuthResolver.canonical(projects.path)])
    }

    func testFolderTestArrayRequiresCustomPlist() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-auth-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Work")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plist = root.appendingPathComponent("Gemini.plist")
        let dict: NSDictionary = ["test_connected_folders": [folder.path]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))
        let ignored = FolderAuthResolver.connectedFolders(environment: [:], alias: "user9", plist: plist.path)
        XCTAssertEqual(ignored, [])
        let used = FolderAuthResolver.connectedFolders(
            environment: ["GEMINI_TASK_ACP_PLIST": plist.path],
            alias: "user9",
            plist: plist.path
        )
        XCTAssertEqual(used, [FolderAuthResolver.canonical(folder.path)])
    }

    func testT3ScratchDirectoryDetection() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-scratch-\(UUID().uuidString)")
        let scratch = home.appendingPathComponent(".t3/scratch")
        let dated = scratch.appendingPathComponent("2026-12-18-abc")
        let custom = home.appendingPathComponent("custom-t3")
        let customDated = custom.appendingPathComponent("scratch/2026-12-18-abc")
        try FileManager.default.createDirectory(at: dated, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customDated, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(dated.path, home: home.path, environment: [:]))
        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(scratch.path, home: home.path, environment: [:]))
        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(scratch.path + "/", home: home.path, environment: [:]))
        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(
            scratch.appendingPathComponent("2026-12-18-abc/sub").path,
            home: home.path,
            environment: [:]
        ))
        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(
            dated.path,
            home: home.path,
            environment: ["T3CODE_HOME": "   "]
        ))

        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory(home.appendingPathComponent(".t3").path, home: home.path, environment: [:]))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory(
            home.appendingPathComponent(".t3/real-workspace").path,
            home: home.path,
            environment: [:]
        ))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory(
            home.appendingPathComponent(".t3/scratch2").path,
            home: home.path,
            environment: [:]
        ))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory(home.path, home: home.path, environment: [:]))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory("", home: home.path, environment: [:]))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory("   ", home: home.path, environment: [:]))

        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(
            customDated.path,
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertTrue(T3CodeClientAdapter.isScratchDirectory(
            custom.path + "/scratch",
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory(
            dated.path,
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory(
            custom.path + "/scratch-other",
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
        XCTAssertFalse(T3CodeClientAdapter.isScratchDirectory(
            custom.path,
            home: home.path,
            environment: ["T3CODE_HOME": custom.path]
        ))
    }

    func testScratchAndWorkspaceSessionsCompleteWithoutFolderBlocking() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemdex-scratch-flow-\(UUID().uuidString)")
        let t3Home = root.appendingPathComponent("t3home")
        let scratchCwd = t3Home.appendingPathComponent("scratch/2026-12-18-abc")
        let workspaceCwd = t3Home.appendingPathComponent("real-workspace")
        let authorized = root.appendingPathComponent("authorized")
        for dir in [scratchCwd, workspaceCwd, authorized] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Gemini.plist")
        let dict: NSDictionary = ["test_connected_folders": [authorized.path]]
        XCTAssertTrue(dict.write(toFile: plist.path, atomically: true))

        withEnvironment([
            "T3CODE_HOME": t3Home.path,
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_LOG": root.appendingPathComponent("last-turn.log").path,
        ]) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1]])

            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": scratchCwd.path, "mcpServers": []],
            ])
            let created = transport.response(id: 2)
            let sessionId = (created?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            XCTAssertNil(store.get(sessionId)?.mountDir)

            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 10)
            let stopReason = (finished?["result"] as? [String: Any])?["stopReason"] as? String
            XCTAssertEqual(stopReason, "end_turn")
            let submissions = driver.recordedSubmissions()
            XCTAssertEqual(submissions.count, 1)
            XCTAssertEqual(submissions.first?.mountDir, "")
            XCTAssertEqual(submissions.first?.prompt, "hello")
            XCTAssertFalse(submissions.first?.prompt.contains("[Working Directory:") ?? true)
            XCTAssertNil(store.get(sessionId)?.mountDir)

            // P0: Unauthorized workspace is no longer blocked with -32602; it passes through
            // and injects [Working Directory: <cwd>] on turn 1.
            server.handle([
                "jsonrpc": "2.0",
                "id": 4,
                "method": "session/new",
                "params": ["cwd": workspaceCwd.path, "mcpServers": []],
            ])
            let workspace = transport.response(id: 4)
            let workspaceId = (workspace?["result"] as? [String: Any])?["sessionId"] as? String ?? ""
            XCTAssertFalse(workspaceId.isEmpty)
            XCTAssertNil(store.get(workspaceId)?.mountDir)
            server.handle([
                "jsonrpc": "2.0",
                "id": 5,
                "method": "session/prompt",
                "params": ["sessionId": workspaceId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let workspaceFinished = transport.waitForResponse(id: 5, timeout: 10)
            XCTAssertNil(workspaceFinished?["error"])
            XCTAssertEqual((workspaceFinished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            let allSubmissions = driver.recordedSubmissions()
            XCTAssertEqual(allSubmissions.count, 2)
            XCTAssertEqual(allSubmissions[1].mountDir, "")
            XCTAssertTrue(allSubmissions[1].prompt.contains("[Working Directory: \(FolderAuthResolver.canonical(workspaceCwd.path))]"))
        }
    }

    func testGenericScratchAndUnauthorizedSessionsPassThrough() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("generic-folderless-\(UUID().uuidString)")
        let cwd = root.appendingPathComponent("unauth")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("empty.plist")
        XCTAssertTrue(NSDictionary().write(toFile: plist.path, atomically: true))
        let baseEnv = [
            "GEMINI_TASK_ACP_PLIST": plist.path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
        ]
        let adapter = GenericClientAdapter()
        XCTAssertFalse(adapter.isFolderlessSession(cwd: cwd.path, environment: baseEnv, home: root.path))
        XCTAssertTrue(adapter.isFolderlessSession(
            cwd: cwd.appendingPathComponent("job").path,
            environment: ["GEMINI_TASK_ACP_SCRATCH_DIRS": cwd.path],
            home: root.path
        ))
        XCTAssertFalse(adapter.isFolderlessSession(
            cwd: root.appendingPathComponent("elsewhere").path,
            environment: ["GEMINI_TASK_ACP_SCRATCH_DIRS": cwd.path],
            home: root.path
        ))

        withEnvironment(
            [
                "GEMINI_TASK_ACP_PLIST": plist.path,
                "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            ],
            clearing: [
                "T3CODE_THREAD_ID",
                "T3CODE_HOME",
                "GEMINI_TASK_ACP_CLIENT_ADAPTER",
                "GEMINI_TASK_ACP_SCRATCH_DIRS",
            ]
        ) {
            let driver = MockAgentDriver()
            let store = SessionStore(directory: root.appendingPathComponent("state"), environment: [:])
            let transport = RecordingTransport()
            let server = AcpSessionServer(driver: driver, sessions: store, mock: false, transport: transport)
            server.handle([
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "zed", "title": "Zed"]],
            ])
            server.handle([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "session/new",
                "params": ["cwd": cwd.path, "mcpServers": []],
            ])
            let sessionId = ((transport.response(id: 2)?["result"] as? [String: Any])?["sessionId"] as? String) ?? ""
            XCTAssertFalse(sessionId.isEmpty)
            server.handle([
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": ["sessionId": sessionId, "prompt": [["type": "text", "text": "hello"]]],
            ])
            let finished = transport.waitForResponse(id: 3, timeout: 3)
            XCTAssertEqual((finished?["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
            XCTAssertNil(transport.response(id: 3)?["error"])
            XCTAssertNil(store.get(sessionId)?.mountDir)
            let submitted = driver.recordedSubmissions().first?.prompt ?? ""
            XCTAssertTrue(submitted.contains("[Working Directory: \(FolderAuthResolver.canonical(cwd.path))]"))
            XCTAssertTrue(submitted.hasSuffix("hello"))
        }
    }
}
