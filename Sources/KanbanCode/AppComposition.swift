import AppKit
import KanbanCodeCore

/// The service graph of the app, built once and shared by every
/// `ContentView` value SwiftUI creates. The store, the boxd supervisor and
/// the remote session registry hold references to each other, so a second
/// copy would send its actions to a store nothing renders.
@MainActor
final class AppComposition {
    static var shared: AppComposition {
        if let current { return current }
        let built = AppComposition()
        current = built
        return built
    }
    private static var current: AppComposition?

    let store: BoardStore
    let orchestrator: BackgroundOrchestrator
    let settingsStore: SettingsStore
    let assistantRegistry: CodingAssistantRegistry
    let launcher: LaunchSession
    let tmuxAdapter: RoutingTmuxAdapter
    let boxdSupervisor: BoxdMachineSupervisor
    let engine: MasterEngine
    let peerSync: PeerSync
    let agentSync: AgentSyncEngine
    let vault: VaultService
    let scrubber: SecretScrubber
    let transcriptMirror: PeerTranscriptMirror
    let attentionCenter: AttentionCenter

    private init() {
        let claudeDiscovery = ClaudeCodeSessionDiscovery()
        let claudeDetector = ClaudeCodeActivityDetector()
        let claudeStore = ClaudeCodeSessionStore()
        let geminiDiscovery = GeminiSessionDiscovery()
        let geminiDetector = GeminiActivityDetector()
        let geminiStore = GeminiSessionStore()
        let codexDiscovery = CodexSessionDiscovery()
        let codexDetector = CodexActivityDetector()
        let codexStore = CodexSessionStore()
        let opencodeDiscovery = OpenCodeSessionDiscovery()
        let opencodeDetector = OpenCodeActivityDetector()
        let opencodeStore = OpenCodeSessionStore()
        let piDiscovery = PiSessionDiscovery()
        let piDetector = PiActivityDetector()
        let piStore = PiSessionStore()

        let enabledAssistants = ContentView.loadEnabledAssistants()
        let registry = CodingAssistantRegistry()
        if enabledAssistants.contains(.claude) {
            registry.register(.claude, discovery: claudeDiscovery, detector: claudeDetector, store: claudeStore)
        }
        if enabledAssistants.contains(.gemini) {
            registry.register(.gemini, discovery: geminiDiscovery, detector: geminiDetector, store: geminiStore)
        }
        if enabledAssistants.contains(.codex) {
            registry.register(.codex, discovery: codexDiscovery, detector: codexDetector, store: codexStore)
        }
        if enabledAssistants.contains(.opencode) {
            registry.register(.opencode, discovery: opencodeDiscovery, detector: opencodeDetector, store: opencodeStore)
        }
        if enabledAssistants.contains(.pi) {
            registry.register(.pi, discovery: piDiscovery, detector: piDetector, store: piStore)
        }

        let discovery = CompositeSessionDiscovery(registry: registry)
        let activityDetector = CompositeActivityDetector(registry: registry, defaultDetector: claudeDetector)

        let coordination = CoordinationStore()
        let settings = SettingsStore()
        let remoteRegistry = RemoteSessionRegistry(
            pendingKillsPath: (NSHomeDirectory() as NSString).appendingPathComponent(".kanban-code/pending-remote-kills.json"))
        let tmux = RoutingTmuxAdapter(local: TmuxAdapter(), registry: remoteRegistry)
        let machinePort = MachinePortRouter(
            boxd: BoxdCliAdapter(),
            ssh: SshHostPort(machines: { (try? await settings.read())?.boxd?.sshMachines ?? [] })
        )
        let supervisor = BoxdMachineSupervisor(
            boxd: machinePort,
            registry: remoteRegistry,
            settingsProvider: { (try? await settings.read())?.boxd ?? BoxdSettings() },
            cliBundlePath: AppServices.cliBundlePath,
            appVersion: AppServices.appVersion
        )
        AppServices.tmux = tmux
        AppServices.remoteRegistry = remoteRegistry
        AppServices.boxdSupervisor = supervisor

        let effectHandler = EffectHandler(
            coordinationStore: coordination,
            tmuxAdapter: tmux,
            setClipboardImage: { data in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(data, forType: .png)
            },
            notifier: MacOSNotificationClient(),
            remoteMachines: supervisor
        )

        let boardStore = BoardStore(
            effectHandler: effectHandler,
            discovery: discovery,
            coordinationStore: coordination,
            activityDetector: activityDetector,
            settingsStore: settings,
            ghAdapter: GhCliAdapter(),
            worktreeAdapter: GitWorktreeAdapter(),
            tmuxAdapter: tmux
        )

        let orch = BackgroundOrchestrator(
            discovery: discovery,
            coordinationStore: coordination,
            activityDetector: activityDetector,
            tmux: tmux,
            prTracker: GhCliAdapter(),
            registry: registry
        )

        let launch = LaunchSession(tmux: tmux)

        orch.setDispatch { [weak boardStore] action in
            boardStore?.dispatch(action)
        }
        AppServices.pauseMachine = { [weak boardStore] cardId in
            boardStore?.dispatch(.stopRemoteMachine(cardId: cardId, reason: .manual))
        }
        AppServices.destroyMachine = { [weak boardStore] cardId in
            boardStore?.dispatch(.showDialog(.confirmDestroyMachine(cardId: cardId)))
        }
        Task { [weak boardStore] in
            await supervisor.setDispatch { action in
                boardStore?.dispatch(action)
            }
            await supervisor.setProxyRunner { invocation in
                await AppServices.runProxiedCommand(invocation)
            }
            await supervisor.setBusyCheck { machineName in
                await MainActor.run {
                    guard let boardStore else { return false }
                    let state = boardStore.state
                    return state.cardIds(onMachine: machineName).contains { cardId in
                        guard let sessionId = state.links[cardId]?.sessionLink?.sessionId else { return false }
                        return state.activityMap[sessionId] == .activelyWorking
                    }
                }
            }
            await supervisor.setLinksProvider {
                await MainActor.run { boardStore.map { Array($0.state.links.values) } ?? [] }
            }
        }


        // Restore persisted detail expansion and card selection before first render
        // to avoid flicker. @AppStorage values are available synchronously.
        let persistedExpanded = UserDefaults.standard.bool(forKey: "detailExpanded")
        let persistedCardId = UserDefaults.standard.string(forKey: "selectedCardId") ?? ""
        if persistedExpanded {
            boardStore.dispatch(.setDetailExpanded(true))
        }
        if !persistedCardId.isEmpty {
            boardStore.dispatch(.selectCard(cardId: persistedCardId))
        }

        let engine = MasterEngine(
            store: boardStore,
            settingsStore: settings,
            launcher: launch,
            tmux: tmux,
            boxdSupervisor: supervisor,
            registry: registry,
            platform: Self.platform()
        )
        engine.platform.discoverBranches = { [weak boardStore] cardId in
            guard let boardStore else { return }
            boardStore.dispatch(.setBusy(cardId: cardId, busy: true))
            if let updatedLink = await orch.discoverBranchesForCard(cardId: cardId) {
                boardStore.dispatch(.createManualTask(updatedLink))
            }
            await boardStore.reconcile()
            boardStore.dispatch(.setBusy(cardId: cardId, busy: false))
        }
        // The machine identity is on the board before the first reconcile,
        // so every card this Mac stamps carries it.
        let identity = MachineIdentityStore().loadOrCreate(defaultName: RemoteControlServer.defaultHostName)
        boardStore.dispatch(.localMachineLoaded(identity))
        boardStore.dispatch(.knownMachineNamesLoaded(KnownMachinesStore().read()))
        let peerSync = PeerSync(identity: identity, peers: Self.readPeers()) { [weak boardStore] action in
            await MainActor.run { boardStore?.dispatch(action) }
        }
        engine.peerSync = peerSync
        engine.installForeignCardHandler()
        // A peer this Mac dials that has no entry for it gets a peer token
        // from this Mac's Remote Control devices (pairing on one side).
        let tokenIssuer = PeerTokenIssuer(devices: RemoteDeviceStore(), settings: SettingsStore())
        peerSync.control.setTokenIssuer { peer, machine in await tokenIssuer.issue(for: peer, machine: machine) }
        Task.detached {
            // A peer that dialed in with a token this Mac issued, and had no
            // entry here, is saved with the token it gave for itself.
            await peerSync.onEntryCreated { entry in
                guard (try? await SettingsStore().savePairedPeer(entry)) == true else { return }
                await MainActor.run { NotificationCenter.default.post(name: .kanbanCodeSettingsChanged, object: nil) }
            }
            // What a control connection taught about a peer (its machine id,
            // its addresses) is saved, so the next start knows it.
            await peerSync.onEntryLearned { peerId, machineId, hints in
                guard (try? await SettingsStore().learnPeer(peerId: peerId, machineId: machineId, hints: hints)) == true else { return }
                await MainActor.run { NotificationCenter.default.post(name: .kanbanCodeSettingsChanged, object: nil) }
            }
            await peerSync.run()
        }
        // A quit closes the control connections with its reason, not as a
        // dropped network.
        let machineName = identity.name
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            peerSync.control.stop(reason: "\(machineName) quit")
            Thread.sleep(forTimeInterval: 0.2)
        }
        Self.closeControlOnTerminateSignal(peerSync.control, reason: "\(machineName) quit")
        Task { await engine.runOwnershipLoop() }
        let mirror = PeerTranscriptMirror(engine: engine)
        Task { await mirror.run() }
        Task { await engine.runConversationWatcher() }
        WindowSnapshots.start()
        NotificationCenter.default.addObserver(forName: .kanbanCodeSettingsChanged, object: nil, queue: .main) { _ in
            let peers = Self.readPeers()
            Task { await peerSync.setPeers(peers) }
        }
        NotificationCenter.default.addObserver(forName: .kanbanCodeProjectRelocated, object: nil, queue: .main) { [weak boardStore] note in
            guard let oldPath = note.userInfo?["oldPath"] as? String,
                  let newPath = note.userInfo?["newPath"] as? String else { return }
            MainActor.assumeIsolated { boardStore?.dispatch(.projectRelocated(oldPath: oldPath, newPath: newPath)) }
        }
        let agentSync = AgentSyncEngine(identity: identity, peers: { [peerSync] in await peerSync.syncPeers() },
                                        transport: PeerControlSyncTransport(peerSync: peerSync))
        Task.detached { await agentSync.run() }
        // A peer's control connection says when its agent setup or its
        // attention requests changed.
        Task.detached { [weak engine] in
            await peerSync.onPeerChange { machineId, change in
                switch change.what {
                case .sync: await agentSync.poke(machineId: machineId, what: change.detail)
                case .attention: await MainActor.run { engine?.pokeAttentionPeerSync() }
                case .links: break
                }
            }
        }
        let vault = VaultService(
            kanbanHome: NSHomeDirectory() + "/.kanban-code",
            keys: KeychainVaultKeyProvider(),
            machine: identity.name,
            approvals: StoreVaultApprovals(store: boardStore),
            cardTitle: { [weak boardStore] id in await MainActor.run { boardStore?.vaultCardTitle(id) } },
            cardPrompts: { [weak boardStore] id in
                guard let link = await MainActor.run(body: { boardStore?.vaultCardLink(id) }) else { return nil }
                return CardPromptReader.read(link: link, kanbanHome: NSHomeDirectory() + "/.kanban-code")
            },
            cardFamily: { [weak boardStore] id in await MainActor.run { boardStore?.vaultCardFamily(id) ?? [] } },
            cardSessions: { [weak boardStore] in await MainActor.run { boardStore?.vaultCardSessions() ?? [:] } },
            peers: { peerSync.endpoints.all() },
            deviceApprovals: (MacVaultDevice.approvals, MacVaultDevice.deviceName)
        )
        engine.cardSessionEnvironment = { [vault] cardId in await vault.sessionEnvironment(cardId: cardId) }
        engine.cardTokenOwner = { [vault] token in await vault.cardTokens.issuedCard(of: token) }
        engine.cardHasToken = { [vault] cardId in await vault.cardTokens.hasToken(cardId: cardId) }
        engine.vaultUnsealed = { [vault] id, unsealed in await vault.broker.deliver(id: id, unsealed: unsealed) }
        Task { await vault.start() }

