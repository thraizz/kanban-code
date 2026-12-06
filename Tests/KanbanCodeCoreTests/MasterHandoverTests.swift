import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KanbanCodeRemoteKit
import Testing

@testable import KanbanCodeCore

/// Records the tmux sessions a master starts instead of running them.
private final class RecordingTmux: TmuxManagerPort, @unchecked Sendable {
    private let lock = NSLock()
    private var _created: [(name: String, command: String?)] = []
    private var _killed: [String] = []
    private var _pasted: [String] = []
    private var _failCreate: String?
    var pasted: [String] { lock.withLock { _pasted } }
    /// Makes every new session fail with this message.
    var failCreate: String? {
        get { lock.withLock { _failCreate } }
        set { lock.withLock { _failCreate = newValue } }
    }
    var created: [(name: String, command: String?)] { lock.withLock { _created } }
    var killed: [String] { lock.withLock { _killed } }

    func listSessions() async throws -> [TmuxSession] { [] }
    func createSession(name: String, path: String, command: String?) async throws {
        if let failure = failCreate { throw TmuxError.createFailed(name: name, message: failure) }
        lock.withLock { _created.append((name, command)) }
    }
    func killSession(name: String) async throws { lock.withLock { _killed.append(name) } }
    func findSessionForWorktree(sessions: [TmuxSession], worktreePath: String, branch: String?) -> TmuxSession? { nil }
    func sendPrompt(to sessionName: String, text: String) async throws { lock.withLock { _pasted.append(text) } }
    func pastePrompt(to sessionName: String, text: String) async throws { lock.withLock { _pasted.append(text) } }
    func pasteText(to sessionName: String, text: String) async throws {}
    func submitPrompt(to sessionName: String) async throws {}
    func capturePane(sessionName: String) async throws -> String { "" }
    func sendBracketedPaste(to sessionName: String) async throws {}
    func isAvailable() async -> Bool { true }
}

/// One master: a board, an engine and its remote control server over a
/// temporary kanban home, with sessions recorded, not run.
@MainActor
private final class TestMaster {
    let home: String
    let identity: MachineIdentity
    let store: BoardStore
    let engine: MasterEngine
    let tmux = RecordingTmux()
    let devices: RemoteDeviceStore
    var server: RemoteControlServer!
    var peerSync: PeerSync!
    /// A token this master issued, for the other one.
    var tokenForPeer = ""

    init(name: String, root: String, alwaysOn: Bool = false, clonesMissingProjects: Bool = true) throws {
        home = "\(root)/\(name)"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        identity = MachineIdentity(name: name, alwaysOn: alwaysOn ? true : nil)
        let coordination = CoordinationStore(basePath: home)
        store = BoardStore(
            effectHandler: EffectHandler(
                coordinationStore: coordination, tmuxAdapter: tmux,
                queuedPromptJournal: QueuedPromptJournal(basePath: home)),
            discovery: ClaudeCodeSessionDiscovery(),
            coordinationStore: coordination
        )
        var platform = MasterPlatform()
        platform.projectsDirectory = "\(home)/Projects"
        platform.claudeProjectsDirectory = "\(home)/claude-projects"
        platform.kanbanHome = home
        platform.clonesMissingProjects = clonesMissingProjects
        // Every assistant is "installed": the sessions are recorded, not run.
        platform.assistantInstalled = { _ in true }
        engine = MasterEngine(
            store: store,
            settingsStore: SettingsStore(basePath: home),
            launcher: LaunchSession(tmux: tmux),
            tmux: RoutingTmuxAdapter(rush: RushCliAdapter(executable: "/nonexistent/rush")),
            registry: CodingAssistantRegistry(),
            platform: platform
        )
        store.dispatch(.localMachineLoaded(identity))
        devices = RemoteDeviceStore(path: "\(home)/devices.json")
        tokenForPeer = try devices.add(name: "peer", scope: .full).token
    }

    func start(peerURL: String, peerToken: String) async throws {
        try await start(peers: [PeerConfig(name: "peer", url: peerURL, token: peerToken)])
    }

    func start(peers: [PeerConfig], control: PeerControl.Options = PeerControl.Options()) async throws {
        let store = self.store
        // A master reads its own links before it pulls its peers.
        await store.loadLocalLinks()
        peerSync = PeerSync(identity: identity, peers: peers, version: "test", controlOptions: control) { action in
            await MainActor.run { store.dispatch(action) }
        }
        engine.peerSync = peerSync
        engine.installForeignCardHandler()
        latePeerServer?.peerSync = peerSync
    }

    /// Serves the peer routes from the sync `start` makes, control
    /// connections included, when `control`; else from no sync at all.
    private(set) var latePeerServer: LatePeerLinksServer?

    func serve(control: Bool = false, vault: VaultService? = nil, scrubber: SecretScrubber? = nil) async throws {
        let peerServer: any PeerLinksServing
        if control {
            let late = LatePeerLinksServer(store: store)
            late.peerSync = peerSync
            latePeerServer = late
            peerServer = late
        } else {
            peerServer = BoardPeerLinksServer(store: store, peerSync: nil)
        }
        server = RemoteControlServer(
            host: MasterRemoteControlHost(engine: engine), devices: devices, port: 0,
            bindAddresses: { [RemoteNetworkAddresses.loopback] },
            options: .init(appVersion: "test", hostName: identity.name),
            peerServer: peerServer,
            vault: vault,
            scrubber: scrubber
        )
        try await server.start()
    }

    var url: String { "http://127.0.0.1:\(server.port)" }
}

/// The peer routes of a test master, served from the sync it gets once
/// both servers are up (each master's peer entry needs the other's port).
private final class LatePeerLinksServer: PeerLinksServing, @unchecked Sendable {
    let store: BoardStore
    private let lock = NSLock()
    private var _peerSync: PeerSync?
    private var listening: (@Sendable () -> (addresses: [String], port: Int)?)?
    private var tunnels: PeerTunnelAcceptor?

    init(store: BoardStore) {
        self.store = store
    }

    var peerSync: PeerSync? {
        get { lock.withLock { _peerSync } }
        set {
            let (provider, acceptor) = lock.withLock { () -> ((@Sendable () -> (addresses: [String], port: Int)?)?, PeerTunnelAcceptor?) in
                _peerSync = newValue
                return (listening, tunnels)
            }
            if let provider { newValue?.control.setListening(provider) }
            if let acceptor { newValue?.control.setTunnels(acceptor) }
        }
    }

    private var inner: BoardPeerLinksServer { BoardPeerLinksServer(store: store, peerSync: peerSync) }

    func linksPage(since: Int?, epoch: String?) async -> LinksPage {
        await inner.linksPage(since: since, epoch: epoch)
    }
    func peerLinksChanged(machineId: String?) async { await inner.peerLinksChanged(machineId: machineId) }
    func peersOverview() async -> PeersOverview { await inner.peersOverview() }
    func servePeerControl(_ socket: PeerControlSocket, device: RemoteDevice) async {
        await inner.servePeerControl(socket, device: device)
    }
    func serverListening(_ provider: @escaping @Sendable () -> (addresses: [String], port: Int)?) {
        lock.withLock { listening = provider }
        peerSync?.control.setListening(provider)
    }
    func servePeerStream(_ socket: PeerStreamSocket, id: Int, device: RemoteDevice) async {
        await inner.servePeerStream(socket, id: id, device: device)
    }
    func serverTunnels(_ acceptor: PeerTunnelAcceptor) {
        lock.withLock { tunnels = acceptor }
        peerSync?.control.setTunnels(acceptor)
    }

    /// Where the server takes tunnelled streams, once it started.
    var tunnelAcceptor: PeerTunnelAcceptor? { lock.withLock { tunnels } }
}

@discardableResult
private func sh(_ args: [String], in dir: String) async throws -> String {
    let result = try await ShellCommand.run("/usr/bin/env", arguments: args, currentDirectory: dir, timeout: 60)
    #expect(result.exitCode == 0, "\(args.joined(separator: " ")): \(result.stderr)")
    return result.stdout
}

private struct FixedDiscovery: SessionDiscovery {
    let sessions: [Session]
    func discoverSessions() async throws -> [Session] { sessions }
    func discoverNewOrModified(since: Date) async throws -> [Session] { sessions }
}

@Suite("Master handover between peers", .serialized)
@MainActor
struct MasterHandoverTests {
    @Test("repository URLs compare across ssh and https forms")
    func repoURLs() {
        #expect(MasterEngine.normalizedRepoURL("git@github.com:ACME/Widgets.git") == "github.com/acme/widgets")
        #expect(MasterEngine.normalizedRepoURL("https://github.com/acme/widgets") == "github.com/acme/widgets")
        #expect(MasterEngine.normalizedRepoURL("ssh://git@github.com/acme/widgets.git/") == "github.com/acme/widgets")
        #expect(MasterEngine.repoName(of: "git@github.com:acme/widgets.git") == "widgets")
        #expect(MasterEngine.repoName(of: "/tmp/origin/widgets.git") == "widgets")
    }

    @Test("a card moves to a peer: session ends, branch and changes follow, the peer adopts and resumes")
    func handover() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("handover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let origin = "\(root)/origin/widgets.git"
        let repoA = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repoA], in: root)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repoA)
        try await sh(["git", "push", "-q", "origin", "HEAD"], in: repoA)
        let worktreeA = "\(repoA)/.claude/worktrees/fix-bug"
        try await sh(["git", "worktree", "add", "-q", "-b", "fix-bug", worktreeA], in: repoA)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "work"], in: worktreeA)
        try "not committed yet\n".write(toFile: "\(worktreeA)/notes.txt", atomically: true, encoding: .utf8)

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        let sessionId = "0f1e2d3c-aaaa-bbbb-cccc-000000000001"
        let transcriptA = mac.engine.transcriptPath(cwd: worktreeA, sessionId: sessionId)
        try FileManager.default.createDirectory(atPath: (transcriptA as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let line = #"{"type":"user","cwd":"\#(worktreeA)","message":{"role":"user","content":"edit \#(worktreeA)/notes.txt"}}"#
        try (line + "\n").write(toFile: transcriptA, atomically: true, encoding: .utf8)
        mac.store.dispatch(.createManualTask(Link(
            id: "card_move", name: "Fix the bug", projectPath: repoA, column: .waiting,
            sessionLink: SessionLink(sessionId: sessionId, sessionPath: transcriptA),
            tmuxLink: TmuxLink(sessionName: "claude-0f1e2d3c"),
            worktreeLink: WorktreeLink(path: worktreeA, branch: "fix-bug")
        )))

        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_move"]?.ownerMachine == mac.identity.id)
        #expect(mac.engine.isPeerOnline(box.identity.id))

        try await mac.engine.moveCard("card_move", to: "box")
        #expect(mac.tmux.killed.contains("claude-0f1e2d3c") || mac.store.state.links["card_move"]?.tmuxLink != nil)
        #expect(mac.store.state.links["card_move"]?.ownerMachine == box.identity.id)
        #expect(mac.store.state.links["card_move"]?.migrating == true)
        let pushed = try await sh(["git", "branch", "--list", "fix-bug"], in: origin)
        #expect(pushed.contains("fix-bug"))

        await box.peerSync.pullAll()
        let released = try #require(box.store.state.links["card_move"])
        #expect(released.ownerMachine == box.identity.id)
        #expect(released.migrating == true)

        try await box.engine.adopt(cardId: "card_move")
        let adopted = try #require(box.store.state.links["card_move"])
        let repoB = "\(box.home)/Projects/widgets"
        let worktreeB = "\(repoB)/.claude/worktrees/fix-bug"
        #expect(adopted.migrating == nil)
        #expect(adopted.projectPath == repoB)
        #expect(adopted.worktreeLink?.path == worktreeB)
        #expect(FileManager.default.fileExists(atPath: "\(worktreeB)/notes.txt"))
        let log = try await sh(["git", "log", "--format=%s", "-1"], in: worktreeB)
        #expect(log.contains("work"))
        // Serving the uncommitted changes left the Mac's index alone.
        let statusA = try await sh(["git", "status", "--porcelain"], in: worktreeA)
        #expect(statusA.contains("?? notes.txt"))
        let transcriptB = try #require(adopted.sessionLink?.sessionPath)
        #expect(transcriptB == box.engine.transcriptPath(cwd: worktreeB, sessionId: sessionId))
        let copied = try String(contentsOfFile: transcriptB, encoding: .utf8)
        #expect(copied.contains(worktreeB))
        #expect(!copied.contains(worktreeA))

        // The resume runs on the box.
        for _ in 0..<50 where box.tmux.created.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(box.tmux.created.first?.command?.contains("--resume \(sessionId)") == true)

        // The Mac sees the box as the owner once it pulls.
        await mac.peerSync.pullAll()
        #expect(mac.store.state.links["card_move"]?.ownerMachine == box.identity.id)
        #expect(mac.store.state.links["card_move"]?.migrating == nil)
        #expect(mac.engine.isForeign("card_move"))
    }

    @Test("a worktree of a card another master owns is removed by that master, not here")
    func foreignWorktreeRemoval() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("wt-remove-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = "\(root)/box/widgets"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try await sh(["git", "init", "-q"], in: repo)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repo)
        let onlyWorktree = "\(repo)/.claude/worktrees/only-worktree"
        let withSession = "\(repo)/.claude/worktrees/with-session"
        try await sh(["git", "worktree", "add", "-q", "-b", "only-worktree", onlyWorktree], in: repo)
        try await sh(["git", "worktree", "add", "-q", "-b", "with-session", withSession], in: repo)

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        box.store.dispatch(.createManualTask(Link(
            id: "card_wt", name: "Only a worktree", projectPath: repo, column: .done,
            worktreeLink: WorktreeLink(path: onlyWorktree, branch: "only-worktree"))))
        box.store.dispatch(.createManualTask(Link(
            id: "card_wt_session", name: "With a session", projectPath: repo, column: .done,
            sessionLink: SessionLink(sessionId: "sid-wt"),
            worktreeLink: WorktreeLink(path: withSession, branch: "with-session"))))
        await mac.peerSync.pullAll()
        #expect(mac.store.state.worktreePlacement("card_wt") == .ownerMaster(machineId: box.identity.id))

        let first = try await mac.engine.removeCardWorktree(cardId: "card_wt")
        #expect(first == RemoteWorktreeRemoval(machine: "box", cardDeleted: true))
        #expect(!FileManager.default.fileExists(atPath: onlyWorktree))
        #expect(box.store.state.links["card_wt"] == nil)

        let second = try await mac.engine.removeCardWorktree(cardId: "card_wt_session")
        #expect(second.cardDeleted == false)
        #expect(!FileManager.default.fileExists(atPath: withSession))
        #expect(box.store.state.links["card_wt_session"]?.worktreeLink == nil)

        // A failure names the machine it ran on.
        box.store.dispatch(.createManualTask(Link(
            id: "card_gone", name: "Gone", projectPath: repo, column: .done,
            worktreeLink: WorktreeLink(path: "\(repo)/.claude/worktrees/never-made", branch: "never-made"))))
        await mac.peerSync.pullAll()
        do {
            try await mac.engine.removeCardWorktree(cardId: "card_gone")
            Issue.record("removing a missing worktree should fail")
        } catch let error as WorktreeRemovalError {
            #expect(error.message.hasPrefix("Worktree cleanup on box failed:"))
            #expect(error.message.contains("not a working tree"))
        }

        // Removing files takes a full token.
        let agent = RemoteClient(baseURL: URL(string: box.url)!, token: try box.devices.add(name: "agent", scope: .agent).token)
        await #expect(throws: RemoteClientError.self) { try await agent.removeWorktree(cardId: "card_gone") }
    }

    @Test("archiving on the Mac a card the box runs ends its sessions on the box")
    func foreignArchiveEndsSessions() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("archive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        box.store.dispatch(.createManualTask(Link(
            id: "card_live", name: "Running on the box", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-live"), tmuxLink: TmuxLink(sessionName: "rush-0badcafe"))))
        await mac.peerSync.pullAll()
        mac.store.dispatch(.archiveCard(cardId: "card_live"))
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_live"]?.manuallyArchived == true)
        for _ in 0..<40 where !box.tmux.killed.contains("rush-0badcafe") { try await Task.sleep(for: .milliseconds(50)) }
        #expect(box.tmux.killed.contains("rush-0badcafe"))
    }

    @Test("reconcile leaves a card released to this master alone until it is adopted")
    func migratingIsFrozen() async throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("frozen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let coordination = CoordinationStore(basePath: dir)
        let store = BoardStore(
            effectHandler: EffectHandler(coordinationStore: coordination, tmuxAdapter: RecordingTmux(),
                                         queuedPromptJournal: QueuedPromptJournal(basePath: dir)),
            discovery: FixedDiscovery(sessions: [Session(id: "sid-1", projectPath: "/box/repo", jsonlPath: "/box/stale.jsonl")]),
            coordinationStore: coordination
        )
        store.dispatch(.localMachineLoaded(MachineIdentity(id: "machine_box", name: "box")))
        await store.loadLocalLinks()
        var link = Link(id: "card_x", name: "Moving", projectPath: "/mac/repo", column: .waiting,
                        sessionLink: SessionLink(sessionId: "sid-1", sessionPath: "/mac/live.jsonl"))
        link.ownerMachine = "machine_mac"
        link.ownerRev = SyncStamp(counter: 5, machine: "machine_mac")
        store.dispatch(.peerLinksMerged(peer: "machine_mac", links: [link]))
        var release = link
        release.ownerMachine = "machine_box"
        release.migrating = true
        release.ownerRev = SyncStamp(counter: 6, machine: "machine_mac")
        store.dispatch(.peerLinksMerged(peer: "machine_mac", links: [release]))
        #expect(store.state.links["card_x"]?.migrating == true)
        await store.reconcile()
        #expect(store.state.links["card_x"]?.sessionLink?.sessionPath == "/mac/live.jsonl")
        #expect(store.state.links["card_x"]?.ownerRev == SyncStamp(counter: 6, machine: "machine_mac"))
    }

    @Test("a prompt on a card another master owns goes to that master")
    func foreignPrompt() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("foreign-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        box.store.dispatch(.createManualTask(Link(
            id: "card_box", name: "On the box", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-box"), tmuxLink: TmuxLink(sessionName: "box-session")
        )))
        box.store.dispatch(.tmuxLivenessScanned(live: ["box-session"]))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()
        #expect(mac.engine.isForeign("card_box"))
        #expect(mac.store.state.cards.first { $0.id == "card_box" }?.owner?.name == "box")

        mac.store.dispatch(.addQueuedPrompt(cardId: "card_box", prompt: QueuedPrompt(body: "from the mac"), placement: .back))
        // Nothing queued on the Mac's copy; the box got it and sent it.
        #expect(mac.store.state.links["card_box"]?.queuedPrompts == nil)
        for _ in 0..<60 where box.tmux.created.isEmpty && box.store.state.links["card_box"]?.queuedPrompts == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let boxLink = try #require(box.store.state.links["card_box"])
        // An idle live card sends at once: the prompt went through the box's queue.
        #expect(boxLink.queuedPrompts == nil || boxLink.queuedPrompts?.first?.body == "from the mac")
    }

    @Test("a prompt of seventeen screenshots on a card another master owns reaches that master, journalled here first")
    func foreignPromptManyImages() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("foreign-images-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        box.store.dispatch(.createManualTask(Link(
            id: "card_box", name: "On the box", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-box"), tmuxLink: TmuxLink(sessionName: "box-session")
        )))
        box.store.dispatch(.tmuxLivenessScanned(live: ["box-session"]))
        await mac.peerSync.pullAll()
        #expect(mac.engine.isForeign("card_box"))

        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        let paths = try (1...17).map { n -> String in
            let path = "\(root)/pasted-\(n).png"
            try png.write(to: URL(fileURLWithPath: path))
            return path
        }
        let body = (1...17).map { "\($0). [Image #\($0)] look" }.joined(separator: "\n")
        let prompt = QueuedPrompt(body: body, imagePaths: paths, humanWrittenAt: .now)
        mac.store.dispatch(.addQueuedPrompt(cardId: "card_box", prompt: prompt, placement: .back))

        let boxJournal = QueuedPromptJournal(basePath: box.home)
        var arrived: QueuedPromptJournalEntry?
        for _ in 0..<100 where arrived == nil {
            arrived = await boxJournal.entries(forCard: "card_box").first { $0.body == body }
            if arrived == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(arrived?.imagePaths?.count == 17)
        let sent = await QueuedPromptJournal(basePath: mac.home).entries(forCard: "card_box")
        #expect(sent.contains { $0.promptId == prompt.id && $0.reason == .sent && $0.imagePaths == paths })
        #expect(mac.store.state.failedPrompts["card_box"] == nil)
    }

    @Test("a prompt the owning master refuses comes back to the chat as failed, text and images kept")
    func foreignPromptRefused() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("foreign-refused-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        // No live session on the box: it refuses the prompt.
        box.store.dispatch(.createManualTask(Link(
            id: "card_box", name: "On the box", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-box")
        )))
        await mac.peerSync.pullAll()
        #expect(mac.engine.isForeign("card_box"))

        let image = "\(root)/pasted.png"
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: URL(fileURLWithPath: image))
        let prompt = QueuedPrompt(body: "this one: [Image #1]", imagePaths: [image], humanWrittenAt: .now)
        mac.store.dispatch(.addQueuedPrompt(cardId: "card_box", prompt: prompt, placement: .back))

        for _ in 0..<100 where mac.store.state.failedPrompts["card_box"] == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let failed = try #require(mac.store.state.failedPrompts["card_box"]?.first)
        #expect(failed.prompt.body == "this one: [Image #1]")
        #expect(failed.prompt.imagePaths == [image])
        #expect(!failed.message.isEmpty)

        var reasons: [QueuedPromptJournalReason] = []
        for _ in 0..<40 where !reasons.contains(.failed) {
            reasons = await QueuedPromptJournal(basePath: mac.home).entries(forCard: "card_box")
                .filter { $0.promptId == prompt.id }.map(\.reason)
            if !reasons.contains(.failed) { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(reasons == [.sent, .failed])

        mac.store.dispatch(.dismissFailedPrompt(cardId: "card_box", promptId: prompt.id))
        #expect(mac.store.state.failedPrompts["card_box"] == nil)
    }

    @Test("an image pasted into the terminal of a card another master owns is stored on that master")
    func pastedImageGoesToTheOwner() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("pasted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        // The Mac holds a peer-scope token of the box, as a paired master does.
        try await mac.start(peerURL: box.url, peerToken: try box.devices.add(name: "mac", scope: .peer).token)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        box.store.dispatch(.createManualTask(Link(
            id: "card_box", name: "On the box", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-box"), tmuxLink: TmuxLink(sessionName: "box-session")
        )))
        mac.store.dispatch(.createManualTask(Link(id: "card_mac", name: "On the Mac", projectPath: "/tmp/acme", column: .waiting)))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()
        #expect(mac.engine.isForeign("card_box"))

        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data((0..<4096).map { UInt8($0 % 251) })
        let path = try await mac.engine.uploadPastedImage(cardId: "card_box", data: png)
        #expect(path.hasPrefix(PastedImages.directory(kanbanHome: box.home) + "/"))
        #expect(path.hasSuffix(".png"))
        #expect(FileManager.default.contents(atPath: path) == png)

        // A device of the Mac asking for the box's card is passed on to the box.
        let phone = RemoteClient(baseURL: URL(string: mac.url)!, token: try mac.devices.add(name: "phone", scope: .full).token)
        let forwarded = try await phone.uploadPastedImage(cardId: "card_box", data: png).path
        #expect(forwarded.hasPrefix(PastedImages.directory(kanbanHome: box.home) + "/"))
        #expect(forwarded != path)
        // Its own card is stored on the Mac.
        let own = try await phone.uploadPastedImage(cardId: "card_mac", data: png).path
        #expect(own.hasPrefix(PastedImages.directory(kanbanHome: mac.home) + "/"))

        // The Mac's own card has no owner to upload to; a body that is no image is refused by the owner.
        await #expect(throws: MasterPeerError.self) { try await mac.engine.uploadPastedImage(cardId: "card_mac", data: png) }
        await #expect(throws: RemoteClientError.self) {
            try await mac.engine.uploadPastedImage(cardId: "card_box", data: Data("not an image".utf8))
        }
    }

    @Test("a file attached on the Mac to a card another master owns is uploaded in chunks to that master")
    func promptFileGoesToTheOwner() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: try box.devices.add(name: "mac", scope: .peer).token)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        box.store.dispatch(.createManualTask(Link(
            id: "card_box", name: "On the box", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-box"), tmuxLink: TmuxLink(sessionName: "box-session")
        )))
        mac.store.dispatch(.createManualTask(Link(id: "card_mac", name: "On the Mac", projectPath: "/tmp/acme", column: .waiting)))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        // Over one chunk, so the upload takes several requests.
        let bytes = Data((0..<(PromptFiles.chunkBytes + 12345)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let local = (root as NSString).appendingPathComponent("demo video.mp4")
        try bytes.write(to: URL(fileURLWithPath: local))

        let progress = ProgressLog()
        let path = try await mac.engine.attachPromptFile(cardId: "card_box", fileURL: URL(fileURLWithPath: local)) { sent, total in
            progress.add(sent, total)
        }
        #expect(path.hasPrefix(PromptFileStore.directory(kanbanHome: box.home) + "/"))
        #expect(path.hasSuffix("/demo video.mp4"))
        #expect(FileManager.default.contents(atPath: path) == bytes)
        #expect(!FileManager.default.fileExists(atPath: path + ".part"))
        #expect(progress.last == [Int64(bytes.count), Int64(bytes.count)])
        #expect(progress.count >= 3)

        // A device of the Mac uploading for the box's card is passed on to the box.
        let phone = RemoteClient(baseURL: URL(string: mac.url)!, token: try mac.devices.add(name: "phone", scope: .full).token)
        let forwarded = try await phone.uploadPromptFile(cardId: "card_box", fileURL: URL(fileURLWithPath: local))
        #expect(forwarded.hasPrefix(PromptFileStore.directory(kanbanHome: box.home) + "/"))
        #expect(forwarded != path)
        // The Mac's own card keeps the file on the Mac.
        let own = try await phone.uploadPromptFile(cardId: "card_mac", fileURL: URL(fileURLWithPath: local))
        #expect(own.hasPrefix(PromptFileStore.directory(kanbanHome: mac.home) + "/"))
        #expect(FileManager.default.contents(atPath: own) == bytes)
        // A local card gets a copy in the Mac's store.
        let copied = try await mac.engine.attachPromptFile(cardId: "card_mac", fileURL: URL(fileURLWithPath: local))
        #expect(copied.hasPrefix(PromptFileStore.directory(kanbanHome: mac.home) + "/") && copied.hasSuffix("/demo video.mp4"))

        // A chunk out of order is refused with where the upload stands.
        let chunk = RemotePromptFileChunk(upload: "u-gap", name: "a.bin", size: 10, offset: 4, data: Data([1, 2]))
        await #expect(throws: RemoteClientError.self) { try await phone.uploadPromptFileChunk(cardId: "card_mac", chunk) }
    }

    @Test("renames, moves and archives from either master converge on both")
    func sharedEditsConverge() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("converge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        box.store.dispatch(.createManualTask(Link(id: "card_c", name: "Start", projectPath: "/tmp/acme", column: .waiting)))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        let macClient = RemoteClient(baseURL: URL(string: mac.url)!, token: try mac.devices.add(name: "phone", scope: .full).token)
        let boxClient = RemoteClient(baseURL: URL(string: box.url)!, token: try box.devices.add(name: "phone", scope: .full).token)
        // One after the other: both edits stay.
        _ = try await macClient.updateCard(cardId: "card_c", RemoteCardUpdate(name: "Renamed on the Mac"))
        await box.peerSync.pullAll()
        _ = try await boxClient.updateCard(cardId: "card_c", RemoteCardUpdate(column: .inReview))
        await mac.peerSync.pullAll()
        for master in [mac, box] {
            #expect(master.store.state.links["card_c"]?.name == "Renamed on the Mac")
            #expect(master.store.state.links["card_c"]?.column == .inReview)
        }
        // At the same time: both masters end on the same card.
        _ = try await macClient.updateCard(cardId: "card_c", RemoteCardUpdate(name: "Mac wins?"))
        _ = try await boxClient.updateCard(cardId: "card_c", RemoteCardUpdate(name: "Box wins?"))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()
        #expect(mac.store.state.links["card_c"]?.name == box.store.state.links["card_c"]?.name)
        _ = try await macClient.updateCard(cardId: "card_c", RemoteCardUpdate(archived: true))
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_c"]?.manuallyArchived == true)
        #expect(box.store.state.links["card_c"]?.ownerMachine == nil)
    }

    @Test("pin, archive, unarchive and delete from the phone apply on either master and converge on both")
    func cardActionsConverge() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("card-actions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        box.store.dispatch(.createManualTask(Link(id: "card_p", name: "Throwaway", projectPath: "/tmp/acme", column: .waiting)))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        let macClient = RemoteClient(baseURL: URL(string: mac.url)!, token: try mac.devices.add(name: "phone", scope: .full).token)
        let boxClient = RemoteClient(baseURL: URL(string: box.url)!, token: try box.devices.add(name: "phone", scope: .full).token)
        #expect(try await macClient.health().supports(RemoteAPI.Feature.cardActions))

        // Pinned on the Mac, the box's own card shows pinned on both.
        let pinned = try await macClient.updateCard(cardId: "card_p", RemoteCardUpdate(pinned: true))
        #expect(pinned.pinned)
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_p"]?.isPinned == true)
        #expect(try await boxClient.card(id: "card_p").pinned)

        // A card on the board is not deleted: archive first, as on the Mac.
        await #expect(throws: RemoteClientError.self) { try await boxClient.deleteCard(cardId: "card_p") }
        #expect(box.store.state.links["card_p"] != nil)

        let archived = try await boxClient.updateCard(cardId: "card_p", RemoteCardUpdate(archived: true))
        #expect(archived.archived && !archived.pinned && archived.column == .allSessions)
        await mac.peerSync.pullAll()
        #expect(mac.store.state.links["card_p"]?.manuallyArchived == true)

        let back = try await macClient.updateCard(cardId: "card_p", RemoteCardUpdate(archived: false))
        #expect(!back.archived && back.column == .backlog)
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_p"]?.manuallyArchived == false)

        _ = try await macClient.updateCard(cardId: "card_p", RemoteCardUpdate(archived: true))
        await box.peerSync.pullAll()
        try await boxClient.deleteCard(cardId: "card_p")
        #expect(box.store.state.links["card_p"] == nil)
        await mac.peerSync.pullAll()
        #expect(mac.store.state.links["card_p"] == nil)
        await #expect(throws: RemoteClientError.self) { _ = try await macClient.card(id: "card_p") }
    }

    @Test("PRs unlinked through the API leave the card and stay dismissed")
    func unlinkPRsThroughTheAPI() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("unlink-prs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let box = try TestMaster(name: "box", root: root)
        try await box.serve()
        defer { box.server.stop() }
        var link = Link(id: "card_u", name: "Demo", projectPath: "/tmp/acme", column: .waiting)
        link.prLinks = [PRLink(number: 1), PRLink(number: 2), PRLink(number: 3)]
        box.store.dispatch(.createManualTask(link))
        let client = RemoteClient(baseURL: URL(string: box.url)!, token: try box.devices.add(name: "phone", scope: .full).token)

        let updated = try await client.updateCard(cardId: "card_u", RemoteCardUpdate(unlinkPRs: [2, 3]))

        #expect(updated.prs.map(\.number) == [1])
        #expect(box.store.state.links["card_u"]?.manualOverrides.dismissedPRs == [2, 3])
    }

    @Test("a card that ran over ssh on the peer's machine continues there in the same folder, with its transcript")
    func sshCardMovesToTheMasterOnItsMachine() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("ssh-handover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let origin = "\(root)/origin/widgets.git"
        let repoA = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repoA], in: root)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repoA)
        try await sh(["git", "push", "-q", "origin", "HEAD"], in: repoA)

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        // The box's own checkout, where the ssh session ran: a worktree with
        // work nobody committed, and the transcript the session wrote.
        let repoB = "\(box.home)/Projects/widgets"
        try FileManager.default.createDirectory(atPath: "\(box.home)/Projects", withIntermediateDirectories: true)
        try await sh(["git", "clone", "-q", origin, repoB], in: root)
        let worktreeB = "\(repoB)/.claude/worktrees/fix-bug"
        try await sh(["git", "worktree", "add", "-q", "-b", "fix-bug", worktreeB], in: repoB)
        try "written over ssh\n".write(toFile: "\(worktreeB)/notes.txt", atomically: true, encoding: .utf8)
        let sessionId = "0f1e2d3c-aaaa-bbbb-cccc-000000000002"
        let transcriptB = box.engine.transcriptPath(cwd: worktreeB, sessionId: sessionId)
        try FileManager.default.createDirectory(atPath: (transcriptB as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let first = #"{"type":"user","cwd":"\#(worktreeB)","message":{"role":"user","content":"first"}}"#
        let second = #"{"type":"user","cwd":"\#(worktreeB)","message":{"role":"user","content":"second"}}"#
        try (first + "\n" + second + "\n").write(toFile: transcriptB, atomically: true, encoding: .utf8)

        // The Mac's mirror of that conversation, and the card it drives there.
        let worktreeA = "\(repoA)/.claude/worktrees/fix-bug"
        let transcriptA = mac.engine.transcriptPath(cwd: worktreeA, sessionId: sessionId)
        try FileManager.default.createDirectory(atPath: (transcriptA as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try (first.replacingOccurrences(of: worktreeB, with: worktreeA) + "\n").write(toFile: transcriptA, atomically: true, encoding: .utf8)
        mac.store.dispatch(.settingsLoaded(projects: [], excludedPaths: [], remote: nil, remoteMode: .ssh, boxd: BoxdSettings(
            sshMachines: [SshMachine(name: "platform", target: "root@127.0.0.1")])))
        mac.store.dispatch(.createManualTask(Link(
            id: "card_ssh", name: "Fix the bug", projectPath: repoA, column: .waiting,
            sessionLink: SessionLink(sessionId: sessionId, sessionPath: transcriptA),
            worktreeLink: WorktreeLink(path: worktreeA, branch: "fix-bug"),
            isRemote: true,
            remote: RemoteLink(machineName: "platform", remoteProjectPath: repoB, remoteCwd: worktreeB)
        )))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()
        #expect(mac.store.state.peerMachine(named: "platform")?.id == box.identity.id)

        // Its next resume on that machine hands it to the box's master.
        #expect(mac.engine.resume(cardId: "card_ssh", runRemotely: true, commandOverride: nil))
        for _ in 0..<100 where mac.store.state.links["card_ssh"]?.ownerMachine != box.identity.id {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(mac.store.state.links["card_ssh"]?.ownerMachine == box.identity.id)
        #expect(mac.tmux.created.isEmpty)

        await box.peerSync.pullAll()
        try await box.engine.adopt(cardId: "card_ssh")
        let adopted = try #require(box.store.state.links["card_ssh"])
        #expect(adopted.worktreeLink?.path == worktreeB)
        #expect(adopted.sessionLink?.sessionPath == transcriptB)
        // Nothing was stashed or replaced.
        #expect((try? String(contentsOfFile: "\(worktreeB)/notes.txt", encoding: .utf8)) == "written over ssh\n")
        #expect(BoxdLaunchPlanner.lineCount(ofFileAt: transcriptB) == 2)
        for _ in 0..<50 where box.tmux.created.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(box.tmux.created.first?.command?.contains("--resume \(sessionId)") == true)
    }

    @Test("a first launch on a peer releases the card, opens it here, and the peer starts it")
    func launchOnPeer() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let origin = "\(root)/origin/widgets.git"
        let repoA = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repoA], in: root)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repoA)
        try await sh(["git", "push", "-q", "origin", "HEAD"], in: repoA)

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        mac.store.dispatch(.createManualTask(Link(id: "card_new", name: "New work", projectPath: repoA, column: .backlog, promptBody: "do it")))
        mac.engine.launch(cardId: "card_new", prompt: "do it now", projectPath: repoA, worktreeName: nil,
                          runRemotely: true, machineChoice: .existing("box"))
        // Released once box said yes to the offer.
        #expect(await eventually { mac.store.state.links["card_new"]?.ownerMachine == box.identity.id })
        #expect(mac.store.state.links["card_new"]?.isLaunching != true)
        #expect(mac.tmux.created.isEmpty)
        #expect(mac.store.state.selectedCardId == "card_new")

        await box.peerSync.pullAll()
        try await box.engine.adopt(cardId: "card_new")
        #expect(box.store.state.links["card_new"]?.projectPath == "\(box.home)/Projects/widgets")
        for _ in 0..<50 where box.tmux.created.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(box.tmux.created.count == 1)
    }

    @Test("a first launch on a peer hands the prompt's images to the peer")
    func launchOnPeerWithImages() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-launch-img-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let origin = "\(root)/origin/widgets.git"
        let repoA = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repoA], in: root)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repoA)
        try await sh(["git", "push", "-q", "origin", "HEAD"], in: repoA)
        // As big as a Retina screenshot.
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data((0..<3_000_000).map { UInt8($0 % 251) })
        let imagePath = "\(root)/shot.png"
        try png.write(to: URL(fileURLWithPath: imagePath))

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        mac.store.dispatch(.createManualTask(Link(id: "card_img", name: "Fix it", projectPath: repoA, column: .backlog,
                                                  promptBody: "[Image #1] fix this", promptImagePaths: [imagePath])))
        mac.engine.launch(cardId: "card_img", prompt: "[Image #1] fix this", projectPath: repoA, worktreeName: nil,
                          runRemotely: true, machineChoice: .existing("box"))
        let info = try await mac.engine.handoverInfo(cardId: "card_img")
        #expect(info.launchPrompt == "[Image #1] fix this")
        #expect(info.launchImages?.count == 1)
        #expect(info.launchImages?.first?.bytes == png)
        #expect(info.launchImages?.first?.mediaType == "image/png")

        // The New Task dialog passes its images to the launch; the card keeps none.
        mac.store.dispatch(.createManualTask(Link(id: "card_dialog", name: "Look", projectPath: repoA, column: .backlog,
                                                  promptBody: "why? [Image #1]")))
        mac.engine.launch(cardId: "card_dialog", prompt: "why? [Image #1]", projectPath: repoA, worktreeName: nil,
                          runRemotely: true, images: [ImageAttachment(data: png)], machineChoice: .existing("box"))
        let dialogInfo = try await mac.engine.handoverInfo(cardId: "card_dialog")
        #expect(dialogInfo.launchImages?.first?.bytes == png)
        let overHTTP = try #require(await box.engine.peerClient(machineId: mac.identity.id))
        let fetched = try await overHTTP.handover(cardId: "card_dialog")
        #expect(fetched.launchImages?.first?.bytes == png)
    }

    @Test("a card of a project with no remote says whether the project has commits to bring")
    func unpublishedProjectTellsItsCommits() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = "\(root)/mac/twin"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try await sh(["git", "init", "-q"], in: repo)
        let mac = try TestMaster(name: "mac", root: root)
        mac.store.dispatch(.createManualTask(Link(id: "card_new", name: "New work", projectPath: repo, column: .backlog, promptBody: "do it")))

        var info = try await mac.engine.handoverInfo(cardId: "card_new")
        #expect(info.repoUrl == nil)
        #expect(info.repoHasCommits == false)

        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repo)
        info = try await mac.engine.handoverInfo(cardId: "card_new")
        #expect(info.repoHasCommits == true)
    }

    @Test("a new project with no remote and no commits starts on the adopting master as a new repository")
    func unpublishedEmptyProjectStartsFresh() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let box = try TestMaster(name: "box", root: root)

        let here = try await box.engine.localRepository(repoUrl: nil, fallback: "/nowhere/Projects/twin", hasCommits: false)
        #expect(here == "\(box.home)/Projects/twin")
        #expect(FileManager.default.fileExists(atPath: "\(here)/.git"))
        // The next card of the project finds the folder made for the first.
        #expect(try await box.engine.localRepository(repoUrl: nil, fallback: "/nowhere/Projects/twin", hasCommits: true) == here)
    }

    @Test("a project with commits and no remote is refused by the adopting master, naming the reason")
    func unpublishedCommitsAreRefused() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let box = try TestMaster(name: "box", root: root)

        do {
            _ = try await box.engine.localRepository(repoUrl: nil, fallback: "/nowhere/Projects/twin", hasCommits: true)
            Issue.record("the project was taken")
        } catch {
            #expect(error.localizedDescription.contains("has no git remote"))
        }
        #expect(!FileManager.default.fileExists(atPath: "\(box.home)/Projects/twin"))
    }

    @Test("a card the peer took but cannot adopt comes back to the master that launched it, with the reason")
    func refusedLaunchComesBack() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let origin = "\(root)/origin/widgets.git"
        let repoA = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repoA], in: root)

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        mac.store.dispatch(.createManualTask(Link(id: "card_new", name: "New work", projectPath: repoA, column: .backlog, promptBody: "do it")))
        mac.engine.launch(cardId: "card_new", prompt: "do it now", projectPath: repoA, worktreeName: nil,
                          runRemotely: true, machineChoice: .existing("box"))
        // box may clone the project, so it takes the offer.
        #expect(await eventually { mac.store.state.links["card_new"]?.ownerMachine == box.identity.id })
        #expect(mac.store.state.links["card_new"]?.column == .inProgress)
        // The origin is gone before box clones it: only the adoption finds that.
        try FileManager.default.removeItem(atPath: "\(root)/origin")
        await box.peerSync.pullAll()

        #expect(await box.engine.adoptOrHandBack(cardId: "card_new"))
        #expect(box.store.state.links["card_new"]?.ownerMachine == mac.identity.id)
        #expect(box.tmux.created.isEmpty)

        await mac.peerSync.pullAll()
        #expect(mac.store.state.links["card_new"]?.migrating == true)
        #expect(await mac.engine.adoptOrHandBack(cardId: "card_new"))
        let back = mac.store.state.links["card_new"]
        #expect(back?.ownerMachine == mac.identity.id)
        #expect(back?.migrating == nil)
        #expect(back?.column == .backlog)
        #expect(back?.projectPath == repoA)
        guard case .failed(let line) = mac.store.state.cardStarts["card_new"] else {
            Issue.record("the card does not say why it came back")
            return
        }
        #expect(line.contains("box could not take it"))
        #expect(line.contains("git clone"))
        #expect(mac.tmux.created.isEmpty)

        // The peer no longer queues the card.
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_new"]?.migrating == nil)
        #expect(box.store.state.links["card_new"]?.ownerMachine == mac.identity.id)
    }

    @Test("a card whose transcript is gone does not move, and one released that way comes back with the reason")
    func goneTranscriptDoesNotMove() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("gone-transcript-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let origin = "\(root)/origin/widgets.git"
        let repoA = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repoA], in: root)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repoA)
        try await sh(["git", "push", "-q", "origin", "HEAD"], in: repoA)

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        // A card from months ago: Claude Code cleaned up its transcript.
        let sessionId = "0f1e2d3c-aaaa-bbbb-cccc-000000000009"
        let gone = mac.engine.transcriptPath(cwd: "\(repoA)/.claude/worktrees/old-work", sessionId: sessionId)
        mac.store.dispatch(.createManualTask(Link(
            id: "card_old", name: "Old work", projectPath: repoA, column: .backlog,
            sessionLink: SessionLink(sessionId: sessionId, sessionPath: gone)
        )))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        await #expect(throws: MasterPeerError.self) { try await mac.engine.moveCard("card_old", to: "box") }
        #expect(mac.store.state.links["card_old"].map { mac.store.state.isOwnedLocally($0) } == true)
        #expect(mac.store.state.links["card_old"]?.migrating == nil)

        // Released before this check existed: the box sends it back instead of waiting for it.
        mac.store.dispatch(.releaseCardOwnership(cardId: "card_old", to: box.identity.id))
        await box.peerSync.pullAll()
        #expect(await box.engine.adoptOrHandBack(cardId: "card_old"))
        #expect(box.store.state.links["card_old"]?.ownerMachine == mac.identity.id)

        await mac.peerSync.pullAll()
        #expect(await mac.engine.adoptOrHandBack(cardId: "card_old"))
        let back = mac.store.state.links["card_old"]
        #expect(back?.ownerMachine == mac.identity.id)
        #expect(back?.migrating == nil)
        guard case .failed(let line) = mac.store.state.cardStarts["card_old"] else {
            Issue.record("the card does not say why it came back")
            return
        }
        #expect(line.contains("no longer has this card's conversation"))
        #expect(box.tmux.created.isEmpty)
    }

    @Test("an adoption that may work on a later try leaves the card where it is")
    func transientFailureKeepsTheCard() {
        #expect(MasterPeerError.noProject("x").refusesAdoption)
        #expect(MasterPeerError.failed("x").refusesAdoption)
        #expect(!MasterPeerError.notReady("x").refusesAdoption)
        #expect(!MasterPeerError.peerOffline("x").refusesAdoption)
        #expect(!MasterPeerError.unknownPeer("x").refusesAdoption)
    }

    @Test("a fork asked from the phone on a card the peer owns is made on the peer, from the project root")
    func forkOnTheOwner() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-fork-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        let project = "\(box.home)/Projects/widgets"
        let worktree = "\(project)/.claude/worktrees/calm-river"
        let dir = "\(box.home)/claude-projects/\(SessionFileMover.encodeProjectPath(worktree))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let transcript = "\(dir)/s-1.jsonl"
        let line = #"{"type":"user","sessionId":"s-1","cwd":"\#(worktree)","message":{"role":"user","content":"hi"}}"#
        try (line + "\n").write(toFile: transcript, atomically: true, encoding: .utf8)
        box.store.dispatch(.createManualTask(Link(
            id: "card_src", name: "Source", projectPath: worktree, column: .waiting,
            sessionLink: SessionLink(sessionId: "s-1", sessionPath: transcript),
            worktreeLink: WorktreeLink(path: worktree, branch: "calm-river"))))
        await mac.peerSync.pullAll()
        #expect(mac.store.state.links["card_src"]?.ownerMachine == box.identity.id)

        let phone = RemoteClient(baseURL: URL(string: mac.url)!, token: mac.tokenForPeer)
        let fork = try await phone.fork(cardId: "card_src", keepWorktree: false)
        let made = try #require(box.store.state.links[fork.id])
        #expect(made.name == "Source (fork)")
        #expect(made.column == .waiting)
        #expect(made.projectPath == project)
        #expect(made.worktreeLink == nil)
        let path = try #require(made.sessionLink?.sessionPath)
        #expect(path.hasPrefix("\(box.home)/claude-projects/\(SessionFileMover.encodeProjectPath(project))/"))
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(mac.store.state.links[fork.id]?.ownerMachine == nil || mac.store.state.links[fork.id]?.ownerMachine == box.identity.id)

        let kept = try await phone.fork(cardId: "card_src", keepWorktree: true)
        #expect(box.store.state.links[kept.id]?.worktreeLink?.path == worktree)
    }

    @Test("a task for a peer in a project only the peer knows is created and run there")
    func taskForwardedToPeer() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("peer-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "studio", root: root)
        let box = try TestMaster(name: "box", root: root, alwaysOn: true)
        let project = "\(mac.home)/Projects/app"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        mac.store.dispatch(.settingsLoaded(projects: [Project(path: project)], excludedPaths: [], remote: nil,
                                           remoteMode: .ssh, boxd: nil))
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        let host = MasterRemoteControlHost(engine: box.engine)
        #expect(await host.machines().map(\.name) == ["box", "studio"])
        let card = try await host.createTask(RemoteTaskRequest(project: "app", prompt: "do it", machine: "STUDIO"))
        #expect(card.machineId == mac.identity.id)
        #expect(mac.store.state.links[card.id]?.projectPath == project)
        #expect(box.store.state.links[card.id] == nil)
        for _ in 0..<50 where mac.tmux.created.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(mac.tmux.created.count == 1)
        #expect(box.tmux.created.isEmpty)
    }
}