        // Decisions agents wait on: Mac notification, then the phone.
        let notifications = Self.readNotificationSettings()
        let presence = MacPresenceMonitor.shared
        presence.start()
        Task { @MainActor [weak boardStore] in
            guard let boardStore else { return }
            await presence.follow(store: boardStore)
        }
        let attentionCenter = AttentionCenter(
            settings: notifications.attentionPolicy,
            mac: DockAttentionNotifier(MacAttentionNotificationClient()),
            phone: notifications.phoneSender,
            localPresence: { presence.snapshot() },
            cardName: { [weak boardStore] id in
                await MainActor.run { id.flatMap { boardStore?.state.links[$0]?.displayTitle } }
            },
            localMachineId: { identity.id },
            stateFile: NSHomeDirectory() + "/.kanban-code/attention-deliveries.json")
        engine.attentionCenter = attentionCenter
        Task { await effectHandler.setAttentionDelivery(attentionCenter) }
        orch.onAttentionHook = { [weak engine] event in
            await MainActor.run { engine?.handleAttentionHook(event) }
        }
        Task { await attentionCenter.start() }
        Task { await engine.runAttentionMonitor() }
        Task { await engine.runAttentionPeerSync(presence: { presence.snapshot() }) }
        NotificationCenter.default.addObserver(forName: .kanbanCodeSettingsChanged, object: nil, queue: .main) { _ in
            let notifications = Self.readNotificationSettings()
            Task { await attentionCenter.configure(settings: notifications.attentionPolicy, phone: notifications.phoneSender) }
        }
        AppServices.resolveAttention = { [weak engine] id, resolution, unsealed, noteFollows in
            guard let engine else { return "Kanban Code is still starting." }
            do {
                try await engine.resolveAttention(id: id, resolution: resolution, by: MacVaultDevice.deviceName, unsealed: unsealed,
                                                  noteFollows: noteFollows)
                return nil
            } catch {
                KanbanCodeLog.warn("attention", "Resolving \(id) from the Mac failed: \(error)")
                return (error as? RemoteHostError)?.message ?? error.localizedDescription
            }
        }
        AppServices.noteAttention = { [weak engine] id, note, typing in
            guard let engine else { return "Kanban Code is still starting." }
            do {
                try await engine.noteAttention(id: id, note: note, typing: typing)
                return nil
            } catch {
                KanbanCodeLog.warn("attention", "The note for \(id) from the Mac was not taken: \(error)")
                return (error as? RemoteHostError)?.message ?? error.localizedDescription
            }
        }
        AppServices.answerCard = { [weak engine] cardId, answer in
            guard let engine else { return false }
            do {
                return try await engine.answerOpenRequest(cardId: cardId, answer: answer, by: "mac")
            } catch {
                KanbanCodeLog.warn("attention", "Answering card \(cardId) from the chat failed: \(error)")
                return false
            }
        }
        let scrubber = SecretScrubber(vault: vault, machine: identity.name) { peerSync.endpoints.all() }
        Task.detached(priority: .utility) { await scrubber.runSchedule() }
        RemoteControlController.shared.scrubber = scrubber
        RemoteControlController.shared.attach(
            engine: engine,
            peerServer: BoardPeerLinksServer(store: boardStore, peerSync: peerSync),
            syncEngine: agentSync,
            vault: vault,
            settingsStore: settings
        )