// MARK: - Roles across masters

@Suite("Masters share the work only one of them does", .serialized)
@MainActor
struct MasterRolesTests {
    private func peer(_ id: String, online: Bool, alwaysOn: Bool = false) -> PeerStatus {
        PeerStatus(peerId: "peer_\(id)", machine: MachineIdentity(id: id, name: id, alwaysOn: alwaysOn ? true : nil), online: online)
    }

    @Test("the always-on master polls pull requests while online, else the lowest machine id")
    func prLeader() {
        let mac = MachineIdentity(id: "machine_m", name: "mac")
        #expect(MasterRoles.prPollingLeader(local: mac, peers: [peer("machine_z", online: true, alwaysOn: true)]) == "machine_z")
        #expect(MasterRoles.prPollingLeader(local: mac, peers: [peer("machine_z", online: false, alwaysOn: true)]) == "machine_m")
        #expect(MasterRoles.prPollingLeader(local: mac, peers: [peer("machine_a", online: true)]) == "machine_a")
        #expect(MasterRoles.prPollingLeader(local: mac, peers: [peer("machine_x", online: true)]) == "machine_m")
        let box = MachineIdentity(id: "machine_z", name: "box", alwaysOn: true)
        #expect(MasterRoles.prPollingLeader(local: box, peers: [peer("machine_m", online: true)]) == "machine_z")
    }

    @Test("the polling master writes pull requests on cards another master runs; the other master does not")
    func prLinksOnForeignCards() {
        func master(_ identity: MachineIdentity, peer other: PeerStatus) -> AppState {
            let state = AppState()
            _ = Reducer.reduce(state: state, action: .localMachineLoaded(identity))
            _ = Reducer.reduce(state: state, action: .peerStatusChanged(other))
            var foreign = Link(id: "card_f", name: "Mac card", projectPath: "/Users/acme/widgets", column: .inProgress,
                               worktreeLink: WorktreeLink(path: "/Users/acme/widgets/.wt/x", branch: "feat/x"))
            foreign.ownerMachine = "machine_m"
            foreign.prLinks = [PRLink(number: 1, status: .reviewNeeded)]
            state.links[foreign.id] = foreign
            return state
        }
        var polled = Link(id: "card_f", name: "Mac card", projectPath: "/Users/acme/widgets", column: .done)
        polled.ownerMachine = "machine_m"
        polled.prLinks = [PRLink(number: 1, status: .merged), PRLink(number: 2, url: "https://github.com/acme/widgets/pull/2", status: .reviewNeeded)]
        let result = ReconciliationResult(links: [polled], sessions: [], activityMap: [:], tmuxSessions: [])

        let box = master(MachineIdentity(id: "machine_z", name: "box", alwaysOn: true), peer: peer("machine_m", online: true))
        _ = Reducer.reduce(state: box, action: .reconciled(result))
        let onBox = box.links["card_f"]
        #expect(onBox?.prLinks.map(\.number) == [1, 2])
        #expect(onBox?.prLinks.first?.status == .merged)
        // Only the pull requests: the column is the owner's to decide.
        #expect(onBox?.column == .inProgress)
        #expect(onBox?.fieldRevs?["prLinks"]?.machine == "machine_z")

        let mac = master(MachineIdentity(id: "machine_y", name: "other mac"), peer: peer("machine_z", online: true, alwaysOn: true))
        _ = Reducer.reduce(state: mac, action: .reconciled(result))
        #expect(mac.links["card_f"]?.prLinks.map(\.number) == [1])
        #expect(mac.isPRPollingLeader == false)
    }

    @Test("a card another master runs shows under the project here with the same repository")
    func projectMapping() {
        let state = AppState()
        _ = Reducer.reduce(state: state, action: .localMachineLoaded(MachineIdentity(id: "machine_m", name: "mac")))
        var foreign = Link(id: "card_b", name: "Box card", projectPath: "/root/Projects/widgets", column: .inProgress)
        foreign.ownerMachine = "machine_z"
        state.links[foreign.id] = foreign
        var other = Link(id: "card_o", name: "Unknown repo", projectPath: "/root/Projects/other", column: .inProgress)
        other.ownerMachine = "machine_z"
        state.links[other.id] = other
        _ = Reducer.reduce(state: state, action: .peerRepoSlugsLoaded(peer: "machine_z", slugs: [
            "/root/Projects/widgets": "github.com/acme/widgets", "/root/Projects/other": "github.com/acme/other",
        ]))
        _ = Reducer.reduce(state: state, action: .localProjectSlugsResolved(["/Users/acme/Projects/widgets": "github.com/ACME/widgets"]))
        #expect(state.cards.first { $0.id == "card_b" }?.link.projectPath == "/Users/acme/Projects/widgets")
        #expect(state.cards.first { $0.id == "card_o" }?.link.projectPath == "/root/Projects/other")
        // The stored card keeps its owner's path, for the owner and handovers.
        #expect(state.links["card_b"]?.projectPath == "/root/Projects/widgets")
    }

    @Test("a queued prompt the CLI writes for a card another master runs reaches that master")
    func inboxToForeignCard() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root, alwaysOn: true)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        mac.store.dispatch(.createManualTask(Link(
            id: "card_mac", name: "On the Mac", projectPath: "/tmp/acme", column: .inProgress,
            sessionLink: SessionLink(sessionId: "sid-mac"), tmuxLink: TmuxLink(sessionName: "mac-session")
        )))
        mac.store.dispatch(.tmuxLivenessScanned(live: ["mac-session"]))
        await box.peerSync.pullAll()
        await mac.peerSync.pullAll()
        #expect(box.engine.isForeign("card_mac"))

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let request = SubagentCommandRequest(
            id: "req_1", operation: .enqueuePrompt, createdAt: formatter.string(from: .now),
            parentCardId: "card_mac", cardId: "card_mac", prompt: "[Message from #general @acme]: hello")
        let inbox = "\(box.home)/commands/inbox"
        try FileManager.default.createDirectory(atPath: inbox, withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: URL(fileURLWithPath: "\(inbox)/req_1.json"))
        await box.engine.processPendingSubagentCommands()
        let text = "[Message from #general @acme]: hello"
        func arrived() -> Bool {
            mac.store.state.links["card_mac"]?.queuedPrompts?.first?.body == text || mac.tmux.pasted.contains(text)
        }
        for _ in 0..<100 where !arrived() {
            try await Task.sleep(for: .milliseconds(50))
        }
        // The Mac queued it, or sent it at once since the card is idle.
        #expect(arrived())
        #expect(box.store.state.links["card_mac"]?.queuedPrompts == nil)
        #expect(!box.tmux.pasted.contains(text))
    }

    @Test("a resume while the card is still moving here waits for the adoption, and every master says it is moving")
    func resumeWhileMoving() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("moving-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let origin = "\(root)/origin/widgets.git"
        let repoA = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repoA], in: root)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repoA)
        try await sh(["git", "push", "-q", "origin", "HEAD"], in: repoA)

        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        let sessionId = "0f1e2d3c-aaaa-bbbb-cccc-000000000003"
        let transcriptA = mac.engine.transcriptPath(cwd: repoA, sessionId: sessionId)
        try FileManager.default.createDirectory(atPath: (transcriptA as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let line = #"{"type":"user","cwd":"\#(repoA)","message":{"role":"user","content":"hello"}}"#
        try String(repeating: line + "\n", count: 200).write(toFile: transcriptA, atomically: true, encoding: .utf8)
        mac.store.dispatch(.createManualTask(Link(
            id: "card_big", name: "Big transcript", projectPath: repoA, column: .waiting,
            sessionLink: SessionLink(sessionId: sessionId, sessionPath: transcriptA)
        )))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()

        try await mac.engine.moveCard("card_big", to: "box")
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_big"]?.migrating == true)
        #expect(box.store.state.links["card_big"]?.projectPath == repoA)

        // The Mac shows the move where "session ended" was, with no resume.
        let macStatus = try #require(mac.store.state.cards.first { $0.id == "card_big" }?.sessionStatus)
        #expect(macStatus == .moving("Moving to box"))
        #expect(!macStatus.canResume)

        // The box does not start it on the Mac's folder: it waits.
        #expect(!box.engine.resume(cardId: "card_big", runRemotely: false, commandOverride: nil))
        #expect(box.tmux.created.isEmpty)
        #expect(box.store.state.startFailure("card_big") == nil)
        #expect(box.store.state.cards.first { $0.id == "card_big" }?.sessionStatus == .moving("Moving here from mac"))

        // A resume asked over the API is answered with the move, not a silent failure.
        let phone = RemoteClient(baseURL: URL(string: box.url)!, token: try box.devices.add(name: "phone", scope: .full).token)
        do {
            _ = try await phone.resume(cardId: "card_big")
            Issue.record("a resume of a card still moving here succeeded")
        } catch {
            #expect(error.localizedDescription.contains("Moving here from mac"))
        }

        // The box copies the transcript; the Mac, which serves it, shows how far.
        try await box.engine.adopt(cardId: "card_big")
        let size = try #require((try FileManager.default.attributesOfItem(atPath: transcriptA))[.size] as? Int)
        #expect(mac.store.state.cardStarts["card_big"] == .moving(HandoverProgress(copiedBytes: size, totalBytes: size)))
        #expect(mac.store.state.handoverLine(cardId: "card_big")?.contains("copying the transcript") == true)

        // The adoption resumes it once, in the box's folder.
        for _ in 0..<50 where box.tmux.created.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(box.tmux.created.count == 1)
        #expect(box.tmux.created.first?.command?.contains("--resume \(sessionId)") == true)
        #expect(box.store.state.links["card_big"]?.projectPath == "\(box.home)/Projects/widgets")
        // A resume that arrives right after, before any tmux scan saw the
        // new session, does not start it over.
        _ = try await phone.resume(cardId: "card_big")
        #expect(box.tmux.created.count == 1)

        await mac.peerSync.pullAll()
        #expect(mac.store.state.links["card_big"]?.migrating == nil)
        if case .moving = mac.store.state.cards.first(where: { $0.id == "card_big" })?.sessionStatus {
            Issue.record("the Mac still shows the move after the adoption")
        }
    }

    @Test("a start that fails on the owner answers the caller, and the card here shows why")
    func remoteStartFailureReachesTheCaller() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("start-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }

        let folder = "\(root)/box-repo"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        box.store.dispatch(.createManualTask(Link(
            id: "card_fail", name: "Fails", projectPath: folder, column: .waiting,
            sessionLink: SessionLink(sessionId: "0f1e2d3c-aaaa-bbbb-cccc-000000000004")
        )))
        await mac.peerSync.pullAll()
        await box.peerSync.pullAll()
        #expect(mac.engine.isForeign("card_fail"))
        box.tmux.failCreate = "no such folder"

        // The Mac's resume goes to the box; the box's failure comes back to the card here.
        mac.engine.resume(cardId: "card_fail", runRemotely: false, commandOverride: nil)
        func failure() -> String? {
            if case .failed(let line) = mac.store.state.cards.first(where: { $0.id == "card_fail" })?.sessionStatus { return line }
            return nil
        }
        for _ in 0..<100 where failure() == nil { try await Task.sleep(for: .milliseconds(50)) }
        let line = try #require(failure())
        #expect(line.contains("Could not resume the card on box"))
        #expect(line.contains("no such folder"))
        #expect(mac.store.state.cards.first { $0.id == "card_fail" }?.sessionStatus.canResume == true)

        // The box's own card says the same, and the phone reads it.
        #expect(box.store.state.startFailure("card_fail")?.contains("no such folder") == true)
        let phone = RemoteClient(baseURL: URL(string: box.url)!, token: try box.devices.add(name: "phone", scope: .full).token)
        let card = try await phone.card(id: "card_fail")
        #expect(card.sessionStatus?.kind == .failed)
        #expect(card.sessionStatus?.canResume == true)
    }

    @Test("the resume dialog's pick moves a card another master runs, and the owner resumes it otherwise")
    func movePick() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("pick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        box.store.dispatch(.createManualTask(Link(
            id: "card_box", name: "On the box", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-box"))))
        await mac.peerSync.pullAll()

        #expect(mac.store.state.ownerMachineChoice(cardId: "card_box") == "box")
        #expect(mac.engine.movePick(forForeignCard: "card_box", runRemotely: true, machineChoice: .existing("box")) == nil)
        #expect(mac.engine.movePick(forForeignCard: "card_box", runRemotely: false, machineChoice: nil) == "mac")
        #expect(mac.engine.movePick(forForeignCard: "card_box", runRemotely: true, machineChoice: .existing("gpu-box")) == "gpu-box")
        // A card this master runs is resumed the usual way.
        mac.store.dispatch(.createManualTask(Link(id: "card_mac", name: "Here", projectPath: "/tmp/acme", column: .waiting)))
        #expect(mac.engine.movePick(forForeignCard: "card_mac", runRemotely: false, machineChoice: nil) == nil)
    }

    @Test("an adoption takes the bytes it already mirrors and copies only the rest")
    func adoptionReusesTheMirror() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("mirror-seed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: mac.tokenForPeer)
        defer { mac.server.stop(); box.server.stop() }
        let sessionId = "0f1e2d3c-aaaa-bbbb-cccc-000000000005"
        let transcript = "\(root)/mac-transcript.jsonl"
        let lines = (0..<50).map { #"{"type":"user","message":{"role":"user","content":"line \#($0)"}}"# }
        try (lines.joined(separator: "\n") + "\n").write(toFile: transcript, atomically: true, encoding: .utf8)
        mac.store.dispatch(.createManualTask(Link(
            id: "card_seed", name: "Seed", projectPath: root, column: .waiting,
            sessionLink: SessionLink(sessionId: sessionId, sessionPath: transcript))))
        await box.peerSync.pullAll()
        let client = try #require(await box.engine.peerClient(machineId: mac.identity.id))
        let data = try Data(contentsOf: URL(fileURLWithPath: transcript))

        let mirror = "\(root)/mirror.jsonl"
        try data.prefix(1000).write(to: URL(fileURLWithPath: mirror))
        let seeded = await MasterEngine.mirroredPrefix(at: mirror, size: data.count, cardId: "card_seed", client: client)
        #expect(seeded == data.prefix(1000))

        // A mirror that is not the start of the transcript is not used.
        var wrong = Data(data.prefix(1000))
        wrong[wrong.count - 1] = UInt8(ascii: "X")
        try wrong.write(to: URL(fileURLWithPath: mirror))
        #expect(await MasterEngine.mirroredPrefix(at: mirror, size: data.count, cardId: "card_seed", client: client) == nil)
        // Nor one longer than the transcript.
        try (data + data).write(to: URL(fileURLWithPath: mirror))
        #expect(await MasterEngine.mirroredPrefix(at: mirror, size: data.count, cardId: "card_seed", client: client) == nil)
    }

    @Test("a resume whose worktree was removed continues in the repository, not in a bare shell")
    func resumeAfterWorktreeRemoved() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("gone-wt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let repo = "\(root)/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        mac.store.dispatch(.createManualTask(Link(
            id: "card_gone", name: "Gone", projectPath: repo, column: .waiting,
            sessionLink: SessionLink(sessionId: "0f1e2d3c-aaaa-bbbb-cccc-000000000005"),
            worktreeLink: WorktreeLink(path: "\(repo)/.claude/worktrees/removed", branch: "removed")
        )))

        #expect(mac.engine.resume(cardId: "card_gone", runRemotely: false, commandOverride: "claude"))
        for _ in 0..<100 where mac.tmux.created.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        let command = try #require(mac.tmux.created.first?.command)
        #expect(command.hasPrefix("cd '\(repo)' && "))

        // A card made for the worktree itself has it as its project folder.
        mac.store.dispatch(.createManualTask(Link(
            id: "card_gone2", name: "Gone too", projectPath: "\(repo)/.claude/worktrees/also-removed", column: .waiting,
            sessionLink: SessionLink(sessionId: "0f1e2d3c-aaaa-bbbb-cccc-000000000006")
        )))
        #expect(mac.engine.resume(cardId: "card_gone2", runRemotely: false, commandOverride: "claude"))
        for _ in 0..<100 where mac.tmux.created.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(mac.tmux.created.last?.command?.hasPrefix("cd '\(repo)' && ") == true)
    }

    @Test("a search on one master finds the cards only its peer knows, and still answers when the peer is gone")
    func searchAcrossMasters() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve()
        try await box.serve()
        let macPeerToken = try mac.devices.add(name: "box as peer", scope: .peer).token
        try await mac.start(peerURL: box.url, peerToken: box.tokenForPeer)
        try await box.start(peerURL: mac.url, peerToken: macPeerToken)
        defer { mac.server.stop(); box.server.stop() }

        // An archived card syncs to the box; an unclaimed All Sessions card does not.
        mac.store.dispatch(.createManualTask(Link(
            id: "card_archived", name: "Export invoices to Parquet", projectPath: root, column: .allSessions,
            manuallyArchived: true)))
        mac.store.dispatch(.createManualTask(Link(
            id: "card_session", projectPath: root, column: .allSessions,
            source: .discovered, promptBody: "Draft the parquet schema notes")))
        box.store.dispatch(.createManualTask(Link(id: "card_box", name: "Parquet reader on the box", projectPath: root, column: .waiting)))
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_archived"] != nil)
        #expect(box.store.state.links["card_session"] == nil)

        let host = MasterRemoteControlHost(engine: box.engine)
        let found = await host.searchCards(RemoteCardSearchRequest(query: "parquet"))
        #expect(found.cards.map(\.id) == ["card_box", "card_archived", "card_session"]
            || found.cards.map(\.id) == ["card_box", "card_session", "card_archived"])
        #expect(found.unreachable.isEmpty)
        #expect(found.cards.first { $0.id == "card_archived" }?.archived == true)
        #expect(found.cards.first { $0.id == "card_session" }?.machineId == mac.identity.id)

        let localOnly = await host.searchCards(RemoteCardSearchRequest(query: "parquet", local: true))
        #expect(Set(localOnly.cards.map(\.id)) == ["card_box", "card_archived"])

        // Over HTTP, as the phone asks the box.
        let phone = RemoteClient(baseURL: URL(string: box.url)!, token: box.tokenForPeer)
        let older = try await phone.searchCards("parquet", scope: .older)
        #expect(Set(older.cards.map(\.id)) == ["card_archived", "card_session"])

        mac.server.stop()
        let started = Date()
        let without = await host.searchCards(RemoteCardSearchRequest(query: "parquet"))
        #expect(Date().timeIntervalSince(started) < RemoteCardSearch.peerTimeout + 2)
        #expect(Set(without.cards.map(\.id)) == ["card_box", "card_archived"])
        #expect(without.unreachable == ["mac"])
    }
}