        self.store = boardStore
        self.orchestrator = orch
        self.settingsStore = settings
        self.assistantRegistry = registry
        self.launcher = launch
        self.tmuxAdapter = tmux
        self.boxdSupervisor = supervisor
        self.engine = engine
        self.peerSync = peerSync
        self.agentSync = agentSync
        self.vault = vault
        self.scrubber = scrubber
        self.transcriptMirror = mirror
        self.attentionCenter = attentionCenter
        KanbanCodeLog.info("app", "services composed machine=\(identity.name) (\(identity.id))")
    }

    /// Settings > Notifications, read straight from the file.
    static func readNotificationSettings() -> NotificationSettings {
        let path = NSHomeDirectory() + "/.kanban-code/settings.json"
        let settings = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        return settings?.notifications ?? NotificationSettings()
    }

    /// Settings > Peers, read straight from the file.
    /// Keeps the SIGTERM source alive.
    private nonisolated(unsafe) static var terminateSignal: (any DispatchSourceSignal)?

    /// `pkill -TERM` (an install, launchd at shutdown) ends the app without
    /// `willTerminate`: the peers saw "connection reset by peer", not a
    /// quit. The control connections close with `reason` first, then the
    /// signal ends the app as it always did. Off the main queue, so a hung
    /// main thread does not keep the signal from ending the app.
    private nonisolated static func closeControlOnTerminateSignal(_ control: PeerControl, reason: String) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            KanbanCodeLog.info("quit", "SIGTERM: closing the peer control connections")
            control.stop(reason: reason)
            Thread.sleep(forTimeInterval: 0.2)
            signal(SIGTERM, SIG_DFL)
            kill(getpid(), SIGTERM)
        }
        source.resume()
        terminateSignal = source
    }

    private static func readPeers() -> [PeerConfig] {
        let path = NSHomeDirectory() + "/.kanban-code/settings.json"
        let settings = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        return settings?.peers ?? []
    }

    /// What the master engine needs from the Mac: the clipboard, the remote
    /// terminals of boxd and ssh machines, and the defaults of the launch
    /// dialogs for launches from the remote API.
    private static func platform() -> MasterPlatform {
        var platform = MasterPlatform()
        platform.setClipboardImage = { data in
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(data, forType: .png)
            }
        }
        platform.expectRemoteSession = { AppServices.expectRemoteSession($0) }
        platform.clearRemoteSessionReady = { AppServices.clearRemoteSessionReady($0) }
        platform.markRemoteSessionReady = { AppServices.markRemoteSessionReady($0, machine: $1) }
        platform.unassignRemoteSession = { AppServices.remoteRegistry?.unassign(sessionName: $0) }
        platform.machineForSession = { AppServices.machine(forSession: $0) }
        platform.remoteMachineChoice = { machine, projectPath in
            let options = AppComposition.shared.remoteLaunchOptions()
            return RemoteLaunchOptions.remoteMachineChoice(machine, options: options, projectPath: projectPath)
        }
        platform.defaultAssistant = {
            // The assistant the New Task dialog last used.
            let last = UserDefaults.standard.string(forKey: "selectedAssistant").flatMap(CodingAssistant.init(rawValue:))
            return last.flatMap { ContentView.loadEnabledAssistants().contains($0) ? $0 : nil } ?? .claude
        }
        platform.skipPermissions = { ContentView.remoteSkipPermissions }
        platform.revealCard = { cardId in
            NotificationCenter.default.post(name: .kanbanCodeSelectCard, object: nil, userInfo: ["cardId": cardId])
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
        }
        platform.terminalCommand = { session in AppServices.terminalCommand(forSession: session) }
        platform.peerTerminalCommand = { machineId, cardId, session in
            AppServices.peerTerminalCommand(machineId: machineId, cardId: cardId, session: session)
        }
        platform.clonesMissingProjects = false
        platform.cliScript = AppServices.cliBundlePath.map { "\($0)/dist/kanban.js" }
        platform.nodePath = AppServices.findNode()
        return platform
    }

    /// The launch options of a remote API launch: the board's remote mode
    /// and machines, no card.
    func remoteLaunchOptions() -> RemoteLaunchOptions {
        RemoteLaunchOptions(
            mode: store.state.remoteMode,
            mutagen: store.state.globalRemoteSettings,
            boxd: store.state.remoteMode.runsOnMachines ? (store.state.boxdSettings ?? BoxdSettings()) : nil,
            availableMachines: AppServices.boxdMachineNames,
            boxdAvailable: AppServices.boxdAvailable,
            machines: store.state.machineChoices
        )
    }
}