/// Progress reports of an upload, from any thread.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [[Int64]] = []

    func add(_ sent: Int64, _ total: Int64) { lock.withLock { reports.append([sent, total]) } }
    var last: [Int64]? { lock.withLock { reports.last } }
    var count: Int { lock.withLock { reports.count } }
}

// MARK: - Control connections

/// Polls `condition` until it holds or `timeout` passed; whether it held.
@MainActor
private func eventually(within timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Collects what a sync hands to its change and learning handlers.
private final class PeerSyncRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _changes: [(String, PeerChange)] = []
    private var _learned: [(peerId: String, machineId: String, hints: [String])] = []
    var changes: [(String, PeerChange)] { lock.withLock { _changes } }
    var learned: [(peerId: String, machineId: String, hints: [String])] { lock.withLock { _learned } }
    func change(_ machine: String, _ change: PeerChange) { lock.withLock { _changes.append((machine, change)) } }
    func learn(_ peerId: String, _ machineId: String, _ hints: [String]) { lock.withLock { _learned.append((peerId, machineId, hints)) } }
}

@Suite("Peer control connections", .serialized)
@MainActor
struct PeerControlConnectionTests {
    /// Short times, so a test sees a timeout in well under a second.
    static let fast = PeerControl.Options(
        pingInterval: .milliseconds(100), timeout: .milliseconds(600), helloTimeout: .seconds(2),
        dialTimeout: 2, firstRetry: .milliseconds(100), maxRetry: .milliseconds(400))

    /// The Mac and the box, each serving with its control route, each with
    /// an entry for the other ("peer_box" on the Mac, "peer_mac" on the
    /// box), unless an entry is given.
    private func pair(
        _ root: String,
        control: PeerControl.Options = PeerControlConnectionTests.fast,
        macPeers: (([TestMaster]) -> [PeerConfig])? = nil,
        boxPeers: (([TestMaster]) -> [PeerConfig])? = nil
    ) async throws -> (mac: TestMaster, box: TestMaster) {
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve(control: true)
        try await box.serve(control: true)
        let both = [mac, box]
        try await mac.start(peers: macPeers?(both)
            ?? [PeerConfig(id: "peer_box", name: "box", url: box.url, token: box.tokenForPeer)], control: control)
        try await box.start(peers: boxPeers?(both)
            ?? [PeerConfig(id: "peer_mac", name: "mac", url: mac.url, token: mac.tokenForPeer)], control: control)
        return (mac, box)
    }

    /// Runs a master's sync with the plain pull timer out of the way: only
    /// the first pull, pokes and pushes pull.
    private func run(_ master: TestMaster) -> Task<Void, Never> {
        let sync = master.peerSync!
        return Task.detached { await sync.run(safetyPull: .seconds(60)) }
    }

    private func root(_ name: String) -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    @Test("the defaults ping every 10 s and give up after 30 s of silence")
    func defaults() {
        let options = PeerControl.Options()
        #expect(options.pingInterval == .seconds(10))
        #expect(options.timeout == .seconds(30))
        #expect(options.maxRetry == .seconds(30))
        #expect(PeerSync.safetyPull == .seconds(60))
    }

    @Test("two masters connect, and a card made on one is on the other within 1 s without the 5 s timer")
    func pushReachesPeer() async throws {
        let dir = root("control-push")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box) = try await pair(dir)
        let tasks = [run(mac), run(box),
                     Task { await mac.engine.runOwnershipLoop() }, Task { await box.engine.runOwnershipLoop() }]
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

        #expect(await eventually {
            mac.store.state.peerStatuses["peer_box"]?.connected == true
                && box.store.state.peerStatuses["peer_mac"]?.connected == true
        })
        // The pulls the connection set off are done.
        try await Task.sleep(for: .milliseconds(300))

        let clock = ContinuousClock()
        var start = clock.now
        mac.store.dispatch(.createManualTask(Link(id: "card_push", name: "Pushed", projectPath: "/tmp/p", column: .backlog)))
        #expect(await eventually(within: .seconds(3)) { box.store.state.links["card_push"] != nil })
        #expect(clock.now - start < .seconds(1), "took \(clock.now - start)")

        start = clock.now
        box.store.dispatch(.createManualTask(Link(id: "card_back", name: "Back", projectPath: "/tmp/p", column: .backlog)))
        #expect(await eventually(within: .seconds(3)) { mac.store.state.links["card_back"] != nil })
        #expect(clock.now - start < .seconds(1), "took \(clock.now - start)")

        let macLinks = await mac.peerSync.control.links()
        let boxLinks = await box.peerSync.control.links()
        #expect(macLinks.count == 1)
        #expect(boxLinks.count == 1)
        #expect(macLinks.first?.dialer == boxLinks.first?.dialer)
        #expect(macLinks.first?.machine.id == box.identity.id)
        #expect(boxLinks.first?.machine.id == mac.identity.id)
    }

    @Test("a master that goes silent, as a Mac going to sleep, shows disconnected once the timeout passes")
    func silentPeer() async throws {
        let dir = root("control-silent")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box) = try await pair(dir)
        let tasks = [run(mac), run(box)]
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.connected == true })

        let clock = ContinuousClock()
        let start = clock.now
        box.peerSync.control.goSilentForTesting()
        #expect(await eventually(within: .seconds(3)) { mac.store.state.peerStatuses["peer_box"]?.connected == false })
        let took = clock.now - start
        // The timeout, and at most the watchdog's tick on top.
        #expect(took < Self.fast.timeout + .milliseconds(400), "took \(took)")
        #expect(mac.store.state.peerStatuses["peer_box"]?.controlError?.contains("no answer for 0.6 s") == true,
                "\(mac.store.state.peerStatuses["peer_box"]?.controlError ?? "nil")")
        // Redials reach nothing that answers.
        try await Task.sleep(for: .milliseconds(500))
        #expect(mac.store.state.peerStatuses["peer_box"]?.connected == false)
    }

    @Test("a master that stops shows disconnected on the other at once, with its reason")
    func stoppedPeer() async throws {
        let dir = root("control-stop")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box) = try await pair(dir)
        let macTask = run(mac)
        let boxTask = run(box)
        defer { macTask.cancel(); boxTask.cancel(); mac.server.stop(); box.server.stop() }
        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.connected == true })

        // In the server's order: the connections close with the reason,
        // then the server stops (at once, it could drop the close frame).
        boxTask.cancel()
        #expect(await eventually(within: .seconds(2)) { mac.store.state.peerStatuses["peer_box"]?.connected == false })
        box.server.stop()
        let reason = mac.store.state.peerStatuses["peer_box"]?.controlError ?? ""
        #expect(reason.contains("box is stopping"), "\(reason)")
        // Not pulled without its connection: its last pull no longer counts
        // (the pull request poller is picked from the peers online).
        #expect(mac.store.state.peerStatuses["peer_box"]?.online == false)
        #expect(MasterRoles.prPollingLeader(local: mac.identity, peers: Array(mac.store.state.peerStatuses.values)) == mac.identity.id)
    }

    @Test("when both masters dial at once, the connection the lower machine id dialed is the one left")
    func simultaneousDials() async throws {
        for round in 0..<3 {
            let dir = root("control-both-\(round)")
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (mac, box) = try await pair(dir)
            // Each side holds what it accepted a moment: both dial for sure.
            await mac.peerSync.control.delayAcceptsForTesting(.milliseconds(300))
            await box.peerSync.control.delayAcceptsForTesting(.milliseconds(300))
            let tasks = [run(mac), run(box)]
            defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

            #expect(await eventually {
                mac.store.state.peerStatuses["peer_box"]?.connected == true
                    && box.store.state.peerStatuses["peer_mac"]?.connected == true
            })
            // The losing connection closes on both ends.
            try await Task.sleep(for: .milliseconds(400))
            let macLinks = await mac.peerSync.control.links()
            let boxLinks = await box.peerSync.control.links()
            let lower = min(mac.identity.id, box.identity.id)
            #expect(macLinks.count == 1 && boxLinks.count == 1)
            #expect(macLinks.first?.dialer == lower)
            #expect(boxLinks.first?.dialer == lower)
            let (low, high) = mac.identity.id == lower ? (mac, box) : (box, mac)
            let lowPeer = low === mac ? "peer_box" : "peer_mac"
            let highPeer = high === mac ? "peer_box" : "peer_mac"
            #expect(low.store.state.peerStatuses[lowPeer]?.connectedVia == .dialed)
            #expect(high.store.state.peerStatuses[highPeer]?.connectedVia == .accepted)
            #expect(low.store.state.peerStatuses[lowPeer]?.connected == true)
            #expect(high.store.state.peerStatuses[highPeer]?.connected == true)
        }
    }

    @Test("a dial tries the hints in order, and the one that worked and the peer's machine id are learned")
    func learnsHints() async throws {
        let dir = root("control-hints")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let dead = "http://127.0.0.1:1"
        let (mac, box) = try await pair(dir, macPeers: { both in
            [PeerConfig(id: "peer_box", name: "box", addressHints: [dead, both[1].url], token: both[1].tokenForPeer)]
        })
        let recorder = PeerSyncRecorder()
        await mac.peerSync.onEntryLearned { recorder.learn($0, $1, $2) }
        let boxRecorder = PeerSyncRecorder()
        await box.peerSync.onEntryLearned { boxRecorder.learn($0, $1, $2) }
        // Only the Mac dials.
        await box.peerSync.setPeers([PeerConfig(id: "peer_mac", name: "mac", addressHints: [], token: mac.tokenForPeer)])
        let tasks = [run(mac), run(box)]
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.connected == true })
        #expect(mac.store.state.peerStatuses["peer_box"]?.connectedVia == .dialed)
        #expect(await eventually { !recorder.learned.isEmpty && !boxRecorder.learned.isEmpty })
        let learned = try #require(recorder.learned.last)
        #expect(learned.machineId == box.identity.id)
        #expect(learned.hints == [box.url, dead])
        let entry = try #require(await mac.peerSync.configuredPeers().first)
        #expect(entry.addressHints.first == box.url)
        #expect(entry.machineId == box.identity.id)
        // The box knew the Mac by no machine id; the only such entry is it.
        #expect(boxRecorder.learned.last?.machineId == mac.identity.id)
        #expect(await box.peerSync.configuredPeers().first?.machineId == mac.identity.id)
        // Pulls follow the hint that worked.
        #expect(mac.peerSync.endpoints.baseURL(forPeer: "peer_box")?.absoluteString == box.url)
    }

    @Test("a peer that answers as another machine than its entry names is not connected, and says why")
    func machineMismatch() async throws {
        let dir = root("control-mismatch")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box) = try await pair(dir, macPeers: { both in
            [PeerConfig(id: "peer_box", machineId: "machine_someone_else", name: "box",
                        addressHints: [both[1].url], token: both[1].tokenForPeer)]
        })
        let tasks = [run(mac), run(box)]
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.controlError?.contains("not machine_someone_else") == true })
        #expect(mac.store.state.peerStatuses["peer_box"]?.connected == false)
        // The box refused it before taking it: it never counted as connected there.
        let refused = await box.peerSync.control.links()
        #expect(refused.isEmpty)
        // The box's dial is refused by the Mac: its entry for the box names another machine.
        #expect(await eventually { box.store.state.peerStatuses["peer_mac"]?.controlError?.contains("no peer entry") == true })
    }

    @Test("a master with no entry for the dialer refuses its control connection with the reason")
    func noEntry() async throws {
        let dir = root("control-noentry")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box) = try await pair(dir, boxPeers: { _ in [] })
        let tasks = [run(mac), run(box)]
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

        #expect(await eventually {
            mac.store.state.peerStatuses["peer_box"]?.controlError?.contains("box has no peer entry for mac") == true
        }, "\(mac.store.state.peerStatuses["peer_box"]?.controlError ?? "nil")")
        #expect(mac.store.state.peerStatuses["peer_box"]?.connected == false)
    }

    @Test("only a peer or full token opens a control connection")
    func controlScopes() async throws {
        let dir = root("control-scope")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (_, box) = try await pair(dir)
        defer { box.server.stop() }
        let base = try #require(URL(string: box.url))
        for scope in [RemoteScope.agent, .terminal] {
            let token = try box.devices.add(name: "x", scope: scope).token
            await #expect(throws: RemoteWebSocketDialError.self) {
                _ = try await RemoteWebSocketClient.connect(baseURL: base, path: PeerControl.path, token: token)
            }
            do {
                _ = try await RemoteWebSocketClient.connect(baseURL: base, path: PeerControl.path, token: token)
            } catch let error as RemoteWebSocketDialError {
                guard case .refused(let status, _) = error else { Issue.record("\(error)"); continue }
                #expect(status == 403)
            }
        }
        do {
            _ = try await RemoteWebSocketClient.connect(baseURL: base, path: PeerControl.path, token: "nope")
            Issue.record("an unknown token opened a control connection")
        } catch let error as RemoteWebSocketDialError {
            #expect(error == .refused(401, "unknown or revoked token"))
        }
        let peer = try box.devices.add(name: "mac", scope: .peer).token
        let ws = try await RemoteWebSocketClient.connect(baseURL: base, path: PeerControl.path, token: peer)
        ws.close()
    }

    @Test("the agent sync's change notes and attention go over the control connection")
    func syncAndAttentionPushes() async throws {
        let dir = root("control-sync")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box) = try await pair(dir)
        let recorder = PeerSyncRecorder()
        await box.peerSync.onPeerChange { recorder.change($0, $1) }
        let tasks = [run(mac), run(box), Task { await mac.engine.runOwnershipLoop() }]
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.connected == true })
        // What a fresh connection pokes.
        #expect(await eventually { recorder.changes.contains { $0.1.what == .sync } })

        let transport = PeerControlSyncTransport(peerSync: mac.peerSync)
        let syncPeer = SyncPeer(machine: box.identity, baseURL: URL(string: box.url)!, token: box.tokenForPeer, online: true)
        await transport.notify(peer: syncPeer, machineId: mac.identity.id, what: "git:entry_1")
        #expect(await eventually(within: .seconds(1)) {
            recorder.changes.contains { $0.0 == mac.identity.id && $0.1 == PeerChange(what: .sync, detail: "git:entry_1") }
        })

        let before = recorder.changes.filter { $0.1.what == .attention }.count
        mac.store.dispatch(.attentionRaised(AttentionRequest(id: "att_push", cardId: nil, kind: .question, title: "Q", body: "?")))
        #expect(await eventually(within: .seconds(2)) {
            recorder.changes.filter { $0.0 == mac.identity.id && $0.1.what == .attention }.count > before
        })
    }
}

@Suite("Peer control wire format")
struct PeerControlWireTests {
    @Test("a peer status from before control connections decodes as not connected")
    func oldStatus() throws {
        let json = #"{"peerId":"peer_a","online":true,"url":"http://10.0.0.2:7780"}"#
        let status = try JSONDecoder().decode(PeerStatus.self, from: Data(json.utf8))
        #expect(status.online)
        #expect(!status.connected)
        #expect(status.connectedVia == nil)
        let round = try JSONDecoder().decode(PeerStatus.self, from: JSONEncoder().encode(
            PeerStatus(peerId: "p", online: true, connected: true, connectedVia: .accepted)))
        #expect(round.connected && round.connectedVia == .accepted)
    }

    @Test("control messages are one small JSON object each")
    func messages() throws {
        let changed = try JSONEncoder.remote.encode(PeerControlMessage(changed: PeerChange(what: .links)))
        #expect(String(decoding: changed, as: UTF8.self) == #"{"changed":{"what":"links"}}"#)
        let decoded = try JSONDecoder.remote.decode(PeerControlMessage.self, from: Data(#"{"ping":3,"later":{"x":1}}"#.utf8))
        #expect(decoded.ping == 3)
        let hello = PeerHello(machine: MachineIdentity(id: "machine_a", name: "a"), version: "1",
                              addresses: ["192.168.178.59", "127.0.0.1", "fe80::1", "2001:db8::2"], port: 7780)
        #expect(hello.hintURLs == ["http://192.168.178.59:7780", "http://[2001:db8::2]:7780"])
    }

    @Test("the hint that worked goes first, announced ones follow, and the list stays bounded")
    func mergedHints() {
        let merged = PeerControl.mergedHints(["http://a:1", "http://b:1/"], promote: "http://b:1",
                                             announced: ["http://c:1", "http://a:1"], limit: 8)
        #expect(merged == ["http://b:1", "http://a:1", "http://c:1"])
        let bounded = PeerControl.mergedHints(["http://a:1"], promote: nil,
                                              announced: (0..<20).map { "http://h\($0):1" }, limit: 4)
        #expect(bounded.count == 4)
        #expect(bounded.first == "http://a:1")
    }

    @Test("a stream through a control connection is neither loopback nor an address")
    func tunnelMarker() {
        let tunnel = RemotePeerAddress.tunnel("machine_mac")
        #expect(tunnel.isTunnel)
        #expect(!tunnel.isLoopback)
        #expect(PeerAddress.usableHost(tunnel.host) == nil)
        #expect(!RemotePeerAddress(host: "127.0.0.1", port: 5).isTunnel)
        let open = try? JSONEncoder.remote.encode(PeerControlMessage(open: 7))
        #expect(open.map { String(decoding: $0, as: UTF8.self) } == #"{"open":7}"#)
    }

    @Test("a status reads as reachable by its control connection once the control loop said anything about it")
    func reachable() {
        #expect(PeerStatus(peerId: "p", online: true).reachable)
        #expect(!PeerStatus(peerId: "p", online: true, controlError: "connection refused").reachable)
        #expect(PeerStatus(peerId: "p", online: false, connected: true).reachable)
        #expect(PeerStatus(peerId: "p", online: true, controlError: "refused").unreachableReason == "refused")
        #expect(PeerStatus(peerId: "p", online: false, lastError: "timed out").unreachableReason == "timed out")
    }

    @Test("a mask applied twice gives the payload back, at every length")
    func masking() {
        let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        for length in [0, 1, 3, 7, 8, 9, 15, 16, 17, 1000] {
            let payload = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            var data = payload
            RemoteWebSocket.applyMask(mask, to: &data)
            #expect(data == Data(payload.enumerated().map { $0.element ^ mask[$0.offset & 3] }))
            RemoteWebSocket.applyMask(mask, to: &data)
            #expect(data == payload)
        }
    }

    @Test("a hello announces the addresses the server listens on, every interface's for a wildcard")
    func advertised() {
        let fixed = PeerControl.advertised((addresses: ["127.0.0.1", "192.168.178.230"], port: 7780))
        #expect(fixed.addresses == ["192.168.178.230"])
        #expect(fixed.port == 7780)
        let wild = PeerControl.advertised((addresses: ["0.0.0.0"], port: 7780))
        #expect(!wild.addresses.contains("0.0.0.0"))
        #expect(!wild.addresses.contains("127.0.0.1"))
        #expect(PeerControl.advertised(nil).addresses.isEmpty)
    }
}

// MARK: - Reverse streams

/// The status of `method url`, with the bearer `token` when given.
private func httpStatus(_ method: String, _ url: URL, token: String? = nil, body: Data? = nil) async throws -> Int {
    var request = URLRequest(url: url, timeoutInterval: 10)
    request.httpMethod = method
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    request.httpBody = body
    let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
    return (response as? HTTPURLResponse)?.statusCode ?? 0
}

/// Bytes counted from any thread.
private final class ByteCount: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    func add(_ n: Int) { lock.withLock { total += n } }
    var value: Int { lock.withLock { total } }
}

/// The Mac and the box, the Mac dialing; the box's entry for the Mac has no
/// address at all. `peerToken` and `terminalToken` are what the Mac issued
/// to the box, `boxToken` what the box issued to the Mac.
private struct StreamPair {
    let mac: TestMaster
    let box: TestMaster
    let peerToken: String
    let terminalToken: String
    let boxToken: String
}

@Suite("Peer reverse streams", .serialized)
@MainActor
struct PeerReverseStreamTests {
    /// Pings slow enough that a 50 MB copy in a debug build never starves
    /// the connection; a stream not answered fails after 3 s.
    static let options = PeerControl.Options(
        pingInterval: .seconds(1), timeout: .seconds(10), helloTimeout: .seconds(2), dialTimeout: 2,
        firstRetry: .milliseconds(100), maxRetry: .milliseconds(400), streamTimeout: .seconds(3))

    private func root(_ name: String) -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    private func pair(_ root: String, vault: VaultService? = nil, scrubber: SecretScrubber? = nil,
                      options: PeerControl.Options = PeerReverseStreamTests.options) async throws -> StreamPair {
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root)
        try await mac.serve(control: true, vault: vault, scrubber: scrubber)
        try await box.serve(control: true)
        let boxToken = try box.devices.add(name: "mac", scope: .peer).token
        let peerToken = try mac.devices.add(name: "box", scope: .peer).token
        let terminalToken = try mac.devices.add(name: "box terminals", scope: .terminal).token
        try await mac.start(peers: [PeerConfig(id: "peer_box", name: "box", url: box.url, token: boxToken)],
                            control: options)
        try await box.start(peers: [PeerConfig(id: "peer_mac", name: "mac", addressHints: [], token: peerToken,
                                               terminalToken: terminalToken)],
                            control: options)
        return StreamPair(mac: mac, box: box, peerToken: peerToken, terminalToken: terminalToken, boxToken: boxToken)
    }

    /// Runs both syncs, with the plain pull timer out of the way, until the
    /// box holds the connection the Mac dialed.
    private func connect(_ pair: StreamPair) async -> [Task<Void, Never>] {
        let syncs = [pair.mac.peerSync!, pair.box.peerSync!]
        let tasks = syncs.map { sync in
            Task.detached { await sync.run(safetyPull: .seconds(60)) }
        }
        #expect(await eventually {
            pair.box.store.state.peerStatuses["peer_mac"]?.connectedVia == .accepted
                && pair.mac.store.state.peerStatuses["peer_box"]?.connectedVia == .dialed
        })
        return tasks
    }

    private func forwardURL(_ box: TestMaster) async throws -> URL {
        let port = try #require(await box.peerSync.control.links().first?.forwardPort)
        return try #require(URL(string: "http://127.0.0.1:\(port)"))
    }

    @Test("with no address for the Mac, the box gets the Mac's cards through the Mac's connection")
    func links() async throws {
        let dir = root("streams-links")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }

        let forward = try await forwardURL(p.box)
        #expect(p.box.peerSync.endpoints.baseURL(forPeer: "peer_mac") == forward)
        #expect(p.mac.peerSync.endpoints.baseURL(forPeer: "peer_box")?.absoluteString == p.box.url)

        // The Mac says so on the connection, as its ownership loop does; the
        // box pulls through it.
        p.mac.store.dispatch(.createManualTask(Link(id: "card_mac", name: "On the Mac", projectPath: "/tmp/p", column: .backlog)))
        await p.mac.peerSync.notifyPeers()
        #expect(await eventually { p.box.store.state.links["card_mac"] != nil })
        // The pull reports the status after it merged the cards.
        #expect(await eventually {
            p.box.store.state.peerStatuses["peer_mac"].map { $0.online && $0.reachable } == true
        })
        let status = try #require(p.box.store.state.peerStatuses["peer_mac"])
        #expect(p.box.engine.isPeerOnline(p.mac.identity.id))
        // What the box shows as the Mac's address is a real one, never the
        // forward port: here none, as the Mac dialed from loopback.
        #expect(status.url == nil)
        #expect(p.box.peerSync.endpoints.endpoint(forPeer: "peer_mac")?.address == nil)
        let overview = await BoardPeerLinksServer(store: p.box.store, peerSync: p.box.peerSync).peersOverview()
        #expect(overview.peers.first?.url == "")
        // Nothing the box learned about the Mac is an address.
        #expect(await p.box.peerSync.configuredPeers().first?.addressHints == [])
        // The box's requests reach the Mac from the tunnel: nothing about it is an address.
        let hints = await p.mac.peerSync.configuredPeers().flatMap(\.addressHints)
        #expect(!hints.contains { $0.contains("tunnel") })
    }

    @Test("a prompt typed on the box for a card the Mac runs reaches the Mac through the Mac's connection")
    func forwardedPrompt() async throws {
        let dir = root("streams-prompt")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }

        p.mac.store.dispatch(.createManualTask(Link(
            id: "card_mac", name: "On the Mac", projectPath: "/tmp/acme", column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-mac"), tmuxLink: TmuxLink(sessionName: "mac-session"))))
        p.mac.store.dispatch(.tmuxLivenessScanned(live: ["mac-session"]))
        #expect(await p.box.peerSync.pull(peerId: "peer_mac"))
        #expect(p.box.engine.isForeign("card_mac"))

        p.box.store.dispatch(.addQueuedPrompt(cardId: "card_mac", prompt: QueuedPrompt(body: "from the box"), placement: .back))
        #expect(p.box.store.state.links["card_mac"]?.queuedPrompts == nil)
        #expect(await eventually {
            p.mac.tmux.pasted.contains("from the box")
                || p.mac.store.state.links["card_mac"]?.queuedPrompts?.contains { $0.body == "from the box" } == true
        })
    }

    @Test("a card the Mac hands to the box is adopted through the Mac's connection: handover info and transcript")
    func handover() async throws {
        let dir = root("streams-handover")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }

        let sessionId = "0f1e2d3c-aaaa-bbbb-cccc-000000000031"
        let transcript = "\(dir)/mac-transcript.jsonl"
        let lines = (0..<500).map { #"{"type":"user","cwd":"\#(dir)","message":{"role":"user","content":"line \#($0)"}}"# }
        try (lines.joined(separator: "\n") + "\n").write(toFile: transcript, atomically: true, encoding: .utf8)
        p.mac.store.dispatch(.createManualTask(Link(
            id: "card_move", name: "Move me", projectPath: dir, column: .waiting,
            sessionLink: SessionLink(sessionId: sessionId, sessionPath: transcript))))
        await p.box.peerSync.pull(peerId: "peer_mac")
        #expect(p.box.store.state.links["card_move"] != nil)

        try await p.mac.engine.moveCard("card_move", to: "box")
        #expect(p.mac.store.state.links["card_move"]?.ownerMachine == p.box.identity.id)
        #expect(await eventually {
            p.box.store.state.links["card_move"]?.ownerMachine == p.box.identity.id
                && p.box.store.state.links["card_move"]?.migrating == true
        })

        try await p.box.engine.adopt(cardId: "card_move")
        let adopted = try #require(p.box.store.state.links["card_move"])
        #expect(adopted.migrating == nil)
        let copied = try #require(adopted.sessionLink?.sessionPath)
        #expect(copied == p.box.engine.transcriptPath(cwd: dir, sessionId: sessionId))
        #expect(try Data(contentsOf: URL(fileURLWithPath: copied)) == Data(contentsOf: URL(fileURLWithPath: transcript)))
    }

    @Test("the Mac's attention requests reach the box through the Mac's connection")
    func attention() async throws {
        let dir = root("streams-attention")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        var tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }

        p.mac.store.dispatch(.attentionRaised(AttentionRequest(id: "att_mac", cardId: nil, kind: .question, title: "Q", body: "?")))
        tasks.append(Task { await p.box.engine.runAttentionPeerSync(interval: .seconds(60)) })
        #expect(await eventually {
            p.box.store.state.openAttentionRequests.contains { $0.id == "att_mac" && $0.machineId == p.mac.identity.id }
        })
    }

    @Test("a terminal of a card the Mac runs opens from the box through the Mac's connection, with a terminal token only")
    func terminal() async throws {
        let dir = root("streams-terminal")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }

        p.mac.engine.platform.terminalCommand = { _ in ["/bin/sh", "-c", "printf ready; cat"] }
        p.mac.store.dispatch(.createManualTask(Link(
            id: "card_term", name: "Terminal", projectPath: dir, column: .waiting, tmuxLink: TmuxLink(sessionName: "term-1"))))
        p.mac.store.dispatch(.tmuxLivenessScanned(live: ["term-1"]))
        let forward = try await forwardURL(p.box)
        let path = "/v1/cards/card_term/terminal"
        let query = [URLQueryItem(name: "session", value: "term-1")]

        let ws = try await RemoteWebSocketClient.connect(baseURL: forward, path: path, query: query, token: p.terminalToken)
        defer { ws.close() }
        func read(until marker: String) async throws -> String {
            var text = ""
            while !text.contains(marker) {
                guard let message = try await ws.receive() else { break }
                if case .binary(let data) = message { text += String(decoding: data, as: UTF8.self) }
            }
            return text
        }
        #expect(try await read(until: "ready").contains("ready"))
        try await ws.sendBinary(Data("through the tunnel\n".utf8))
        #expect(try await read(until: "through the tunnel").contains("through the tunnel"))

        // The peer scope opens no terminal, through the connection or not.
        do {
            _ = try await RemoteWebSocketClient.connect(baseURL: forward, path: path, query: query, token: p.peerToken)
            Issue.record("a peer token opened a terminal through the tunnel")
        } catch let error as RemoteWebSocketDialError {
            guard case .refused(let status, _) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(status == 403)
        }
    }

    @Test("a request through the Mac's connection is not loopback: no token, no vault and no scrubber")
    func tunnelIsNotLoopback() async throws {
        let dir = root("streams-security")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let vault = VaultService(
            kanbanHome: dir + "/vault", keys: MemoryVaultKeyProvider(), machine: "mac", approvals: nil,
            cardTitle: { _ in nil }, cardSessions: { [:] }, peers: nil)
        try await vault.store.upsert(VaultSecret(name: "OPEN", value: "open-value", tier: .open))
        let scrubber = SecretScrubber(vault: vault, home: dir + "/scrub-home", machine: "mac")
        let p = try await pair(dir, vault: vault, scrubber: scrubber)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }

        let forward = try await forwardURL(p.box)
        let mac = try #require(URL(string: p.mac.url))
        let release = try JSONEncoder().encode(VaultReleaseRequest(mode: "run", names: ["OPEN"], cardId: "card_fake"))
        // Straight on the Mac's loopback, these answer a card's process without a token.
        #expect(try await httpStatus("GET", mac.appendingPathComponent("v1/vault/secrets")) == 200)
        #expect(try await httpStatus("GET", mac.appendingPathComponent("v1/scrub/status")) == 200)
        #expect(try await httpStatus("POST", mac.appendingPathComponent("v1/vault/release"), body: release) == 200)
        // From the box's forward port, through the Mac's connection, they do not.
        #expect(try await httpStatus("GET", forward.appendingPathComponent("v1/vault/secrets")) == 401)
        #expect(try await httpStatus("GET", forward.appendingPathComponent("v1/scrub/status")) == 401)
        #expect(try await httpStatus("POST", forward.appendingPathComponent("v1/vault/release"), body: release) == 401)
        #expect(try await httpStatus("GET", forward.appendingPathComponent("v1/board")) == 401)
        // A token works as it would at the Mac's address.
        #expect(try await httpStatus("GET", forward.appendingPathComponent("v1/me"), token: p.peerToken) == 200)
        // A control connection or a stream is never opened through one.
        let stream = try #require(URL(string: forward.absoluteString + "/v1/peer/stream?id=1"))
        #expect(try await httpStatus("GET", stream, token: p.peerToken) == 403)
        let control = try #require(URL(string: forward.absoluteString + "/v1/peer/control"))
        #expect(try await httpStatus("GET", control, token: p.peerToken) == 403)
    }

    @Test("a 50 MB transcript copy and a sync pull run at once, and the pull does not wait for the copy")
    func copyDoesNotStarveSync() async throws {
        let dir = root("streams-big")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }

        // Random text, so it does not compress away on the wire.
        var generator = SystemRandomNumberGenerator()
        var random = Data(count: 768 << 10)
        random.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for i in 0..<words.count { words[i] = generator.next() }
        }
        let block = Data((random.base64EncodedString(options: .lineLength76Characters) + "\n").utf8)
        var blob = Data()
        blob.reserveCapacity(51 << 20)
        while blob.count < 50 << 20 { blob.append(block) }
        let big = "\(dir)/big.jsonl"
        try blob.write(to: URL(fileURLWithPath: big))
        p.mac.store.dispatch(.createManualTask(Link(
            id: "card_big", name: "Big", projectPath: dir, column: .waiting,
            sessionLink: SessionLink(sessionId: "sid-big", sessionPath: big))))
        await p.box.peerSync.pull(peerId: "peer_mac")
        #expect(p.box.store.state.links["card_big"] != nil)
        let client = try #require(await p.box.engine.peerClient(machineId: p.mac.identity.id))

        let total = blob.count
        let copied = ByteCount()
        let clock = ContinuousClock()
        let copyStart = clock.now
        let copy = Task.detached { () throws -> Data in
            var out = Data()
            out.reserveCapacity(total)
            while out.count < total {
                let slice = try await client.rawTranscript(cardId: "card_big", offset: out.count)
                if slice.data.isEmpty { break }
                out.append(slice.data)
                copied.add(slice.data.count)
            }
            return out
        }
        #expect(await eventually(within: .seconds(30)) { copied.value > 0 })

        p.mac.store.dispatch(.createManualTask(Link(id: "card_during", name: "During the copy", projectPath: dir, column: .backlog)))
        let pullStart = clock.now
        #expect(await p.box.peerSync.pull(peerId: "peer_mac"))
        let pullTook = clock.now - pullStart
        let copiedThen = copied.value
        #expect(p.box.store.state.links["card_during"] != nil)

        let data = try await copy.value
        let copyTook = clock.now - copyStart
        #expect(data == blob)
        #expect(pullTook < .seconds(1), "the pull took \(pullTook); the copy \(copyTook)")
        #expect(copiedThen < total, "the copy (\(copyTook)) ended before the pull did")
    }

    @Test("a local connection the Mac does not serve fails at once with its reason, not after the wait")
    func refusedStream() async throws {
        let dir = root("streams-refused")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }
        let forward = try await forwardURL(p.box)
        #expect(try await httpStatus("GET", forward.appendingPathComponent("v1/me"), token: p.peerToken) == 200)

        // As a Mac whose Remote Control server does not run.
        p.mac.peerSync.control.setTunnels(nil)
        let took = try await Self.timeToClose(forward)
        #expect(took < .seconds(1), "took \(took)")
    }

    /// Connects to the forward port, sends a request and waits until the
    /// box drops the connection; how long that took.
    private static func timeToClose(_ forward: URL) async throws -> Duration {
        let port = try #require(forward.port)
        let stream = try await RemoteTransport.connect(host: "127.0.0.1", port: port, timeout: 2)
        let conn = RemoteConnection(stream)
        conn.start()
        defer { conn.cancel() }
        let clock = ContinuousClock()
        let start = clock.now
        try await conn.send(Data("GET /v1/health HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        do {
            let response = try await conn.readResponse()
            Issue.record("answered \(response.status)")
        } catch {}
        return clock.now - start
    }

    @Test("an open the Mac never answers fails after the stream timeout")
    func unansweredStream() async throws {
        let dir = root("streams-silent")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }
        let forward = try await forwardURL(p.box)

        p.mac.peerSync.control.goSilentForTesting()
        let took = try await Self.timeToClose(forward)
        #expect(took >= Self.options.streamTimeout - .milliseconds(200) && took < Self.options.streamTimeout + .seconds(1), "took \(took)")
    }

    @Test("a Mac whose server starts after it dialed tells the box to call again, which then gets its cards at once")
    func serverStartedAfterTheDial() async throws {
        let dir = root("streams-late-server")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        let acceptor = try #require(p.mac.latePeerServer?.tunnelAcceptor)
        // The app dials while its Remote Control server still starts.
        p.mac.peerSync.control.setTunnels(nil)
        p.mac.store.dispatch(.createManualTask(Link(id: "card_late", name: "Late", projectPath: "/tmp/p", column: .backlog)))
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }
        // The box's pull at the connect went through the connection and was refused.
        try await Task.sleep(for: .milliseconds(300))
        #expect(p.box.store.state.links["card_late"] == nil)

        // The server is up: the box pulls now, not at its next safety pull.
        p.mac.peerSync.control.setTunnels(acceptor)
        #expect(await eventually(within: .seconds(2)) { p.box.store.state.links["card_late"] != nil })
    }

    @Test("the forward port closes with the connection, and a reconnect gets the same port")
    func forwardPortFollowsTheConnection() async throws {
        let dir = root("streams-port")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = try await pair(dir)
        let tasks = await connect(p)
        defer { tasks.forEach { $0.cancel() }; p.mac.server.stop(); p.box.server.stop() }
        let forward = try await forwardURL(p.box)

        let entry = try #require(await p.mac.peerSync.configuredPeers().first)
        var off = entry
        off.enabled = false
        await p.mac.peerSync.setPeers([off])
        #expect(await eventually { p.box.store.state.peerStatuses["peer_mac"]?.connected == false })
        #expect(await p.box.peerSync.control.links().isEmpty)
        // Without its connection the Mac has no address here.
        #expect(p.box.peerSync.endpoints.baseURL(forPeer: "peer_mac") == nil)
        #expect(!p.box.store.state.peerStatuses["peer_mac"]!.reachable)
        await #expect(throws: (any Error).self) {
            _ = try await httpStatus("GET", forward.appendingPathComponent("v1/me"), token: p.peerToken)
        }

        await p.mac.peerSync.setPeers([entry])
        #expect(await eventually { p.box.store.state.peerStatuses["peer_mac"]?.connectedVia == .accepted })
        #expect(try await forwardURL(p.box) == forward)
        #expect(try await httpStatus("GET", forward.appendingPathComponent("v1/me"), token: p.peerToken) == 200)
    }
}

@Suite("Offer, then release", .serialized)
@MainActor
struct PeerOfferTests {
    static let fast = PeerControl.Options(
        pingInterval: .milliseconds(100), timeout: .milliseconds(600), helloTimeout: .seconds(2),
        dialTimeout: 2, firstRetry: .milliseconds(100), maxRetry: .milliseconds(400))

    private func root(_ name: String) -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    /// The Mac and the box, each with an entry for the other, their syncs
    /// running (the plain pull timer out of the way) until the control
    /// connection is up and each knows the other's machine.
    private func connected(_ root: String, boxClones: Bool = true) async throws
        -> (mac: TestMaster, box: TestMaster, tasks: [Task<Void, Never>]) {
        let mac = try TestMaster(name: "mac", root: root)
        let box = try TestMaster(name: "box", root: root, clonesMissingProjects: boxClones)
        try await mac.serve(control: true)
        try await box.serve(control: true)
        try await mac.start(peers: [PeerConfig(id: "peer_box", name: "box", url: box.url, token: box.tokenForPeer)],
                            control: Self.fast)
        try await box.start(peers: [PeerConfig(id: "peer_mac", name: "mac", url: mac.url, token: mac.tokenForPeer)],
                            control: Self.fast)
        let tasks = [mac.peerSync!, box.peerSync!].map { sync in
            Task.detached { await sync.run(safetyPull: .seconds(60)) }
        }
        #expect(await eventually {
            mac.store.state.peerStatuses["peer_box"]?.connected == true
                && box.store.state.peerStatuses["peer_mac"]?.connected == true
                && mac.engine.peerMachine(named: "box") != nil && box.engine.peerMachine(named: "mac") != nil
        })
        return (mac, box, tasks)
    }

    /// A repository on the Mac with a commit, and its origin.
    private func repository(_ root: String) async throws -> (origin: String, repo: String) {
        let origin = "\(root)/origin/widgets.git"
        let repo = "\(root)/mac/widgets"
        try FileManager.default.createDirectory(atPath: "\(root)/origin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/mac", withIntermediateDirectories: true)
        try await sh(["git", "init", "--bare", "-q", origin], in: root)
        try await sh(["git", "clone", "-q", origin, repo], in: root)
        try await sh(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"], in: repo)
        try await sh(["git", "push", "-q", "origin", "HEAD"], in: repo)
        return (origin, repo)
    }

    private func failure(_ master: TestMaster, _ cardId: String) -> String? {
        if case .failed(let line) = master.store.state.cardStarts[cardId] { return line }
        return nil
    }

    @Test("launching on a peer that is not connected fails in under 2 s with the reason, and the card stays here")
    func disconnectedPeer() async throws {
        let dir = root("offer-disconnected")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box, tasks) = try await connected(dir)
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        let repo = "\(dir)/mac/widgets"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        mac.store.dispatch(.createManualTask(Link(id: "card_new", name: "New work", projectPath: repo, column: .backlog, promptBody: "do it")))

        // box stops, as the server does on SIGTERM: its connections close
        // with its reason, then the server goes.
        tasks[1].cancel()
        try await Task.sleep(for: .milliseconds(200))
        box.server.stop()
        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.connected == false })

        let clock = ContinuousClock()
        let start = clock.now
        mac.engine.launch(cardId: "card_new", prompt: "do it now", projectPath: repo, worktreeName: nil,
                          runRemotely: true, machineChoice: .existing("box"))
        #expect(await eventually(within: .seconds(2)) { failure(mac, "card_new") != nil })
        #expect(clock.now - start < .seconds(2), "took \(clock.now - start)")
        let line = failure(mac, "card_new") ?? ""
        #expect(line.contains("box is not connected"), "\(line)")
        // The reason it went, kept while the redials fail.
        #expect(line.contains("box is stopping"), "\(line)")
        let card = mac.store.state.links["card_new"]
        #expect(card?.ownerMachine != box.identity.id)
        #expect(card?.migrating == nil)
        #expect(card?.column == .backlog)
        #expect(mac.engine.pendingPeerLaunches["card_new"] == nil)

        // A move is refused the same way.
        do {
            try await mac.engine.moveCard("card_new", to: "box")
            Issue.record("the card moved to a peer that is not connected")
        } catch {
            #expect(error.localizedDescription.contains("box is not connected"), "\(error.localizedDescription)")
        }
        #expect(mac.store.state.links["card_new"]?.ownerMachine != box.identity.id)
    }

    private func configure(_ master: TestMaster, project: String) {
        master.store.dispatch(.settingsLoaded(projects: [Project(path: project)], excludedPaths: [], remote: nil,
                                              remoteMode: .ssh, boxd: nil))
    }

    /// A `POST /v1/tasks` on `master` that must be refused with 409.
    private func refusedTask(_ master: TestMaster, _ request: RemoteTaskRequest) async -> String {
        do {
            let card = try await MasterRemoteControlHost(engine: master.engine).createTask(request)
            Issue.record("a card was created: \(card.id)")
            return ""
        } catch let error as RemoteHostError {
            #expect(error.kind == .conflict, "\(error)")
            return error.message
        } catch {
            Issue.record("unexpected error \(error)")
            return ""
        }
    }

    @Test("a task for a peer that is not connected is refused at once: no card and no project here, whatever the project")
    func taskForDisconnectedPeer() async throws {
        let dir = root("task-disconnected")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box, tasks) = try await connected(dir)
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        let repo = "\(dir)/mac/widgets"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        configure(mac, project: repo)
        let settings = SettingsStore(basePath: mac.home)
        // A clone whose origin a URL names, where a task for here finds it.
        let url = "https://github.com/acme/gadgets.git"
        let clone = "\(mac.home)/Projects/gadgets"
        try FileManager.default.createDirectory(atPath: clone, withIntermediateDirectories: true)
        try await sh(["git", "init", "-q"], in: clone)
        try await sh(["git", "remote", "add", "origin", url], in: clone)

        tasks[1].cancel()
        try await Task.sleep(for: .milliseconds(200))
        box.server.stop()
        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.connected == false })
        let cardsBefore = mac.store.state.links.count

        let clock = ContinuousClock()
        let start = clock.now
        for project in ["widgets", "only-on-box", url] {
            let line = await refusedTask(mac, RemoteTaskRequest(project: project, prompt: "do it", machine: "box"))
            #expect(line.contains("box is not connected (offline or asleep)"), "\(project): \(line)")
            #expect(line.contains("box is stopping"), "\(project): \(line)")
            #expect(line.hasSuffix("no card was created"), "\(project): \(line)")
            #expect(!line.contains("unknown project"), "\(project): \(line)")
        }
        #expect(clock.now - start < .seconds(2), "took \(clock.now - start)")
        #expect(mac.store.state.links.count == cardsBefore)
        #expect(try await !settings.read().projects.map(\.path).contains(clone))

        // A master known by an earlier name, not seen since this one started.
        mac.store.dispatch(.knownMachineNamesLoaded(["machine_laptop": "MacBook Pro M4"]))
        let line = await refusedTask(mac, RemoteTaskRequest(project: "ava-bi", prompt: "do it", machine: "macbook pro m4"))
        #expect(line == "MacBook Pro M4 is not connected (offline or asleep); no card was created", "\(line)")

        // The same URL for a task that runs here finds the clone and adds it.
        let card = try await MasterRemoteControlHost(engine: mac.engine)
            .createTask(RemoteTaskRequest(project: url, prompt: "do it", launch: false, machine: "here"))
        #expect(mac.store.state.links[card.id]?.projectPath == clone)
        #expect(try await settings.read().projects.map(\.path).contains(clone))
    }

    @Test("a task a connected peer refuses waits in the backlog here, with the reason")
    func taskRefusedByPeer() async throws {
        let dir = root("task-refused")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (_, repo) = try await repository(dir)
        let (mac, box, tasks) = try await connected(dir, boxClones: false)
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        configure(mac, project: repo)

        let card = try await MasterRemoteControlHost(engine: mac.engine)
            .createTask(RemoteTaskRequest(project: "widgets", prompt: "do it", machine: "box"))
        #expect(card.column == .backlog)
        #expect(await eventually { failure(mac, card.id) != nil })
        let line = failure(mac, card.id) ?? ""
        #expect(line.contains("box does not take it"), "\(line)")
        #expect(mac.store.state.links[card.id]?.column == .backlog)
        #expect(mac.store.state.links[card.id]?.ownerMachine != box.identity.id)
        #expect(box.tmux.created.isEmpty)
    }

    @Test("a refused offer (no project) leaves the card here with the reason, never released, its session running")
    func refusedOffer() async throws {
        let dir = root("offer-refused")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (_, repo) = try await repository(dir)
        // A box with no clone of the project that may not make one.
        let (mac, box, tasks) = try await connected(dir, boxClones: false)
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

        mac.store.dispatch(.createManualTask(Link(id: "card_new", name: "New work", projectPath: repo, column: .backlog, promptBody: "do it")))
        mac.engine.launch(cardId: "card_new", prompt: "do it now", projectPath: repo, worktreeName: nil,
                          runRemotely: true, machineChoice: .existing("box"))
        // While the offer is out, the card says so and is still this master's.
        guard case .handingOver(let offering) = mac.store.state.cardStarts["card_new"] else {
            Issue.record("the card does not say it is being handed over")
            return
        }
        #expect(offering.contains("Handing over to box"))
        var owners: Set<String> = []
        #expect(await eventually {
            if let owner = mac.store.state.links["card_new"]?.ownerMachine { owners.insert(owner) }
            return failure(mac, "card_new") != nil
        })
        let line = failure(mac, "card_new") ?? ""
        #expect(line.contains("box does not take it"), "\(line)")
        #expect(line.contains("no project with origin"), "\(line)")
        #expect(!owners.contains(box.identity.id))
        let card = mac.store.state.links["card_new"]
        #expect(card?.ownerMachine != box.identity.id)
        #expect(card?.migrating == nil)
        #expect(card?.column == .backlog)
        #expect(mac.engine.releasedCards["card_new"] == nil)
        #expect(mac.engine.pendingPeerLaunches["card_new"] == nil)
        // box never had it to adopt.
        await box.peerSync.pullAll()
        #expect(box.store.state.links["card_new"]?.ownerMachine != box.identity.id)
        #expect(box.store.state.links["card_new"]?.migrating == nil)
        #expect(box.tmux.created.isEmpty)

        // A running card moved there: its session keeps running here.
        let sessionId = "0f1e2d3c-aaaa-bbbb-cccc-000000000002"
        let transcript = mac.engine.transcriptPath(cwd: repo, sessionId: sessionId)
        try FileManager.default.createDirectory(atPath: (transcript as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "{}\n".write(toFile: transcript, atomically: true, encoding: .utf8)
        mac.store.dispatch(.createManualTask(Link(
            id: "card_run", name: "Running", projectPath: repo, column: .inProgress,
            sessionLink: SessionLink(sessionId: sessionId, sessionPath: transcript),
            tmuxLink: TmuxLink(sessionName: "claude-0f1e2d3c")
        )))
        do {
            try await mac.engine.moveCard("card_run", to: "box")
            Issue.record("the card moved to a peer that refused it")
        } catch {
            #expect(error.localizedDescription.contains("no project with origin"), "\(error.localizedDescription)")
        }
        #expect(mac.tmux.killed.isEmpty)
        #expect(mac.store.state.links["card_run"]?.ownerMachine != box.identity.id)
        #expect(mac.store.state.links["card_run"]?.tmuxLink?.sessionName == "claude-0f1e2d3c")
        #expect(mac.store.state.cardStarts["card_run"] == nil)
    }

    @Test("a master says no to an offer it cannot take, and only a peer or full token may offer")
    func offerChecks() async throws {
        let dir = root("offer-checks")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (origin, repo) = try await repository(dir)
        let (mac, box, tasks) = try await connected(dir)
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        box.engine.platform.assistantInstalled = { $0 == .claude }

        var info = RemoteHandoverInfo(cardId: "card_x", sessionId: nil, assistant: "claude", projectPath: repo, cwd: repo,
                                      repoUrl: origin, branch: nil, worktreeName: nil, patch: nil, transcriptSize: 0)
        func problem(from: String? = nil) async -> String? {
            await box.engine.offerProblem(cardId: "card_x", RemoteCardOffer(from: from ?? mac.identity.id, handover: info))
        }
        #expect(await problem() == nil)
        info.assistant = "codex"
        #expect(await problem()?.contains("Codex CLI is not installed on box") == true)
        info.assistant = "gemini"
        info.sessionId = "s1"
        #expect(await problem()?.contains("only Claude conversations move") == true)
        info.assistant = "claude"
        info.sessionId = nil
        // box could not fetch the card from a master it does not reach.
        #expect(await problem(from: "machine_nobody")?.contains("box cannot reach") == true)

        // Over HTTP: 202 with a peer token, 409 with the reason, 403 for an agent token.
        let client = try #require(await mac.engine.peerClient(machineId: box.identity.id))
        #expect(try await client.offer(cardId: "card_x", RemoteCardOffer(from: mac.identity.id, handover: info)) == .yes)
        var codex = info
        codex.assistant = "codex"
        let no = try await client.offer(cardId: "card_x", RemoteCardOffer(from: mac.identity.id, handover: codex))
        #expect(no.accepted != true)
        #expect(no.refused?.contains("Codex CLI") == true)
        let agent = try box.devices.add(name: "agent", scope: .agent).token
        let body = try JSONEncoder.remote.encode(RemoteCardOffer(from: mac.identity.id, handover: info))
        #expect(try await httpStatus("POST", try #require(URL(string: "\(box.url)/v1/cards/card_x/offer")), token: agent, body: body) == 403)

        // A master that is stopping takes nothing.
        box.peerSync.control.stop(reason: "box is stopping")
        #expect(await problem()?.contains("box is shutting down") == true)
    }

    @Test("a master that stops closes its connections with its own reason and dials nothing more")
    func stoppingMasterStaysDown() async throws {
        let dir = root("offer-stop")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (mac, box, tasks) = try await connected(dir)
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

        // As the server's SIGTERM handler: the connections close while the
        // process, and its dial loop, still run a moment.
        box.peerSync.control.stop(reason: "box is stopping")
        #expect(await eventually {
            mac.store.state.peerStatuses["peer_box"]?.connected == false
                && box.store.state.peerStatuses["peer_mac"]?.connected == false
        })
        // The stopping end names its own reason, not how the socket ended
        // or the close frame the other end sent back.
        #expect(box.store.state.peerStatuses["peer_mac"]?.controlError == "box is stopping",
                "\(box.store.state.peerStatuses["peer_mac"]?.controlError ?? "nil")")
        #expect(mac.store.state.peerStatuses["peer_box"]?.controlError?.contains("box is stopping") == true,
                "\(mac.store.state.peerStatuses["peer_box"]?.controlError ?? "nil")")
        // Redials come every 100 to 400 ms; none gets a connection back.
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(100))
            #expect(await box.peerSync.control.links().isEmpty)
            #expect(await mac.peerSync.control.links().isEmpty)
        }
        #expect(mac.store.state.peerStatuses["peer_box"]?.connected == false)
    }
}

/// Addresses that change while a test runs, as a laptop's do.
private final class Addresses: @unchecked Sendable {
    private let lock = NSLock()
    private var current: [String]
    init(_ addresses: [String]) { current = addresses }
    var value: [String] {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

@Suite("Pairing on one side, and a Mac that changes networks", .serialized)
@MainActor
struct PeerPairingTests {
    /// Pings slow enough that only the address check can explain a quick
    /// reconnect; addresses are compared every 100 ms.
    static let options = PeerControl.Options(
        pingInterval: .seconds(2), timeout: .seconds(10), helloTimeout: .seconds(2), dialTimeout: 2,
        firstRetry: .milliseconds(100), maxRetry: .milliseconds(400), streamTimeout: .seconds(3),
        addressCheck: .milliseconds(100))

    private func root(_ name: String) -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    private func run(_ masters: [TestMaster]) -> [Task<Void, Never>] {
        masters.map { master in
            let sync = master.peerSync!
            return Task.detached { await sync.run(safetyPull: .seconds(60)) }
        }
    }

    /// The box with no entry at all, the Mac with an entry for the box made
    /// from `token` (one the box issued), saved in its settings; the Mac
    /// issues tokens from its devices, the box saves what pairing makes.
    private func unpaired(_ dir: String, token: (TestMaster) throws -> String) async throws -> (mac: TestMaster, box: TestMaster) {
        let mac = try TestMaster(name: "mac", root: dir)
        let box = try TestMaster(name: "box", root: dir)
        try await mac.serve(control: true)
        try await box.serve(control: true)
        let entry = PeerConfig(id: "peer_box", name: "box", url: box.url, token: try token(box))
        var settings = Settings()
        settings.peers = [entry]
        try await SettingsStore(basePath: mac.home).write(settings)
        try await mac.start(peers: [entry], control: Self.options)
        try await box.start(peers: [], control: Self.options)
        let issuer = PeerTokenIssuer(devices: mac.devices, settings: SettingsStore(basePath: mac.home))
        mac.peerSync.control.setTokenIssuer { peer, machine in await issuer.issue(for: peer, machine: machine) }
        let boxHome = box.home
        await box.peerSync.onEntryCreated { entry in
            _ = try? await SettingsStore(basePath: boxHome).savePairedPeer(entry)
        }
        return (mac, box)
    }

    @Test("a box with no entry for the Mac gets one on the Mac's first connection: its machine, a peer token, no address")
    func pairsOnOneSide() async throws {
        let dir = root("pair-one-side")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // On the box: `kanban-code-server pair mac --scope peer`; on the Mac:
        // the box's address and that token. Nothing else, on either side.
        let (mac, box) = try await unpaired(dir) { try $0.devices.add(name: "mac", scope: .peer).token }
        var tasks = run([mac, box])
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }

        #expect(await eventually {
            box.store.state.peerStatuses.values.first?.connectedVia == .accepted
                && mac.store.state.peerStatuses["peer_box"]?.connectedVia == .dialed
        })
        let entry = try #require(await box.peerSync.configuredPeers().first)
        #expect(entry.machineId == mac.identity.id)
        #expect(entry.name == "mac")
        #expect(entry.addressHints.isEmpty)
        let device = try #require(mac.devices.authenticate(token: entry.token))
        #expect(device.scope == .peer)
        #expect(device.name == "box (peer master)")
        #expect(await eventually { (try? await SettingsStore(basePath: box.home).read().peers) == [entry] })
        #expect(try await SettingsStore(basePath: mac.home).read().peers.first?.issuedDeviceId == device.id)

        // Cards go both ways; the box calls the Mac through its connection.
        mac.store.dispatch(.createManualTask(Link(id: "card_mac", name: "On the Mac", projectPath: "/tmp/p", column: .backlog)))
        await mac.peerSync.notifyPeers()
        #expect(await eventually { box.store.state.links["card_mac"] != nil })
        box.store.dispatch(.createManualTask(Link(id: "card_box", name: "On the box", projectPath: "/tmp/p", column: .backlog)))
        await box.peerSync.notifyPeers()
        #expect(await eventually { mac.store.state.links["card_box"] != nil })
        #expect(box.engine.isPeerOnline(mac.identity.id))
        #expect(box.peerSync.endpoints.baseURL(forPeer: entry.id)?.host == "127.0.0.1")

        // Connecting again issues nothing.
        let devices = mac.devices.list().count
        tasks[0].cancel()
        #expect(await eventually { box.store.state.peerStatuses[entry.id]?.connected == false })
        mac.peerSync = nil
        try await mac.start(peers: [PeerConfig(id: "peer_box", name: "box", url: box.url,
                                               token: try #require(await SettingsStore(basePath: mac.home).read().peers.first?.token))],
                            control: Self.options)
        mac.peerSync.control.setTokenIssuer { peer, machine in
            await PeerTokenIssuer(devices: mac.devices, settings: SettingsStore(basePath: mac.home)).issue(for: peer, machine: machine)
        }
        tasks[0] = run([mac])[0]
        #expect(await eventually { box.store.state.peerStatuses[entry.id]?.connected == true })
        #expect(mac.devices.list().count == devices)

        // The box lost its entry: it asks again, and the token issued before
        // is revoked.
        try await SettingsStore(basePath: box.home).write(Settings())
        await box.peerSync.setPeers([])
        #expect(await eventually {
            await box.peerSync.configuredPeers().first.map { $0.token != entry.token } == true
                && box.store.state.peerStatuses.values.contains { $0.connected }
        })
        let again = try #require(await box.peerSync.configuredPeers().first)
        #expect(again.machineId == mac.identity.id)
        #expect(!mac.devices.contains(id: device.id))
        #expect(mac.devices.authenticate(token: again.token)?.scope == .peer)
        #expect(mac.devices.list().count == devices)
    }

    @Test("a dialer with no entry on the box pairs only with a peer token, and only with a master that can issue one")
    func pairsOnlyWithAPeerToken() async throws {
        let dir = root("pair-full-token")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // A full token (a setup from before the peer scope) opens a control
        // connection to an existing entry, but makes none.
        let (mac, box) = try await unpaired(dir) { $0.tokenForPeer }
        let tasks = run([mac, box])
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        #expect(await eventually { mac.store.state.peerStatuses["peer_box"]?.controlError?.contains("has no peer entry") == true })
        #expect(await box.peerSync.configuredPeers().isEmpty)
        #expect(mac.devices.list().count == 1)

        // A peer token, but the Mac cannot issue one: refused with the reason.
        let other = root("pair-no-issuer")
        defer { try? FileManager.default.removeItem(atPath: other) }
        let (mac2, box2) = try await unpaired(other) { try $0.devices.add(name: "mac", scope: .peer).token }
        mac2.peerSync.control.setTokenIssuer(nil)
        let tasks2 = run([mac2, box2])
        defer { tasks2.forEach { $0.cancel() }; mac2.server.stop(); box2.server.stop() }
        #expect(await eventually {
            mac2.store.state.peerStatuses["peer_box"]?.controlError?.contains("cannot issue it a token") == true
        })
        #expect(await box2.peerSync.configuredPeers().isEmpty)
        #expect(mac2.store.state.peerStatuses["peer_box"]?.connected != true)
    }

    @Test("a Mac whose address went away redials at once, well before the ping timeout, and the box keeps its forward port")
    func networkChange() async throws {
        let dir = root("pair-network")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let mac = try TestMaster(name: "mac", root: dir)
        let box = try TestMaster(name: "box", root: dir)
        try await mac.serve(control: true)
        try await box.serve(control: true)
        let boxToken = try box.devices.add(name: "mac", scope: .peer).token
        let peerToken = try mac.devices.add(name: "box", scope: .peer).token
        try await mac.start(peers: [PeerConfig(id: "peer_box", name: "box", url: box.url, token: boxToken)], control: Self.options)
        try await box.start(peers: [PeerConfig(id: "peer_mac", name: "mac", addressHints: [], token: peerToken)], control: Self.options)
        let addresses = Addresses(["192.168.178.202"])
        mac.peerSync.control.setLocalAddressesForTesting { addresses.value }
        let tasks = run([mac, box])
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        #expect(await eventually { box.store.state.peerStatuses["peer_mac"]?.connectedVia == .accepted })
        let before = try #require(await box.peerSync.control.links().first)

        // The Mac leaves the dock's network for the Wi-Fi.
        let clock = ContinuousClock()
        let changed = clock.now
        addresses.value = ["192.168.178.59"]
        #expect(await eventually(within: .seconds(5)) {
            await box.peerSync.control.links().first.map { $0.since > changed } == true
        })
        let took = clock.now - changed
        #expect(took < .seconds(2), "took \(took)")
        let after = try #require(await box.peerSync.control.links().first)
        #expect(after.forwardPort == before.forwardPort)

        // Calls go through the new connection.
        mac.store.dispatch(.createManualTask(Link(id: "card_after", name: "After", projectPath: "/tmp/p", column: .backlog)))
        await mac.peerSync.notifyPeers()
        #expect(await eventually { box.store.state.links["card_after"] != nil })

        // An address added (a VPN coming up) changes nothing.
        let stable = try #require(await box.peerSync.control.links().first)
        addresses.value = ["192.168.178.59", "10.8.0.2"]
        try await Task.sleep(for: .milliseconds(500))
        #expect(await box.peerSync.control.links().first?.since == stable.since)
    }

    @Test("a new connection from the same Mac takes the place of one the box still holds, at once, with the same forward port")
    func newConnectionReplacesADeadOne() async throws {
        let dir = root("pair-replace")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let mac = try TestMaster(name: "mac", root: dir)
        let box = try TestMaster(name: "box", root: dir)
        try await mac.serve(control: true)
        try await box.serve(control: true)
        let boxToken = try box.devices.add(name: "mac", scope: .peer).token
        let peerToken = try mac.devices.add(name: "box", scope: .peer).token
        try await mac.start(peers: [PeerConfig(id: "peer_box", name: "box", url: box.url, token: boxToken)], control: Self.options)
        try await box.start(peers: [PeerConfig(id: "peer_mac", name: "mac", addressHints: [], token: peerToken)], control: Self.options)
        let tasks = run([mac, box])
        defer { tasks.forEach { $0.cancel() }; mac.server.stop(); box.server.stop() }
        #expect(await eventually { box.store.state.peerStatuses["peer_mac"]?.connectedVia == .accepted })
        let before = try #require(await box.peerSync.control.links().first)

        // The Mac's old connection is gone without a word (it left that
        // network), and the Mac dials again from its new address.
        mac.peerSync.control.goSilentForTesting()
        let clock = ContinuousClock()
        let start = clock.now
        let socket = PeerControlSocket(try await RemoteWebSocketClient.connect(
            baseURL: try #require(URL(string: box.url)), path: PeerControl.path, token: boxToken, timeout: 2))
        defer { socket.close(reason: "done") }
        try await socket.send(PeerControlMessage(hello: PeerHello(
            machine: mac.identity, version: "test", addresses: [], port: nil, expect: box.identity.id)))
        var answer: PeerHello?
        while answer == nil, let message = try await socket.receive() { answer = message.hello }
        #expect(answer?.machine.id == box.identity.id)
        #expect(answer?.needsToken == nil)
        #expect(await eventually(within: .seconds(2)) {
            await box.peerSync.control.links().first.map { $0.since > before.since } == true
        })
        #expect(clock.now - start < .seconds(2), "took \(clock.now - start)")
        #expect(await box.peerSync.control.links().count == 1)
        #expect(await box.peerSync.control.links().first?.forwardPort == before.forwardPort)
        #expect(box.store.state.peerStatuses["peer_mac"]?.connected == true)
    }
}
