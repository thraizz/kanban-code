import Foundation
import Observation
import KanbanCodeRemoteKit
#if DEBUG && canImport(QuartzCore)
import QuartzCore
#endif

// MARK: - Dialog State

/// Which confirmation dialog is active. Lives in AppState so dialogs survive
/// view recreation (e.g., when a card moves between kanban columns).
public enum DialogState: Equatable, Sendable {
    case none
    case confirmDelete(cardId: String)
    case confirmArchive(cardId: String)
    case confirmFork(cardId: String)
    case confirmCheckpoint(cardId: String, turnIndex: Int, turnLineNumber: Int)
    /// `status` is nil when the worktree could not be inspected (e.g. it lives on a remote).
    case confirmWorktreeCleanup(cardId: String, status: WorktreeCleanupStatus? = nil)
    case confirmMoveToProject(cardId: String, projectPath: String, projectName: String)
    case confirmMoveToFolder(cardId: String, folderPath: String, parentProjectPath: String, displayName: String)
    case confirmMigration(cardId: String, targetAssistant: CodingAssistant, recentTurnLimit: Int?)
    case confirmTrimSession(cardId: String)
    case remoteWorktreeCleanup(cardId: String, remotePath: String, localPath: String, errorMessage: String)
    /// Archive a card that has a boxd machine: the machine is destroyed too.
    case confirmArchiveWithMachine(cardId: String)
    /// Destroy the boxd machine of a card and keep the card.
    case confirmDestroyMachine(cardId: String)
    /// Delete every card a lane shows. The ids are taken when the dialog
    /// opens, so the count it names is what gets deleted.
    case confirmDeleteColumn(column: KanbanCodeColumn, cardIds: [String])
}

// MARK: - AppState

/// A card another master owns, as its owner reports it.
public struct PeerCardState: Sendable, Equatable {
    public var isLive: Bool
    public var isBusy: Bool
    /// Its queue, oldest first; rush's queued messages have `agtop-` ids (see `RemoteBoardMapper.rushPromptId`).
    public var queue: [QueuedPrompt]
    /// A start in flight or failed there, or a move away from there.
    public var status: RemoteSessionStatus?
    /// Its conversations as the owner has them, most recent first.
    public var conversations: [RemoteConversation]
    /// Its assistant stopped on a usage limit, as the owner reports it.
    public var usageLimit: RemoteUsageLimit?

    public init(isLive: Bool, isBusy: Bool, queue: [QueuedPrompt] = [], status: RemoteSessionStatus? = nil,
                conversations: [RemoteConversation] = [], usageLimit: RemoteUsageLimit? = nil) {
        self.isLive = isLive
        self.isBusy = isBusy
        self.queue = queue
        self.status = status
        self.conversations = conversations
        self.usageLimit = usageLimit
    }
}

/// Which drawer (if any) is currently open.
public enum Drawer: Equatable, Sendable {
    case none
    case card(String)
}

/// Single source of truth for the entire board.
/// All mutations go through the Reducer — no direct writes.
/// What a banner is telling you. Everything used to go out as an error, so a
/// copied-to-clipboard confirmation arrived wearing a warning triangle.
public enum NoticeKind: String, Sendable, Equatable, Codable {
    case success
    case warning
    case error
}

public struct Notice: Sendable, Equatable {
    public let message: String
    public let kind: NoticeKind

    public init(_ message: String, kind: NoticeKind = .error) {
        self.message = message
        self.kind = kind
    }
}

/// @Observable gives SwiftUI fine-grained per-property tracking:
/// views reading `state.cards` only re-render when `cards` changes,
/// not when `state.notice` or other unrelated fields change.
@Observable
public final class AppState: @unchecked Sendable {
    public var links: [String: Link] = [:] { didSet { cardInputsVersion &+= 1 } }  // cardId → Link
    public var sessions: [String: Session] = [:] { didSet { cardInputsVersion &+= 1 } }  // sessionId → Session
    public var activityMap: [String: ActivityState] = [:] { didSet { cardInputsVersion &+= 1 } }  // sessionId → activity
    /// Sessions with a `/goal` they have not reached, among cards with a
    /// pull request: those cards are not done when it merges.
    public var openGoalSessions: Set<String> = []
    /// sessionId → model the session is running now, e.g. "opus". Polled from
    /// Claude's statusline rather than derived from the card, so an in-session
    /// `/model` switch shows up.
    public var sessionModels: [String: String] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// cardId → memory of the processes under its terminals, rounded so a
    /// scan that barely moves does not rebuild the cards.
    public var cardMemory: [String: CardMemory] = [:] { didSet { cardInputsVersion &+= 1 } }
    public var tmuxSessions: Set<String> = []                  // live tmux names
    /// Claude Code processes running on this Mac, by session id, from
    /// `~/.claude/sessions`. A card whose session has no live tmux session
    /// here runs in a terminal outside Kanban Code.
    public var claudeProcesses: [String: ClaudeLiveSession] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// Messages queued in each live rush host, by session name; hosts with
    /// an empty queue are left out.
    public var rushQueues: [String: [String]] = [:]
    /// What each blocked rush host waits on, by session name.
    public var rushNeeds: [String: String] = [:]
    /// The usage limit each rush host's assistant stopped on, by session
    /// name, while it holds.
    public var rushLimits: [String: RemoteUsageLimit] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// What each card's chat composer offers after `/`, as last read from
    /// the master that owns the card.
    public var slashCommands: [String: [RemoteSlashCommand]] = [:]
    /// Prompts sent from a card's chat that never reached its session, by
    /// card, oldest first.
    public var failedPrompts: [String: [FailedPrompt]] = [:]
    /// Each card's conversations (docs/conversations.md), most recent
    /// first, archived ones included: from the card's log here, or from the
    /// copy of its owner's.
    public var conversations: [String: [RemoteConversation]] = [:]
    /// The conversation each card's chat shows; a card not in it shows Main.
    public var openConversations: [String: String] = [:]
    /// Conversation messages sent from this app that the conversation's
    /// log does not show yet, per card: the view shows them faded.
    public var conversationOutbox: [String: [QueuedPrompt]] = [:]

    /// The sidebar highlights a card's row only while its Main chat shows;
    /// with one of its conversations open, only that conversation's row is.
    public func highlightsCardRow(_ cardId: String) -> Bool {
        selectedCardId == cardId && openConversations[cardId] == nil
    }
    /// Single source of truth for which drawer is open. Only ONE thing can be
    /// selected at a time; the type system enforces that invariant. The legacy
    /// `selectedCardId` field is kept as a computed accessor over this enum.
    public var openDrawer: Drawer = .none { didSet { cardInputsVersion &+= 1 } }
    public var selectedProjectPath: String? { didSet { cardInputsVersion &+= 1 } }
    public var paletteOpen: Bool = false
    public var detailExpanded: Bool = false
    public var promptEditorFocused: Bool = false
    /// The banner over the board. Every one shown is written to the app log
    /// too, since it is gone from the screen a few seconds later.
    public var notice: Notice? {
        didSet {
            guard let notice, notice != oldValue else { return }
            switch notice.kind {
            case .error: KanbanCodeLog.warn("notice", "error shown: \(notice.message)")
            default: KanbanCodeLog.info("notice", "\(notice.kind) shown: \(notice.message)")
            }
        }
    }
    public var isLoading: Bool = false
    public var lastRefresh: Date?

    /// Configured projects (refreshed from settings on each reconciliation).
    public var configuredProjects: [Project] = []
    /// Cached excluded paths for global view.
    public var excludedPaths: [String] = [] {
        didSet {
            cardInputsVersion &+= 1
            if excludedPaths != oldValue { pathExclusion = PathExclusion(excludedPaths) }
        }
    }
    /// `excludedPaths`, compiled.
    public private(set) var pathExclusion: PathExclusion = .none
    /// Rules that hide discovered sessions by their prompt, on every view.
    public var sessionExclusion = SessionExclusion() { didSet { cardInputsVersion &+= 1 } }
    /// Project paths discovered from sessions but not yet configured.
    public var discoveredProjectPaths: [String] = []

    /// Last time GitHub issues were fetched.
    public var lastGitHubRefresh: Date?
    /// Whether a GitHub issue refresh is currently running.
    public var isRefreshingBacklog = false

    /// Repo paths currently affected by GitHub API rate limiting.
    public var rateLimitedRepos: Set<String> = [] { didSet { cardInputsVersion &+= 1 } }

    /// Session IDs that were deliberately deleted by the user.
    /// Prevents the reconciler from recreating cards for these sessions.
    public var deletedSessionIds: Set<String> = []

    /// Card IDs that were deliberately deleted by the user.
    /// Prevents the reconciler from re-adding them during in-flight reconciliation.
    public var deletedCardIds: Set<String> = []

    /// Cards with an async operation in progress (terminal creating, worktree cleanup, PR discovery).
    /// Transient — not persisted. Used to show a spinner on the card.
    public var busyCards: Set<String> = [] { didSet { cardInputsVersion &+= 1 } }

    /// Global remote execution settings (from Settings.remote).
    public var globalRemoteSettings: RemoteSettings?

    /// Which remote backend a "Run remotely" launch uses.
    public var remoteMode: RemoteMode = .ssh

    /// Settings of the boxd remote mode (from Settings.boxd).
    public var boxdSettings: BoxdSettings?

    /// True when the card runs on a disposable boxd machine. An ssh machine
    /// is also recorded with mode `.boxd`, but it is never destroyed or stopped.
    public func runsOnDisposableMachine(_ cardId: String) -> Bool {
        guard let remote = links[cardId]?.remote, remote.mode == .boxd else { return false }
        return boxdSettings?.sshMachine(named: remote.machineName) == nil
    }

    /// Live state of every boxd machine the app knows, by machine name.
    /// Transient: the supervisor reports it, nothing persists it.
    public var remoteMachineStates: [String: RemoteMachineState] = [:] { didSet { cardInputsVersion &+= 1 } }

    /// What the last start of each card (launch, resume, move between
    /// masters) reported, by card id: its step, the transcript copy of a
    /// move, or why it failed. Transient; read through `KanbanCodeCard.sessionStatus`.
    public var cardStarts: [String: CardStartReport] = [:] { didSet { cardInputsVersion &+= 1 } }

    /// The step of the launch or resume of a card in flight.
    public func launchStep(_ cardId: String) -> String? {
        if case .step(let step) = cardStarts[cardId] { return step }
        return nil
    }

    /// Why the last launch or resume of a card failed ("Resume failed: …"),
    /// until the next one starts.
    public func startFailure(_ cardId: String) -> String? {
        if case .failed(let why) = cardStarts[cardId] { return why }
        return nil
    }

    /// Cards that keep their tmux session on `machineName`.
    public func cardIds(onMachine machineName: String) -> [String] {
        links.values
            .filter { $0.remote?.machineName == machineName }
            .map(\.id)
            .sorted()
    }

    /// Active confirmation dialog — global so it survives view recreation.
    public var activeDialog: DialogState = .none

    // MARK: - Peer sync

    /// This master's machine id (`~/.kanban-code/machine.json`). Cards whose
    /// `ownerMachine` is nil or equal to it run here.
    public var localMachineId: String = "" { didSet { cardInputsVersion &+= 1 } }
    /// This master's display name.
    public var localMachineName: String = ""
    /// This master runs all the time (`kanban-code-server`).
    public var localMachineAlwaysOn = false
    /// GitHub repository ("host/owner/name") of the project paths peers'
    /// cards use, for pull request lookups of paths with no checkout here.
    public var peerRepoSlugs: [String: String] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// Repository ("host/owner/name") of each configured project here, so
    /// a card another master runs shows under the project here that checks
    /// out the same repository.
    public var localProjectSlugs: [String: String] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// Live state of every configured peer, by `PeerConfig.id`.
    public var peerStatuses: [String: PeerStatus] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// The last name each peer master reported, by machine id, kept across
    /// launches (`KnownMachinesStore`), so a card on a peer that is not
    /// connected still shows its name.
    public var knownMachineNames: [String: String] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// Local copies of the transcripts of cards other masters own, by
    /// session id; the cards read their chat from here.
    public var peerTranscriptPaths: [String: String] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// Cards other masters own, as their owners report them: live, in a
    /// turn, and what waits in their queue (rush's included).
    public var peerCards: [String: PeerCardState] = [:] { didSet { cardInputsVersion &+= 1 } }
    /// Deleted cards, by id, kept for `LinkSync.tombstoneLifetime` so the
    /// deletion reaches every peer and wins over older edits.
    @ObservationIgnored public var tombstones: [String: Link] = [:]
    /// Lamport clock: ahead of every stamp this machine wrote or saw.
    @ObservationIgnored public var syncClock: Int = 0
    /// Change counter served to peers as the `since` cursor; restarts with
    /// the process, which `syncEpoch` tells them.
    @ObservationIgnored public var syncSeq: Int = 0
    @ObservationIgnored public var syncEpoch: String = KSUID.generate(prefix: "epoch")
    /// `syncSeq` of the last change of each card or tombstone.
    @ObservationIgnored public var linkSeqs: [String: Int] = [:]
    /// Cards this master runs that are off its board (`LinkSync.isServed` is
    /// false) but still go out to peers: they left the board since this
    /// master started, or a peer's page still shows them on its board. The
    /// version that takes a card off the board must reach the peers, or
    /// their copy stays on their board for good.
    @ObservationIgnored public var leftBoard: Set<String> = []

    // MARK: - Legacy selected* accessors (shim over `openDrawer`)
    // This preserves the original API so existing views/tests keep working while
    // the single-source-of-truth invariant is enforced by `openDrawer`.

    public var selectedCardId: String? {
        get {
            if case .card(let id) = openDrawer { return id }
            return nil
        }
        set {
            if let id = newValue { openDrawer = .card(id) }
            else if case .card = openDrawer { openDrawer = .none }
        }
    }

    /// Decisions agents wait on (questions, plans, permissions, vault
    /// releases), by id. Open ones plus the recently resolved, which stay a
    /// short while so every device learns they were resolved.
    public var attentionRequests: [String: AttentionRequest] = [:]

    /// Open attention requests, oldest first.
    public var openAttentionRequests: [AttentionRequest] {
        attentionRequests.values.filter(\.isOpen).sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: - Derived

    /// Cached cards array — rebuilt by BoardStore after each dispatch.
    public internal(set) var cards: [KanbanCodeCard] = []

    /// The currently selected card — independently tracked so CardDetailView
    /// only re-renders when the selected card's data actually changes.
    public internal(set) var selectedCard: KanbanCodeCard?

    /// Cards visible after project filtering — cached for independent observation.
    public internal(set) var filteredCards: [KanbanCodeCard] = []

    /// Pre-computed cards per column — each column is independently tracked by @Observable,
    /// so only columns with actual changes trigger SwiftUI re-renders.
    public internal(set) var cardsByColumn: [KanbanCodeColumn: [KanbanCodeCard]] = [:]

    /// `cardsByColumn` without pinned cards, as the lanes show them. Cached so
    /// a lane receives the same array (and storage) until its cards change.
    public internal(set) var unpinnedCardsByColumn: [KanbanCodeColumn: [KanbanCodeCard]] = [:]

    /// Visible columns — cached for independent observation.
    public internal(set) var visibleColumns: [KanbanCodeColumn] = []

    /// Cards presented above the normal lanes while retaining their real column.
    public internal(set) var pinnedCards: [KanbanCodeCard] = []

    /// Unarchived subagent cards that pass the project filter, by parent
    /// card id, newest activity first.
    public internal(set) var subagentCardsByParent: [String: [KanbanCodeCard]] = [:]

    /// Subagent cards of `subagentCardsByParent`, by id.
    public internal(set) var subagentCardsById: [String: KanbanCodeCard] = [:]

    /// How many subagent cards descend from each card.
    public internal(set) var descendantCounts: [String: Int] = [:]

    /// Bumped by every change to what `rebuildCards` reads, so a rebuild
    /// with nothing new to show returns at once.
    @ObservationIgnored var cardInputsVersion = 0
    @ObservationIgnored private var builtCardInputsVersion = -1

    /// How many cards that are not archived use each worktree branch,
    /// counted once per change to the board's inputs instead of on every
    /// render.
    public var activeWorktreeBranchCounts: [String: Int] {
        // Read even when the memo answers, so a view using the counts
        // still redraws when the links change.
        let links = self.links
        if let memo = branchCountsMemo, memo.version == cardInputsVersion { return memo.counts }
        var counts: [String: Int] = [:]
        for link in links.values {
            guard !link.manuallyArchived, let branch = link.worktreeLink?.branch else { continue }
            counts[branch, default: 0] += 1
        }
        branchCountsMemo = (cardInputsVersion, counts)
        return counts
    }

    @ObservationIgnored private var branchCountsMemo: (version: Int, counts: [String: Int])?

    /// Project filter answers by card path, valid for `projectFilterMemoKey`.
    @ObservationIgnored private var projectFilterMemo: [String: Bool] = [:]
    @ObservationIgnored private var projectFilterMemoKey: [String]?
    /// The session exclusion rules `filteredCards` was last built with.
    @ObservationIgnored private var filteredSessionExclusion: SessionExclusion?

    /// Rebuild all cached card arrays from current state.
    /// Only assigns when the result differs — prevents unnecessary SwiftUI re-renders.
    /// The configured project here that checks out the repository a peer's
    /// project path does.
    func localProjectPath(forPeerPath path: String) -> String? {
        if localProjectSlugs[path] != nil { return nil }
        guard let slug = peerRepoSlugs[path]?.lowercased() else { return nil }
        return localProjectSlugs.first { $0.value.lowercased() == slug }?.key
    }

    /// The activity of a card another master runs. The owner's busy and
    /// live flags beat this master's hook state, which can trail them, with
    /// one exception: the flags cannot say a question or permission prompt
    /// is waiting, and the hook events of the owner's sessions reach this
    /// master too, so a prompt seen here is kept while the session is live.
    nonisolated static func peerOwnedActivity(
        local: ActivityState?, peer: PeerCardState?, hasLiveTerminal: Bool
    ) -> ActivityState? {
        let isLive = peer?.isLive ?? hasLiveTerminal
        if isLive, local == .awaitingPermission { return .awaitingPermission }
        guard let peer else { return hasLiveTerminal ? .idleWaiting : nil }
        return peer.isBusy ? .activelyWorking : (peer.isLive ? .idleWaiting : nil)
    }

    func rebuildCards() {
        guard cardInputsVersion != builtCardInputsVersion else { return }
        builtCardInputsVersion = cardInputsVersion
        let started = DispatchTime.now().uptimeNanoseconds
        var built = started
        var filtered = started
        defer {
            let now = DispatchTime.now().uptimeNanoseconds
            let total = now - started
            if total > 16_000_000 {
                built = max(built, started)
                filtered = max(filtered, built)
                KanbanCodeLog.info("rebuild-perf", String(
                    format: "rebuildCards %.1fms (build %.1fms, filter %.1fms) cards=%d",
                    Double(total) / 1e6, Double(built - started) / 1e6, Double(filtered - built) / 1e6, cards.count))
            }
        }
        var machines: [String: (name: String, online: Bool)] = [:]
        for status in peerStatuses.values {
            if let machine = status.machine { machines[machine.id] = (machine.name, status.reachable) }
        }
        var outages: [String: PeerOutage?] = [:]
        let newCards = links.values.map { original in
            var link = original
            var owner: CardOwner?
            if let ownerId = link.ownerMachine, !localMachineId.isEmpty, ownerId != localMachineId {
                // Its owner's path means nothing here: show it under the
                // project here with the same repository.
                if let path = link.projectPath, let local = localProjectPath(forPeerPath: path) {
                    link.projectPath = local
                }
                let known = machines[ownerId]
                if outages[ownerId] == nil { outages[ownerId] = .some(peerOutage(ownerMachine: ownerId)) }
                let outage = outages[ownerId] ?? nil
                // The name the peer last reported for this machine id comes
                // before the outage's, which can only guess at a peer that
                // has not answered since launch.
                owner = CardOwner(
                    id: ownerId, name: known?.name ?? knownMachineNames[ownerId] ?? outage?.name ?? ownerId,
                    online: known?.online ?? false, outage: outage)
                // The chat of a card another master runs reads its local copy.
                if let sid = link.sessionLink?.sessionId, let mirrored = peerTranscriptPaths[sid] {
                    link.sessionLink?.sessionPath = mirrored
                }
            }
            let session = link.sessionLink.flatMap { sessions[$0.sessionId] }
            var activity = link.sessionLink.flatMap { activityMap[$0.sessionId] }
            if owner != nil {
                let peer = peerCards[link.id]
                activity = Self.peerOwnedActivity(
                    local: activity, peer: peer,
                    hasLiveTerminal: link.tmuxLink != nil && link.tmuxLink?.isPrimaryDead != true)
                if let peer {
                    // The owner's word on liveness and the queue beats the
                    // synced links, which trail it by a sync round.
                    if link.tmuxLink != nil { link.tmuxLink?.isPrimaryDead = peer.isLive ? nil : true }
                    link.queuedPrompts = peer.queue.isEmpty ? nil : peer.queue
                }
            }
            // The activity of a paused machine is frozen with it; the last
            // hook event may say the assistant was mid-tool.
            if link.remote?.pausedReason != nil, activity == .activelyWorking {
                activity = .idleWaiting
            }
            let rateLimited = link.projectPath.map { rateLimitedRepos.contains($0) } ?? false
            let usageLimit = owner != nil
                ? peerCards[link.id]?.usageLimit
                : link.tmuxLink.flatMap { rushLimits[$0.sessionName] }
            return KanbanCodeCard(
                link: link,
                session: session,
                activityState: activity,
                isBusy: busyCards.contains(link.id),
                isRateLimited: rateLimited,
                liveModel: link.sessionLink.flatMap { sessionModels[$0.sessionId] },
                memory: cardMemory[link.id],
                owner: owner,
                usageLimit: usageLimit,
                sessionStatus: CardSessionStatus.of(
                    link: link,
                    moving: handoverLine(cardId: link.id),
                    report: cardStarts[link.id],
                    peer: owner != nil ? peerCards[link.id]?.status : nil,
                    machineState: link.remote.flatMap { remoteMachineStates[$0.machineName] },
                    runningElsewhere: owner == nil && !link.isRemote && link.effectiveAssistant == .claude
                        ? link.sessionLink.flatMap { claudeProcesses[$0.sessionId] } : nil)
            )
        }
        let cardsChanged = newCards != cards
        if cardsChanged { cards = newCards }
        built = DispatchTime.now().uptimeNanoseconds

        let newSelected = selectedCardId.flatMap { id in cards.first { $0.id == id } }
        if newSelected != selectedCard { selectedCard = newSelected }

        // Everything below derives from the cards, the project filter and the session exclusion rules.
        let memoKey = [selectedProjectPath ?? ""] + excludedPaths
        guard cardsChanged || memoKey != projectFilterMemoKey || sessionExclusion != filteredSessionExclusion else { return }
        filteredSessionExclusion = sessionExclusion
        if memoKey != projectFilterMemoKey {
            projectFilterMemo = [:]
            projectFilterMemoKey = memoKey
        }
        let newFiltered = cards.filter { card in
            // Exclusion rules match on the prompt, so they are checked per card, outside the path memo.
            // The excluded paths are checked by the project filter below.
            guard card.boardHiddenReason(sessionExclusion: sessionExclusion, pathExclusion: .none) == nil else { return false }
            guard let path = card.link.projectPath ?? card.session?.projectPath else {
                return cardMatchesProjectFilter(card)
            }
            if let known = projectFilterMemo[path] { return known }
            let matches = cardMatchesProjectFilter(card)
            projectFilterMemo[path] = matches
            return matches
        }
        if newFiltered != filteredCards { filteredCards = newFiltered }
        filtered = DispatchTime.now().uptimeNanoseconds

        let newSubagents = Dictionary(grouping: newFiltered.filter {
            $0.link.parentCardId != nil && !$0.link.manuallyArchived
        }) { $0.link.parentCardId! }
        .mapValues { cards in
            cards.sorted {
                let left = $0.link.lastActivity ?? $0.link.updatedAt
                let right = $1.link.lastActivity ?? $1.link.updatedAt
                return left == right ? $0.id < $1.id : left > right
            }
        }
        if newSubagents != subagentCardsByParent {
            subagentCardsByParent = newSubagents
            subagentCardsById = Dictionary(uniqueKeysWithValues: newSubagents.values.flatMap { $0 }.map { ($0.id, $0) })
        }
        let newDescendantCounts = SubagentHierarchy.descendantCounts(in: links)
        if newDescendantCounts != descendantCounts { descendantCounts = newDescendantCounts }

        let newPinned = newFiltered.filter { $0.link.isPinned && $0.link.parentCardId == nil }.sorted {
            switch ($0.link.pinnedSortOrder, $1.link.pinnedSortOrder) {
            case (let a?, let b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let a = $0.link.pinnedAt ?? .distantPast
                let b = $1.link.pinnedAt ?? .distantPast
                if a != b { return a > b }
                return $0.id < $1.id
            }
        }
        if newPinned != pinnedCards { pinnedCards = newPinned }

        // Per-column sorted arrays. Indices are sorted, not the cards: a
        // card is a large value and a sort moves each one many times.
        var indicesByColumn: [KanbanCodeColumn: [Int]] = [:]
        var sortKeys: [(order: Int?, time: Date, id: String)] = []
        sortKeys.reserveCapacity(newFiltered.count)
        for i in newFiltered.indices {
            let link = newFiltered[i].link
            sortKeys.append((link.column.keepsManualOrder ? link.sortOrder : nil, link.lastActivity ?? link.updatedAt, link.id))
            if link.parentCardId == nil { indicesByColumn[link.column, default: []].append(i) }
        }
        var newByColumn: [KanbanCodeColumn: [KanbanCodeCard]] = [:]
        for column in KanbanCodeColumn.allCases {
            let sorted = (indicesByColumn[column] ?? []).sorted { i, j in
                let a = sortKeys[i], b = sortKeys[j]
                switch (a.order, b.order) {
                case (let x?, let y?): return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil):
                    if a.time != b.time { return a.time > b.time }
                    return a.id < b.id
                }
            }
            newByColumn[column] = sorted.map { newFiltered[$0] }
        }
        // Keep the old array of every column whose cards did not change.
        // SwiftUI compares view inputs with `==`, and `Array ==` returns at
        // once for arrays sharing storage; a fresh array instead costs a
        // field-by-field compare of every card in the column on each update.
        var mergedByColumn = newByColumn
        var newUnpinnedByColumn: [KanbanCodeColumn: [KanbanCodeCard]] = [:]
        for (column, columnCards) in newByColumn {
            if let old = cardsByColumn[column], old == columnCards {
                mergedByColumn[column] = old
                if let oldUnpinned = unpinnedCardsByColumn[column] {
                    newUnpinnedByColumn[column] = oldUnpinned
                    continue
                }
            }
            newUnpinnedByColumn[column] = columnCards.filter { !$0.link.isPinned }
        }
        if mergedByColumn != cardsByColumn { cardsByColumn = mergedByColumn }
        if newUnpinnedByColumn != unpinnedCardsByColumn { unpinnedCardsByColumn = newUnpinnedByColumn }

        let alwaysVisible: [KanbanCodeColumn] = [.backlog, .inProgress, .waiting, .inReview, .done]
        var newVisible = alwaysVisible
        if (newByColumn[.allSessions]?.count ?? 0) > 0 { newVisible.append(.allSessions) }
        if newVisible != visibleColumns { visibleColumns = newVisible }
    }

    /// Cards for a specific column (pre-computed, cached).
    public func cards(in column: KanbanCodeColumn) -> [KanbanCodeCard] {
        cardsByColumn[column] ?? []
    }

    /// Lane presentation excludes pinned cards, but their underlying column is unchanged.
    public func unpinnedCards(in column: KanbanCodeColumn) -> [KanbanCodeCard] {
        unpinnedCardsByColumn[column] ?? []
    }

    public func cardCount(in column: KanbanCodeColumn) -> Int {
        cardsByColumn[column]?.count ?? 0
    }

    /// True while a session works on this Mac itself. A card whose session
    /// runs on a boxd machine does not count: its work continues on the
    /// machine while the Mac sleeps, so it must not keep the Mac awake.
    public var hasLocalActiveCards: Bool {
        cards.contains { card in
            card.column == .inProgress && card.link.parentCardId == nil
                && !(card.link.remote?.mode == .boxd && card.link.isRemote)
        }
    }

    private func cardMatchesProjectFilter(_ card: KanbanCodeCard) -> Bool {
        guard let selectedPath = selectedProjectPath else {
            return !isExcludedFromGlobalView(card)
        }
        let cardPath = card.link.projectPath ?? card.session?.projectPath
        guard let cardPath else { return false }
        let normalizedCard = ProjectDiscovery.normalizePath(cardPath)
        let normalizedSelected = ProjectDiscovery.normalizePath(selectedPath)

        // Direct match: card is at or under the selected project
        if normalizedCard == normalizedSelected || normalizedCard.hasPrefix(normalizedSelected + "/") {
            return true
        }

        // Worktree match: card's worktree is at the git root (e.g. repo/.claude/worktrees/name)
        // but the selected project is a subfolder of that repo (monorepo layout).
        // Strip /.claude/worktrees/<name> to get the repo root and check if the selected project is under it.
        if let range = normalizedCard.range(of: "/.claude/worktrees/") {
            let repoRoot = String(normalizedCard[..<range.lowerBound])
            if normalizedSelected == repoRoot || normalizedSelected.hasPrefix(repoRoot + "/") {
                return true
            }
        }

        return false
    }

    public func isExcludedFromGlobalView(_ card: KanbanCodeCard) -> Bool {
        pathExclusion.matches(card.link.projectPath ?? card.session?.projectPath)
    }

    public init() {}
}

// MARK: - Action

/// Exhaustive enum of everything that can happen to the board.
public enum Action: Sendable {
    // UI actions
    case createManualTask(Link)
    case createTerminal(cardId: String)
    case addExtraTerminal(cardId: String, sessionName: String)
    case launchCard(cardId: String, prompt: String, projectPath: String, worktreeName: String?, runRemotely: Bool, commandOverride: String?)
    case resumeCard(cardId: String)
    case moveCard(cardId: String, to: KanbanCodeColumn)
    case renameCard(cardId: String, name: String)
    /// A model's title for a card created without one. Dropped when the card
    /// got a name of its own in the meantime.
    case titleGenerated(cardId: String, name: String)
    /// A model's better title, written from the card's conversation once its
    /// session answered. Replaces an auto title, never a name the user gave.
    case titleRefined(cardId: String, name: String)
    case setCardPinned(cardId: String, isPinned: Bool)
    case setSelfCompactContextThreshold(cardId: String, thresholdTokens: Int?)
    case relinkSession(cardId: String, sessionLink: SessionLink)
    case sessionModelsScanned([String: String])
    /// What the processes under each card's terminals take, by card id.
    case cardMemoryScanned([String: CardMemory])
    /// Stops the card's assistant session to free memory. The card keeps its
    /// session link and column, so a resume picks the conversation up.
    case hibernateCard(cardId: String, reason: HibernationReason)
    case setCardModel(cardId: String, model: String?)
    case archiveCard(cardId: String)
    /// Brings an archived card back to the board.
    case unarchiveCard(cardId: String)
    case deleteCard(cardId: String)
    /// Deletes many cards in one pass: one links.json write and one batch of
    /// file and tmux cleanup, where `deleteCard` per card would rewrite the
    /// whole file once for each.
    case deleteCards(cardIds: [String])
    case selectCard(cardId: String?)
    case setPaletteOpen(Bool)
    case setDetailExpanded(Bool)
    case setPromptEditorFocused(Bool)
    case unlinkFromCard(cardId: String, linkType: LinkType)
    case killTerminal(cardId: String, sessionName: String)
    case cancelLaunch(cardId: String)
    case addBranchToCard(cardId: String, branch: String)
    case addIssueLinkToCard(cardId: String, issueNumber: Int)
    case addPRToCard(cardId: String, prNumber: Int)
    case moveCardToProject(cardId: String, projectPath: String)
    case moveCardToFolder(cardId: String, folderPath: String, parentProjectPath: String)
    case beginMigration(cardId: String)
    case migrateSession(cardId: String, newAssistant: CodingAssistant, newSessionId: String, newSessionPath: String)
    case migrationFailed(cardId: String, error: String)
    case markPRMerged(cardId: String, prNumber: Int)
    case updatePrompt(cardId: String, body: String, imagePaths: [String]?)
    case reorderCard(cardId: String, targetCardId: String, above: Bool)
    case reorderPinnedCard(cardId: String, targetCardId: String?, above: Bool)

    // Queued prompts
    case addQueuedPrompt(cardId: String, prompt: QueuedPrompt, placement: QueuedPromptPlacement)
    case updateQueuedPrompt(cardId: String, promptId: String, body: String, sendAutomatically: Bool)
    case removeQueuedPrompt(cardId: String, promptId: String)
    case sendQueuedPrompt(cardId: String, promptId: String)
    case reorderQueuedPrompts(cardId: String, promptIds: [String])

    // Browser tabs
    case addBrowserTab(cardId: String, tabId: String, url: String)
    case removeBrowserTab(cardId: String, tabId: String)
    case updateBrowserTab(cardId: String, tabId: String, url: String?, title: String?)

    // Async completions
    case launchCompleted(cardId: String, tmuxName: String, sessionLink: SessionLink?, worktreeLink: WorktreeLink?, isRemote: Bool)
    case launchTmuxReady(cardId: String)
    case launchFailed(cardId: String, error: String)
    case resumeCompleted(cardId: String, tmuxName: String, isRemote: Bool)
    case resumeFailed(cardId: String, error: String)
    case terminalCreated(cardId: String, tmuxName: String)
    case terminalFailed(cardId: String, error: String)
    case extraTerminalCreated(cardId: String, sessionName: String)
    case extraTerminalFailed(cardId: String, sessionName: String, error: String)
    case renameTerminalTab(cardId: String, sessionName: String, label: String)
    case reorderTerminalTab(cardId: String, sessionName: String, beforeSession: String?)

    // Background reconciliation
    case reconciled(ReconciliationResult)
    /// Fast tmux liveness pass: clears links whose tmux sessions no longer
    /// exist (e.g. after a reboot) without waiting for a full reconcile.
    case tmuxLivenessScanned(live: Set<String>)
    /// Every live rush host's queue, from the same scan.
    case rushQueuesScanned([String: [String]])
    /// What every blocked rush host waits on, from the same scan.
    case rushNeedsScanned([String: String])
    /// The Claude Code processes running on this Mac (`ClaudeLiveSessions`).
    case claudeProcessesScanned([String: ClaudeLiveSession])
    /// The usage limits of the rush hosts, by session name.
    case rushLimitsScanned([String: RemoteUsageLimit])
    /// The slash commands of a card's chat, read from its owner.
    case slashCommandsLoaded(cardId: String, commands: [RemoteSlashCommand])
    /// One rush host's queue, read after acting on it.
    case rushQueueRead(sessionName: String, queue: [String])
    case gitHubIssuesUpdated(links: [Link])
    case activityChanged([String: ActivityState]) // sessionId → state
    /// Hook-driven update for a few sessions: merged into the activity map,
    /// and only the cards that own those sessions are re-columned. `.stale`
    /// drops the session's entry.
    case sessionActivityChanged([String: ActivityState])

    // Busy state (transient spinners)
    case setBusy(cardId: String, busy: Bool)

    /// A step of a launch or resume in flight. Keeps the launch alive for
    /// the stale-launch timers and shows the step under the spinner.
    case launchProgress(cardId: String, message: String)
    /// How far the transcript copy of a card moving between masters got;
    /// nil once the copy is over.
    case handoverProgress(cardId: String, progress: HandoverProgress?)
    /// What a start of the card reported where it runs: the owner's answer
    /// for a card another master runs, or nil to forget the last report.
    case cardStartReported(cardId: String, report: CardStartReport?)
    /// The peer masters that have not fetched this one's cards lately.

    // Remote machines (boxd)
    /// A card got a machine, or its machine record changed (new cwd, new status).
    case remoteMachineAssigned(cardId: String, remote: RemoteLink)
    /// The supervisor reports the state of a machine.
    case remoteMachineStateChanged(machineName: String, state: RemoteMachineState)
    /// The user or a policy asks to stop the machine of a card.
    case stopRemoteMachine(cardId: String, reason: RemotePausedReason)
    /// The user confirmed the destruction of the machine of a card.
    case destroyRemoteMachine(cardId: String)
    /// The machine no longer exists; every card that used it forgets it.
    case remoteMachineDestroyed(machineName: String)

    // Peer sync
    /// This machine's identity, loaded at startup.
    case localMachineLoaded(MachineIdentity)
    /// The last names of peer masters, by machine id, loaded at startup.
    case knownMachineNamesLoaded([String: String])
    /// A page of cards pulled from the peer with machine id `peer`.
    case peerLinksMerged(peer: String, links: [Link])
    case peerStatusChanged(PeerStatus)
    /// The GitHub repository of each project path a peer's cards use.
    case peerRepoSlugsLoaded(peer: String, slugs: [String: String])
    /// The repository of each configured project here.
    case localProjectSlugsResolved([String: String])
    /// Hands a card this machine owns to `machine`: the card keeps its
    /// state and is marked migrating until that machine adopts it.
    case releaseCardOwnership(cardId: String, to: String)
    /// Takes a card released to this machine. Terminals and machine records
    /// of the old owner are dropped; the session, worktree and project are
    /// replaced when given (their paths differ per machine).
    case adoptCard(cardId: String, sessionLink: SessionLink?, worktreeLink: WorktreeLink?, projectPath: String?)
    /// Copies of other masters' transcripts already on disk, by session id.
    case peerTranscriptCopiesFound(paths: [String: String])
    /// Transcripts of cards other masters own were copied: the copy's
    /// path by session id.
    case peerTranscriptsMirrored(paths: [String: String])
    /// The cards other masters own that are in a turn right now.
    case peerActivityScanned(cards: [String: PeerCardState])
    /// One card another master owns, as its owner just reported it.
    case peerCardRead(cardId: String, state: PeerCardState?)
    /// A card's conversation log was read again.
    case conversationsLoaded(cardId: String, conversations: [RemoteConversation])
    /// Shows a conversation in the card's chat, or Main for nil.
    case openConversation(cardId: String, conversationId: String?)

    // Settings / misc
    case settingsLoaded(projects: [Project], excludedPaths: [String], remote: RemoteSettings?, remoteMode: RemoteMode = .boxd, boxd: BoxdSettings? = nil, sessionExclusion: SessionExclusion = SessionExclusion())
    case setError(String?)
    /// A prompt sent from the card's chat did not reach its session.
    case promptSendFailed(cardId: String, prompt: QueuedPrompt, message: String)
    /// A conversation message left this app; it shows faded until the log has it.
    case conversationMessageSent(cardId: String, prompt: QueuedPrompt)
    /// The log shows these outbox messages now.
    case conversationMessagesDelivered(cardId: String, promptIds: [String])
    /// The chat let go of a failed prompt: sent again, edited or discarded.
    case dismissFailedPrompt(cardId: String, promptId: String)
    /// Same banner as `setError`, but says what kind of news it is.
    case setNotice(String?, kind: NoticeKind)
    case setRateLimitedRepos(Set<String>)
    case setSelectedProject(String?)
    /// A project's folder moved: cards, the selected project and transcripts
    /// filed under the old folder follow it. Settings are already rewritten.
    case projectRelocated(oldPath: String, newPath: String)
    case setLoading(Bool)
    case setIsRefreshingBacklog(Bool)

    // Dialog
    case showDialog(DialogState)
    case dismissDialog

    // Drawer (single source of truth — closes whichever is open)
    case closeDrawer

    // Attention (decisions an agent waits on)
    /// A request is raised, or an open one is updated (same id).
    case attentionRaised(AttentionRequest)
    /// A request is resolved by `by` ("mac", "phone", "session", "timeout").
    /// `note` is what the owner tells the agent with a refused vault
    /// request; `noteUntil` keeps the refusal waiting for one sent next.
    case attentionResolved(id: String, resolution: String?, by: String, note: String? = nil, noteUntil: Date? = nil)
    /// The note of a refusal that waited for one; nil sends it on without.
    case attentionNoted(id: String, note: String?)
    /// The owner is writing the note: the refusal waits until `until`.
    case attentionNoteAwaited(id: String, until: Date)
    /// Resolved requests older than `before` are dropped.
    case attentionPruned(before: Date)
    public enum LinkType: Sendable {
        case pr(number: Int), issue, worktree, tmux
    }
}

/// The queued prompt a send came from, to put back when it can't go out.
public struct PromptRequeue: Sendable, Equatable {
    public var cardId: String
    public var prompt: QueuedPrompt
    public init(cardId: String, prompt: QueuedPrompt) {
        self.cardId = cardId
        self.prompt = prompt
    }
}

public enum QueuedPromptPlacement: Sendable, Equatable {
    case front
    case back
}

/// Bundles the result of a full background reconciliation cycle.
public struct ReconciliationResult: Sendable {
    public let links: [Link]
    public let sessions: [Session]
    public let activityMap: [String: ActivityState]
    public let tmuxSessions: Set<String>
    public let configuredProjects: [Project]
    public let excludedPaths: [String]
    public let discoveredProjectPaths: [String]
    public let globalRemoteSettings: RemoteSettings?
    /// Cards the reconciler merged into another card with the same
    /// session: duplicate id to keeper id.
    public let mergedDuplicates: [String: String]
    /// Sessions discovery left out as headless runs in an excluded folder.
    /// Unclaimed cards still pointing at one are dropped.
    public let excludedHeadlessSessionIds: Set<String>
    /// Sessions with a `/goal` they have not reached (`AppState.openGoalSessions`).
    public let openGoalSessions: Set<String>

    public init(
        links: [Link],
        sessions: [Session],
        activityMap: [String: ActivityState],
        tmuxSessions: Set<String>,
        configuredProjects: [Project] = [],
        excludedPaths: [String] = [],
        discoveredProjectPaths: [String] = [],
        globalRemoteSettings: RemoteSettings? = nil,
        mergedDuplicates: [String: String] = [:],
        excludedHeadlessSessionIds: Set<String> = [],
        openGoalSessions: Set<String> = []
    ) {
        self.mergedDuplicates = mergedDuplicates
        self.excludedHeadlessSessionIds = excludedHeadlessSessionIds
        self.openGoalSessions = openGoalSessions
        self.links = links
        self.sessions = sessions
        self.activityMap = activityMap
        self.tmuxSessions = tmuxSessions
        self.configuredProjects = configuredProjects
        self.excludedPaths = excludedPaths
        self.discoveredProjectPaths = discoveredProjectPaths
        self.globalRemoteSettings = globalRemoteSettings
    }
}

// MARK: - Effect

/// Side effects returned by the reducer. Executed asynchronously by EffectHandler.
public enum Effect: Sendable {
    case persistLinks([Link])
    case upsertLink(Link)
    case removeLink(String) // id
    /// Rewrites the last known names of peer masters (`KnownMachinesStore`).
    case persistKnownMachineNames([String: String])
    /// Rewrites the tombstones kept in links.json.
    case persistTombstones([Link])
    case createTmuxSession(cardId: String, name: String, path: String, isExtra: Bool = false)
    /// A shell session on the machine of the card, in its remote checkout.
    case createRemoteTmuxSession(cardId: String, machineName: String, name: String, path: String, isExtra: Bool = false)
    case killTmuxSession(String) // name
    case killTmuxSessions([String])
    case deleteSessionFile(String) // path
    case cleanupTerminalCache(sessionNames: [String])
    case cleanupBrowserCache(cardId: String)
    case refreshDiscovery
    case updateSessionIndex(sessionId: String, name: String)
    /// Asks a model for a title for the card's prompt.
    case generateTitle(cardId: String, prompt: String)
    /// Asks a model for a better title from the card's conversation, once its
    /// session has answered.
    case refineTitle(cardId: String, sessionPath: String, assistant: CodingAssistant)
    case moveSessionFile(cardId: String, sessionId: String, oldPath: String, newProjectPath: String)
    /// `human` marks a prompt the human wrote himself, for a rush session
    /// that records it.
    /// `requeue` is the card's queued prompt, put back in front of its
    /// queue when the pane runs a bare shell instead of the assistant.
    case sendPromptToTmux(sessionName: String, promptBody: String, assistant: CodingAssistant, human: Bool = false,
                          requeue: PromptRequeue? = nil)
    case sendPromptWithImagesToTmux(sessionName: String, promptBody: String, imagePaths: [String], assistant: CodingAssistant,
                                    human: Bool = false, requeue: PromptRequeue? = nil)
    /// Writes a prompt the human wrote himself to the card's record of them.
    case recordHumanMessage(cardId: String, text: String, at: Date, sessionId: String?)
    case journalQueuedPrompt(cardId: String, prompt: QueuedPrompt, reason: QueuedPromptJournalReason)
    /// Appends to the conversation log of a card this master owns.
    case appendConversationEvents(cardId: String, events: [ConversationEvent])
    case deleteFiles([String])

    // Attention
    /// A new request: notify the Mac and the phone as presence allows.
    case deliverAttention(AttentionRequest)
    /// An open request changed (options, body): refresh what was delivered.
    case updateAttention(AttentionRequest)
    /// A request was resolved: clear it from every device.
    case withdrawAttention(AttentionRequest)

    // Remote machines (boxd)
    /// Stops the machine of a card whose work is over: the tab was closed,
    /// or the card was archived. Cheaper than standby, immune to stray
    /// wake-on-traffic, and the card resumes with a cold start. The reason
    /// tells the card's banner why.
    case stopRemoteMachine(machineName: String, reason: RemotePausedReason)
    case destroyRemoteMachine(machineName: String)

}

// MARK: - Reducer

/// Pure function: (state, action) → (state', effects).
/// No async. No side effects. Fully testable.
public enum Reducer {
    private static func tmuxLinkScore(_ link: Link, sessionName: String, liveTmuxNames: Set<String>) -> Int {
        var score = 0
        if sessionName.contains(link.id) { score += 1000 }
        if link.isLaunching == true { score += 200 }
        if link.manuallyArchived == false { score += 100 }
        if link.column != .allSessions { score += 50 }
        if liveTmuxNames.contains(sessionName) { score += 25 }
        if link.worktreeLink != nil { score += 20 }
        if link.sessionLink != nil { score += 10 }
        return score
    }

    /// Two cards this master runs that name one tmux session: the one that
    /// fits it best keeps it. A card another master runs names a session on
    /// that machine, so it is never compared with the sessions here (and
    /// its owner fields are its owner's to change).
    private static func deduplicatePrimaryTmuxLinks(
        _ links: inout [String: Link], liveTmuxNames: Set<String>, localMachine: String
    ) {
        var idsBySession: [String: [String]] = [:]
        for (id, link) in links {
            guard let sessionName = link.tmuxLink?.sessionName,
                  LinkSync.isOwnedLocally(link, localMachine: localMachine) else { continue }
            idsBySession[sessionName, default: []].append(id)
        }

        for (sessionName, ids) in idsBySession where ids.count > 1 {
            guard let keeperId = ids.max(by: { lhs, rhs in
                guard let left = links[lhs], let right = links[rhs] else { return false }
                let leftScore = tmuxLinkScore(left, sessionName: sessionName, liveTmuxNames: liveTmuxNames)
                let rightScore = tmuxLinkScore(right, sessionName: sessionName, liveTmuxNames: liveTmuxNames)
                if leftScore != rightScore { return leftScore < rightScore }
                return left.updatedAt < right.updatedAt
            }) else { continue }

            for id in ids where id != keeperId {
                guard var link = links[id], link.isLaunching != true else { continue }
                link.tmuxLink = nil
                link.updatedAt = .now
                links[id] = link
                KanbanCodeLog.warn(
                    "store",
                    "Cleared duplicate tmux link \(sessionName) from \(id.prefix(12)); kept \(keeperId.prefix(12))"
                )
            }
        }
    }

    /// True when a card still keeps a tmux session on `machineName`.
    static func machineHasLiveSessions(_ machineName: String, in state: AppState) -> Bool {
        state.links.values.contains { $0.remote?.machineName == machineName && $0.tmuxLink != nil }
    }

    /// Drops the machine record of `link`. When no other card uses the
    /// machine it is destroyed (`destroy`) or paused; a shared machine, for
    /// example one a subagent still runs on, is left alone.
    static func releaseRemoteMachine(of link: inout Link, in state: AppState, destroy: Bool) -> [Effect] {
        guard let remote = link.remote else { return [] }
        link.remote = nil
        link.isRemote = false
        let others = state.cardIds(onMachine: remote.machineName).filter { $0 != link.id }
        guard others.isEmpty else { return [] }
        return destroy
            ? [.destroyRemoteMachine(machineName: remote.machineName)]
            : [.stopRemoteMachine(machineName: remote.machineName, reason: .sessionStopped)]
    }

    /// Takes a card out of the archive. A card in All Sessions goes to the
    /// backlog as a manual placement, which reconciliation keeps: without
    /// it a card whose session ended long ago is sent back to All Sessions
    /// on the next pass. Resuming the card lifts the placement.
    static func unarchive(_ link: inout Link) {
        guard link.manuallyArchived else { return }
        link.manuallyArchived = false
        if link.column == .allSessions {
            link.column = .backlog
            link.manualOverrides.column = true
        }
    }

    public static func reduce(state: inout AppState, action: Action) -> [Effect] {
        reduce(state: state, action: action)
    }

    /// Whether a queued prompt can go out at once instead of waiting for the
    /// card's next Stop: it sends itself, nothing waits ahead of it, and the
    /// card's assistant runs in a live session with no turn going.
    static func shouldSendQueuedPromptNow(_ state: AppState, cardId: String, promptId: String) -> Bool {
        guard let link = state.links[cardId],
              link.isLaunching != true,
              let first = link.queuedPrompts?.first, first.id == promptId, first.sendAutomatically,
              let tmux = link.tmuxLink, tmux.isShellOnly != true, tmux.isPrimaryDead != true,
              state.tmuxSessions.contains(tmux.sessionName),
              let sessionId = link.sessionLink?.sessionId else { return false }
        switch state.activityMap[sessionId] {
        case .needsAttention, .idleWaiting: return true
        default: return false
        }
    }

    /// Runs `action`, stamps what it changed for peer sync, then rebuilds
    /// the cards (a no-op when none of their inputs changed).
    public static func reduce(state: AppState, action: Action) -> [Effect] {
        if case .peerLinksMerged = action {
            let effects = reduceAction(state: state, action: action)
            state.rebuildCards()
            return effects
        }
        let before = state.links
        let effects = reduceAction(state: state, action: action)
        let stamped = stampLocalChanges(state: state, before: before, action: action, effects: effects)
        state.rebuildCards()
        return stamped
    }

    /// Moves cards between columns for the given activity. `only` limits it to
    /// the cards of those sessions. Returns whether any card changed.
    static func applyActivityToColumns(
        _ state: AppState, activityMap: [String: ActivityState], only sessionIds: Set<String>?
    ) -> Bool {
        var changed = false
        let workingParents = SubagentHierarchy.parentsWithWorkingChildren(in: state.links.values)
        for (id, var link) in state.links where link.isLaunching != true && state.isOwnedLocally(link) {
            guard let sessionId = link.sessionLink?.sessionId,
                  sessionIds?.contains(sessionId) ?? true,
                  let activity = activityMap[sessionId] else { continue }
            let hasWorktree = link.worktreeLink?.branch != nil
            let hasLiveSession = link.tmuxLink.map { tmux in
                guard tmux.isShellOnly != true else { return false }
                return tmux.allSessionNames.contains(where: { state.tmuxSessions.contains($0) })
            } ?? false
            let oldColumn = link.column
            UpdateCardColumn.update(
                link: &link, activityState: activity,
                hasWorktree: hasWorktree, hasLiveSession: hasLiveSession,
                hasRunningShell: (state.cardMemory[id]?.runningShells ?? 0) > 0,
                hasOpenGoal: state.openGoalSessions.contains(sessionId),
                hasWorkingChild: workingParents.contains(id))
            if link.column != oldColumn {
                state.links[id] = link
                changed = true
            }
        }
        return changed
    }

    /// Writes a model's title onto the card, remembering where it came from
    /// (so a later refinement may replace it, and a manual name may not be).
    private static func applyGeneratedTitle(
        state: AppState, cardId: String, name: String, source: CardTitleSource
    ) -> [Effect] {
        guard var link = state.links[cardId] else { return [] }
        link.name = name
        link.titleSource = source
        link.updatedAt = .now
        state.links[cardId] = link
        var effects: [Effect] = [.upsertLink(link)]
        if let sessionId = link.sessionLink?.sessionId {
            effects.append(.updateSessionIndex(sessionId: sessionId, name: name))
        }
        return effects
    }

    /// Cards whose session just stopped working and whose title should be
    /// rewritten from the conversation: the first turn that ends after the
    /// card was titled from its prompt alone.
    static func titleRefinementEffects(
        state: AppState, previous: [String: ActivityState], updated: [String: ActivityState]
    ) -> [Effect] {
        var effects: [Effect] = []
        for (sessionId, activity) in updated {
            guard previous[sessionId] == .activelyWorking, activity != .activelyWorking else { continue }
            guard let link = state.links.values.first(where: { $0.sessionLink?.sessionId == sessionId }),
                  TaskTitleGenerator.needsRefinement(link),
                  let path = link.sessionLink?.sessionPath else { continue }
            effects.append(.refineTitle(cardId: link.id, sessionPath: path, assistant: link.effectiveAssistant))
        }
        return effects
    }

    /// Removes the links with `ids` and returns the cleanup of each: tmux
    /// sessions, terminal and browser caches, transcripts, prompt images and
    /// a boxd machine left with no card. `batched` folds the per-card effects
    /// into one of each kind and persists the links with a single write.
    private static func deleteLinks(_ ids: [String], state: AppState, batched: Bool) -> [Effect] {
        if let selected = state.selectedCardId, ids.contains(selected) {
            state.selectedCardId = nil
        }
        var effects: [Effect] = []
        var tmuxNames: [String] = []
        var files: [String] = []
        var machines: Set<String> = []
        for id in ids {
            guard let link = state.links.removeValue(forKey: id) else { continue }
            state.deletedCardIds.insert(id)
            if let sessionId = link.sessionLink?.sessionId {
                state.deletedSessionIds.insert(sessionId)
            }
            if !batched { effects.append(.removeLink(id)) }
            if let tmux = link.tmuxLink {
                if batched {
                    tmuxNames += tmux.allSessionNames
                } else {
                    effects.append(.killTmuxSessions(tmux.allSessionNames))
                    effects.append(.cleanupTerminalCache(sessionNames: tmux.allSessionNames))
                }
            }
            if link.browserTabs != nil {
                effects.append(.cleanupBrowserCache(cardId: id))
            }
            if let sessionPath = link.sessionLink?.sessionPath {
                if batched { files.append(sessionPath) } else { effects.append(.deleteSessionFile(sessionPath)) }
            }
            if let remote = link.remote, remote.mode == .boxd {
                if batched {
                    machines.insert(remote.machineName)
                } else if state.cardIds(onMachine: remote.machineName).isEmpty {
                    effects.append(.destroyRemoteMachine(machineName: remote.machineName))
                }
            }
            var imagesToDelete = link.promptImagePaths ?? []
            imagesToDelete += (link.queuedPrompts ?? []).flatMap { $0.imagePaths ?? [] }
            if batched {
                files += imagesToDelete
            } else if !imagesToDelete.isEmpty {
                effects.append(.deleteFiles(imagesToDelete))
            }
        }
        guard batched else { return effects }
        effects.append(.persistLinks(Array(state.links.values)))
        if !tmuxNames.isEmpty {
            effects.append(.killTmuxSessions(tmuxNames))
            effects.append(.cleanupTerminalCache(sessionNames: tmuxNames))
        }
        if !files.isEmpty { effects.append(.deleteFiles(files)) }
        for machine in machines.sorted() where state.cardIds(onMachine: machine).isEmpty {
            effects.append(.destroyRemoteMachine(machineName: machine))
        }
        return effects
    }

    static func reduceAction(state: AppState, action: Action) -> [Effect] {
        switch action {

        // MARK: UI Actions

        case .createManualTask(let link):
            let isNew = state.links[link.id] == nil
            state.links[link.id] = link
            var effects: [Effect] = [.upsertLink(link)]
            if isNew, link.source == .manual, TaskTitleGenerator.needsTitle(link), let prompt = link.promptBody {
                effects.append(.generateTitle(cardId: link.id, prompt: prompt))
            }
            return effects

        case .createTerminal(let cardId):
            guard var link = state.links[cardId] else { return [] }
            let projectName = link.projectPath.map { ($0 as NSString).lastPathComponent } ?? "shell"
            let tmuxName = LaunchSession.tmuxSafeName("\(projectName)-\(link.id)")
            link.tmuxLink = TmuxLink(sessionName: tmuxName, isShellOnly: true)
            // Do NOT change column. Terminal ≠ in progress.
            link.updatedAt = .now
            state.links[cardId] = link
            state.busyCards.insert(cardId)
            if let remote = link.remote, remote.mode == .boxd, remote.pausedReason == nil, let cwd = remote.remoteCwd {
                return [.createRemoteTmuxSession(cardId: cardId, machineName: remote.machineName, name: tmuxName, path: cwd), .upsertLink(link)]
            }
            let workDir = link.worktreeLink?.path.isEmpty == false
                ? link.worktreeLink!.path
                : (link.projectPath ?? NSHomeDirectory())
            return [.createTmuxSession(cardId: cardId, name: tmuxName, path: workDir), .upsertLink(link)]

        case .addExtraTerminal(let cardId, let sessionName):
            guard var link = state.links[cardId] else { return [] }
            let workDir = link.worktreeLink?.path.isEmpty == false
                ? link.worktreeLink!.path
                : (link.projectPath ?? NSHomeDirectory())
            // Add to extra sessions list
            var extras = link.tmuxLink?.extraSessions ?? []
            extras.append(sessionName)
            link.tmuxLink?.extraSessions = extras
            link.updatedAt = .now
            state.links[cardId] = link
            state.busyCards.insert(cardId)
            // A card that runs on a machine opens its shells there, in the
            // remote checkout, whatever the app holds as the machine state:
            // a machine that runs again is reconnected by the effect, and a
            // machine that is really paused says so, instead of opening a
            // shell on the Mac that has nothing to do with the work.
            if let remote = link.remote, remote.mode == .boxd, link.isRemote {
                let cwd = remote.remoteCwd ?? remote.remoteProjectPath ?? remote.remoteHome ?? "."
                return [
                    .createRemoteTmuxSession(
                        cardId: cardId, machineName: remote.machineName,
                        name: sessionName, path: cwd, isExtra: true),
                    .upsertLink(link),
                ]
            }
            return [.createTmuxSession(cardId: cardId, name: sessionName, path: workDir, isExtra: true), .upsertLink(link)]

        case .launchCard(let cardId, _, let projectPath, let worktreeName, _, _):
            guard var link = state.links[cardId] else { return [] }
            link.hibernation = nil
            state.cardStarts[cardId] = nil
            let projectName = (projectPath as NSString).lastPathComponent
            let effectiveName = (worktreeName?.isEmpty == false) ? worktreeName! : nil
            let tmuxName = LaunchSession.tmuxSafeName(effectiveName != nil
                ? "\(projectName)-\(effectiveName!)"
                : "\(projectName)-\(cardId)")
            // Preserve existing shell sessions as extras
            var extras = link.tmuxLink?.extraSessions ?? []
            if link.tmuxLink?.isShellOnly == true, let oldPrimary = link.tmuxLink?.sessionName {
                extras.insert(oldPrimary, at: 0)
            }
            link.tmuxLink = TmuxLink(sessionName: tmuxName, extraSessions: extras.isEmpty ? nil : extras)
            link.column = .inProgress
            link.manualOverrides.column = false // Let automatic assignment take over
            link.isLaunching = true
            link.launchedAt = .now
            link.updatedAt = .now
            state.links[cardId] = link
            state.selectedCardId = cardId
            KanbanCodeLog.info("store", "Launch: card=\(cardId.prefix(12)) tmux=\(tmuxName)")
            return [.upsertLink(link)]

        case .resumeCard(let cardId):
            guard var link = state.links[cardId] else { return [] }
            link.hibernation = nil
            state.cardStarts[cardId] = nil
            let sid = link.sessionLink?.sessionId ?? link.id
            let tmuxName = link.effectiveAssistant.resumeSessionName(sessionId: sid)
            // Preserve existing shell sessions as extras
            var extras = link.tmuxLink?.extraSessions ?? []
            if link.tmuxLink?.isShellOnly == true, let oldPrimary = link.tmuxLink?.sessionName {
                extras.insert(oldPrimary, at: 0)
            }
            link.tmuxLink = TmuxLink(sessionName: tmuxName, extraSessions: extras.isEmpty ? nil : extras)
            link.column = .inProgress
            link.manualOverrides.column = false // Let automatic assignment take over
            link.isLaunching = true
            link.launchedAt = .now
            link.updatedAt = .now
            state.links[cardId] = link
            state.selectedCardId = cardId
            KanbanCodeLog.info("store", "Resume: card=\(cardId.prefix(12)) tmux=\(tmuxName)")
            return [.upsertLink(link)]

        case .moveCard(let cardId, let column):
            guard var link = state.links[cardId] else { return [] }
            // Clear sortOrder when moving to a different column
            link.sortOrder = nil
            link.column = column
            link.manualOverrides.column = true
            if column == .allSessions {
                link.manuallyArchived = true
                link.pinnedAt = nil
                link.pinnedSortOrder = nil
            } else {
                link.manuallyArchived = false
                // The user put a headless session's card on the board: it stays.
                if link.headless == true { link.headless = false }
            }
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .reorderCard(let cardId, let targetCardId, let above):
            guard let link = state.links[cardId], link.column.keepsManualOrder else { return [] }
            let column = link.column
            // Get current sorted order for the column
            var columnCards = state.cards(in: column)
            // Remove the dragged card
            columnCards.removeAll { $0.id == cardId }
            // Find insertion index
            let insertIndex: Int
            if let targetIdx = columnCards.firstIndex(where: { $0.id == targetCardId }) {
                insertIndex = above ? targetIdx : targetIdx + 1
            } else {
                insertIndex = columnCards.count
            }
            // Re-insert the dragged card as a placeholder (we only need the id)
            let draggedCard = state.cards.first { $0.id == cardId }!
            columnCards.insert(draggedCard, at: insertIndex)
            // Assign sortOrder 0, 1, 2, ... to all cards in the column
            var effects: [Effect] = []
            for (i, card) in columnCards.enumerated() {
                if state.links[card.id] != nil {
                    state.links[card.id]!.sortOrder = i
                    effects.append(.upsertLink(state.links[card.id]!))
                }
            }
            return effects

        case .titleGenerated(let cardId, let name):
            guard let link = state.links[cardId], TaskTitleGenerator.needsTitle(link) else { return [] }
            return applyGeneratedTitle(state: state, cardId: cardId, name: name, source: .generated)

        case .titleRefined(let cardId, let name):
            guard let link = state.links[cardId], TaskTitleGenerator.needsRefinement(link) else { return [] }
            return applyGeneratedTitle(state: state, cardId: cardId, name: name, source: .refined)

        case .renameCard(let cardId, let name):
            guard var link = state.links[cardId] else { return [] }
            link.name = name
            // A name the user gave is his: it is no longer an auto title and
            // no refinement may replace it.
            link.titleSource = nil
            link.manualOverrides.name = true
            link.updatedAt = .now
            state.links[cardId] = link
            var effects: [Effect] = [.upsertLink(link)]
            if let sessionId = link.sessionLink?.sessionId {
                effects.append(.updateSessionIndex(sessionId: sessionId, name: name))
            }
            return effects

        case .setCardPinned(let cardId, let isPinned):
            guard var link = state.links[cardId] else { return [] }
            guard link.parentCardId == nil else { return [] }
            if isPinned {
                if link.pinnedAt != nil { return [] }
                link.pinnedAt = .now
                if link.headless == true { link.headless = false }
                let firstOrder = state.pinnedCards.compactMap(\.link.pinnedSortOrder).min() ?? 0
                link.pinnedSortOrder = firstOrder - 1
                // Pinning an archived card brings it back: leaving it archived
                // pins something that stays hidden in All Sessions.
                Self.unarchive(&link)
            } else {
                if link.pinnedAt == nil { return [] }
                link.pinnedAt = nil
                link.pinnedSortOrder = nil
            }
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .setSelfCompactContextThreshold(let cardId, let thresholdTokens):
            guard var link = state.links[cardId] else { return [] }
            if let thresholdTokens {
                guard thresholdTokens > 0,
                      thresholdTokens <= Int.max - SelfCompactPolicy.forcedCompactOffsetTokens
                else { return [] }
            }
            guard link.selfCompactContextThresholdTokens != thresholdTokens else { return [] }
            link.selfCompactContextThresholdTokens = thresholdTokens
            link.queuedPrompts?.removeAll { $0.selfCompactThresholdTokens != nil }
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .reorderPinnedCard(let cardId, let targetCardId, let above):
            guard state.links[cardId]?.isPinned == true,
                  let draggedCard = state.pinnedCards.first(where: { $0.id == cardId })
            else { return [] }
            var cards = state.pinnedCards.filter { $0.id != cardId }
            let insertIndex: Int
            if let targetCardId,
               let targetIndex = cards.firstIndex(where: { $0.id == targetCardId }) {
                insertIndex = above ? targetIndex : targetIndex + 1
            } else {
                insertIndex = cards.count
            }
            cards.insert(draggedCard, at: insertIndex)
            return cards.enumerated().compactMap { index, card in
                guard var link = state.links[card.id] else { return nil }
                link.pinnedSortOrder = index
                state.links[card.id] = link
                return .upsertLink(link)
            }

        case .updatePrompt(let cardId, let body, let imagePaths):
            guard var link = state.links[cardId] else { return [] }
            let oldImages = link.promptImagePaths ?? []
            let newImages = Set(imagePaths ?? [])
            let removedImages = oldImages.filter { !newImages.contains($0) }
            link.promptBody = body
            link.promptImagePaths = imagePaths
            link.updatedAt = .now
            state.links[cardId] = link
            var effects: [Effect] = [.upsertLink(link)]
            if !removedImages.isEmpty {
                effects.append(.deleteFiles(removedImages))
            }
            return effects

        case .relinkSession(let cardId, let sessionLink):
            guard var link = state.links[cardId] else { return [] }
            guard link.sessionLink?.sessionId != sessionLink.sessionId else { return [] }
            KanbanCodeLog.info(
                "store",
                "Relink: card=\(cardId.prefix(12)) session=\(sessionLink.sessionId.prefix(8))"
            )
            link.sessionLink = sessionLink
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .sessionModelsScanned(let models):
            // Polled every few seconds, so rebuild only on a real change rather
            // than walking every card each time the scan comes back identical.
            guard state.sessionModels != models else { return [] }
            state.sessionModels = models
            return []

        case .cardMemoryScanned(let memory):
            let rounded = memory.mapValues(\.rounded)
            guard state.cardMemory != rounded else { return [] }
            state.cardMemory = rounded
            return []

        case .hibernateCard(let cardId, let reason):
            guard var link = state.links[cardId], let tmux = link.tmuxLink,
                  tmux.isShellOnly != true, tmux.isPrimaryDead != true,
                  link.isLaunching != true, !link.manuallyArchived else { return [] }
            // A finished card, or a machine short of memory, loses its shell
            // tabs too (they often hold dev servers). Otherwise only the
            // assistant stops and the shells stay, as when its tab is closed.
            let names = (reason == .done || reason == .memoryPressure) ? tmux.allSessionNames : [tmux.sessionName]
            if names.count == tmux.allSessionNames.count {
                link.tmuxLink = nil
            } else {
                link.tmuxLink?.isPrimaryDead = true
            }
            link.hibernation = CardHibernation(reason: reason)
            // Without a session the column rules would move the card; it
            // stays where it was until a resume hands it back to them.
            link.manualOverrides.column = true
            link.updatedAt = .now
            state.links[cardId] = link
            state.cardMemory[cardId] = nil
            KanbanCodeLog.info("hibernate", "card=\(cardId.prefix(12)) reason=\(reason.rawValue) sessions=\(names.joined(separator: ","))")
            return [.killTmuxSessions(names), .upsertLink(link), .cleanupTerminalCache(sessionNames: names)]

        case .setCardModel(let cardId, let model):
            guard var link = state.links[cardId] else { return [] }
            let normalized = model?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = (normalized?.isEmpty ?? true) ? nil : normalized
            guard link.modelOverride != resolved else { return [] }
            link.modelOverride = resolved
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .archiveCard(let cardId):
            guard var link = state.links[cardId] else { return [] }
            link.manuallyArchived = true
            link.column = .allSessions
            link.pinnedAt = nil
            link.pinnedSortOrder = nil
            link.updatedAt = .now
            // Kill tmux sessions on archive — user expects cleanup
            var effects: [Effect] = []
            if let tmux = link.tmuxLink {
                effects.append(.killTmuxSessions(tmux.allSessionNames))
                effects.append(.cleanupTerminalCache(sessionNames: tmux.allSessionNames))
                link.tmuxLink = nil
            }
            if link.browserTabs != nil {
                effects.append(.cleanupBrowserCache(cardId: cardId))
                link.browserTabs = nil
            }
            // An archived card no longer needs its boxd machine. The machine
            // is only destroyed when no other card (a subagent, for example)
            // still runs on it. An ssh machine stays, and so does the
            // card's record of it: the worktree is still there, and its
            // cleanup has to run on that machine, not on this Mac.
            if state.runsOnDisposableMachine(cardId) {
                effects.append(contentsOf: releaseRemoteMachine(of: &link, in: state, destroy: true))
            }
            state.links[cardId] = link
            effects.insert(.upsertLink(link), at: 0)
            return effects

        case .unarchiveCard(let cardId):
            guard var link = state.links[cardId], link.manuallyArchived else { return [] }
            Self.unarchive(&link)
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .deleteCard(let cardId):
            guard state.links[cardId] != nil else { return [] }
            let descendants = SubagentHierarchy.descendantIds(of: cardId, in: state.links)
            return deleteLinks([cardId] + descendants.sorted(), state: state, batched: false)

        case .deleteCards(let cardIds):
            let roots = cardIds.filter { state.links[$0] != nil }
            guard !roots.isEmpty else { return [] }
            // One children map for all of them: descendantIds per card would
            // group every link once per card.
            var childrenByParent: [String: [String]] = [:]
            for link in state.links.values {
                if let parent = link.parentCardId { childrenByParent[parent, default: []].append(link.id) }
            }
            var seen = Set<String>()
            var idsToDelete: [String] = []
            var queue = roots
            while let id = queue.popLast() {
                guard seen.insert(id).inserted else { continue }
                idsToDelete.append(id)
                queue.append(contentsOf: childrenByParent[id] ?? [])
            }
            return deleteLinks(idsToDelete, state: state, batched: true)

        case .closeDrawer:
            state.openDrawer = .none
            return []

        case .selectCard(let cardId):
            state.selectedCardId = cardId
            if let cardId, var link = state.links[cardId] {
                link.lastOpenedAt = Date()
                state.links[cardId] = link
                return [.upsertLink(link)]
            }
            return []

        case .setPaletteOpen(let open):
            state.paletteOpen = open
            return []

        case .setDetailExpanded(let expanded):
            state.detailExpanded = expanded
            return []

        case .setPromptEditorFocused(let focused):
            state.promptEditorFocused = focused
            return []

        case .showDialog(let dialog):
            state.activeDialog = dialog
            return []

        case .dismissDialog:
            state.activeDialog = .none
            return []

        // MARK: Attention

        case .attentionRaised(let request):
            if let existing = state.attentionRequests[request.id], !existing.isOpen {
                return []
            }
            let isNew = state.attentionRequests[request.id] == nil
            state.attentionRequests[request.id] = request
            return isNew ? [.deliverAttention(request)] : [.updateAttention(request)]

        case .attentionResolved(let id, let resolution, let by, let note, let noteUntil):
            guard var request = state.attentionRequests[id], request.isOpen else { return [] }
            request.resolvedAt = Date()
            request.resolution = resolution
            request.resolvedBy = by
            request.resolutionNote = DenialNote.clean(note)
            request.noteUntil = request.resolutionNote == nil ? noteUntil : nil
            state.attentionRequests[id] = request
            return [.withdrawAttention(request)]

        case .attentionNoted(let id, let note):
            guard var request = state.attentionRequests[id], !request.isOpen, request.noteUntil != nil else { return [] }
            request.resolutionNote = DenialNote.clean(note)
            request.noteUntil = nil
            state.attentionRequests[id] = request
            return []

        case .attentionNoteAwaited(let id, let until):
            guard var request = state.attentionRequests[id], !request.isOpen, request.noteUntil != nil else { return [] }
            request.noteUntil = until
            state.attentionRequests[id] = request
            return []

        case .attentionPruned(let before):
            state.attentionRequests = state.attentionRequests.filter { _, request in
                guard let resolvedAt = request.resolvedAt else { return true }
                return resolvedAt >= before
            }
            return []

        case .unlinkFromCard(let cardId, let linkType):
            guard var link = state.links[cardId] else { return [] }
            switch linkType {
            case .pr(let number):
                link.prLinks.removeAll { $0.number == number }
                var dismissed = link.manualOverrides.dismissedPRs ?? []
                if !dismissed.contains(number) { dismissed.append(number) }
                link.manualOverrides.dismissedPRs = dismissed
            case .issue:
                link.issueLink = nil
                link.manualOverrides.issueLink = true
            case .worktree:
                // Set watermark = current JSONL file size. Data before this point is ignored.
                if let path = link.sessionLink?.sessionPath {
                    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
                    link.manualOverrides.branchWatermark = size
                } else {
                    link.manualOverrides.branchWatermark = 0
                }
                link.discoveredBranches = nil  // clear old cached branches
                link.subagentBranches = nil
                link.worktreeLink = nil
            case .tmux:
                link.tmuxLink = nil
                link.manualOverrides.tmuxSession = true
            }
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .killTerminal(let cardId, let sessionName):
            guard var link = state.links[cardId] else { return [] }
            if sessionName == link.tmuxLink?.sessionName {
                // Killing primary session
                if link.tmuxLink?.extraSessions != nil {
                    // Extras exist — keep tmuxLink, mark primary dead
                    link.tmuxLink?.isPrimaryDead = true
                    link.isLaunching = nil
                    if link.remote == nil { link.isRemote = false }
                    link.updatedAt = .now
                    state.links[cardId] = link
                    return [.killTmuxSession(sessionName), .upsertLink(link), .cleanupTerminalCache(sessionNames: [sessionName])]
                } else {
                    // No extras — full teardown. A boxd card keeps its machine
                    // record so a later resume finds it; the machine itself
                    // is stopped when no other card runs on it.
                    link.tmuxLink = nil
                    link.isLaunching = nil
                    if link.remote == nil { link.isRemote = false }
                    link.updatedAt = .now
                    state.links[cardId] = link
                    var effects: [Effect] = [.killTmuxSession(sessionName), .upsertLink(link), .cleanupTerminalCache(sessionNames: [sessionName])]
                    if let remote = link.remote, remote.mode == .boxd, !machineHasLiveSessions(remote.machineName, in: state) {
                        // The tab was closed: the work on this card is over,
                        // so the machine is stopped, not kept in standby.
                        effects.append(.stopRemoteMachine(machineName: remote.machineName, reason: .sessionStopped))
                    }
                    return effects
                }
            } else {
                // Killing extra session
                link.tmuxLink?.extraSessions?.removeAll { $0 == sessionName }
                if link.tmuxLink?.extraSessions?.isEmpty == true {
                    link.tmuxLink?.extraSessions = nil
                }
                // If primary is dead and no extras left, full teardown
                if link.tmuxLink?.isPrimaryDead == true && link.tmuxLink?.extraSessions == nil {
                    link.tmuxLink = nil
                }
                link.updatedAt = .now
                state.links[cardId] = link
                return [.killTmuxSession(sessionName), .upsertLink(link), .cleanupTerminalCache(sessionNames: [sessionName])]
            }

        case .cancelLaunch(let cardId):
            guard var link = state.links[cardId] else { return [] }
            state.cardStarts[cardId] = nil
            let tmuxName = link.tmuxLink?.sessionName
            link.isLaunching = nil
            link.tmuxLink = nil
            link.updatedAt = .now
            state.links[cardId] = link
            var effects: [Effect] = [.upsertLink(link)]
            if let tmuxName {
                effects.append(.killTmuxSession(tmuxName))
                effects.append(.cleanupTerminalCache(sessionNames: [tmuxName]))
            }
            return effects

        case .addBranchToCard(let cardId, let branch):
            guard var link = state.links[cardId] else { return [] }
            if link.worktreeLink != nil {
                link.worktreeLink?.branch = branch
            } else {
                link.worktreeLink = WorktreeLink(path: "", branch: branch)
            }
            link.manualOverrides.worktreePath = true
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .addIssueLinkToCard(let cardId, let issueNumber):
            guard var link = state.links[cardId] else { return [] }
            link.issueLink = IssueLink(number: issueNumber)
            link.manualOverrides.issueLink = true
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .addPRToCard(let cardId, let prNumber):
            guard var link = state.links[cardId] else { return [] }
            if !link.prLinks.contains(where: { $0.number == prNumber }) {
                link.prLinks.append(PRLink(number: prNumber))
            }
            // Un-dismiss if it was previously dismissed
            link.manualOverrides.dismissedPRs?.removeAll { $0 == prNumber }
            if link.manualOverrides.dismissedPRs?.isEmpty == true {
                link.manualOverrides.dismissedPRs = nil
            }
            link.manualOverrides.prLink = false
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .markPRMerged(let cardId, let prNumber):
            guard var link = state.links[cardId] else { return [] }
            if let idx = link.prLinks.firstIndex(where: { $0.number == prNumber }) {
                link.prLinks[idx].status = .merged
            }
            link.column = .done
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .addQueuedPrompt(let cardId, let prompt, let placement):
            guard var link = state.links[cardId] else { return [] }
            var prompts = link.queuedPrompts ?? []
            switch placement {
            case .front:
                prompts.insert(prompt, at: 0)
            case .back:
                prompts.append(prompt)
            }
            link.queuedPrompts = prompts
            link.updatedAt = .now
            state.links[cardId] = link
            var effects: [Effect] = [.upsertLink(link), .journalQueuedPrompt(cardId: cardId, prompt: prompt, reason: .queued)]
            if let conversation = prompt.conversation {
                // The conversation shows the message from when it was written.
                effects.append(.appendConversationEvents(cardId: cardId, events: [
                    .message(conversation, id: prompt.id, role: .human, text: prompt.body, at: prompt.humanWrittenAt ?? .now,
                         images: prompt.imagePaths)
                ]))
            }
            // Queued prompts go out on Stop. An assistant that is already
            // idle has no Stop coming, so the prompt goes out now, the way
            // a Stop would send it.
            if placement == .back, shouldSendQueuedPromptNow(state, cardId: cardId, promptId: prompt.id) {
                if let sessionId = link.sessionLink?.sessionId {
                    // Its turn starts now: a prompt queued right behind it
                    // waits for that turn's Stop.
                    state.activityMap[sessionId] = .activelyWorking
                }
                effects += reduceAction(state: state, action: .sendQueuedPrompt(cardId: cardId, promptId: prompt.id))
            }
            return effects

        case .updateQueuedPrompt(let cardId, let promptId, let body, let sendAutomatically):
            guard var link = state.links[cardId] else { return [] }
            guard var prompts = link.queuedPrompts,
                  let idx = prompts.firstIndex(where: { $0.id == promptId }) else { return [] }
            prompts[idx].body = body
            prompts[idx].sendAutomatically = sendAutomatically
            link.queuedPrompts = prompts
            link.updatedAt = .now
            state.links[cardId] = link
            var effects: [Effect] = [
                .upsertLink(link),
                .journalQueuedPrompt(cardId: cardId, prompt: prompts[idx], reason: .edited),
            ]
            if let conversation = prompts[idx].conversation {
                effects.append(.appendConversationEvents(cardId: cardId, events: [
                    .message(conversation, id: promptId, role: .human, text: body)
                ]))
            }
            return effects

        case .removeQueuedPrompt(let cardId, let promptId):
            guard var link = state.links[cardId] else { return [] }
            let removed = link.queuedPrompts?.first { $0.id == promptId }
            link.queuedPrompts?.removeAll { $0.id == promptId }
            if link.queuedPrompts?.isEmpty == true { link.queuedPrompts = nil }
            link.updatedAt = .now
            state.links[cardId] = link
            var effects: [Effect] = [.upsertLink(link)]
            if let removed {
                effects.append(
                    .journalQueuedPrompt(cardId: cardId, prompt: removed, reason: .removed))
                if let conversation = removed.conversation {
                    effects.append(.appendConversationEvents(cardId: cardId, events: [.retracted(conversation, id: promptId)]))
                }
            }
            return effects

        case .sendQueuedPrompt(let cardId, let promptId):
            guard var link = state.links[cardId] else { return [] }
            guard let prompts = link.queuedPrompts,
                  let queued = prompts.first(where: { $0.id == promptId }),
                  let sessionName = link.tmuxLink?.sessionName else { return [] }
            link.queuedPrompts?.removeAll { $0.id == promptId }
            if link.queuedPrompts?.isEmpty == true { link.queuedPrompts = nil }
            link.updatedAt = .now
            state.links[cardId] = link
            var prompt = queued
            if let id = prompt.conversation {
                // The session gets the conversation's header and reply line.
                let conversation = state.conversations[cardId]?.first { $0.id == id }
                prompt.body = conversation.map { ConversationPrompt.wrap(prompt.body, conversation: $0) }
                    ?? ConversationPrompt.wrap(prompt.body, id: id, title: nil)
            }
            let sendEffect: Effect
            if let imagePaths = prompt.imagePaths, !imagePaths.isEmpty {
                sendEffect = .sendPromptWithImagesToTmux(sessionName: sessionName, promptBody: prompt.body, imagePaths: imagePaths, assistant: link.effectiveAssistant, human: prompt.isHuman,
                                                        requeue: PromptRequeue(cardId: cardId, prompt: queued))
            } else {
                sendEffect = .sendPromptToTmux(sessionName: sessionName, promptBody: prompt.body, assistant: link.effectiveAssistant, human: prompt.isHuman,
                                               requeue: PromptRequeue(cardId: cardId, prompt: queued))
            }
            // Journalled before the send, because the send is what loses it:
            // the prompt is already gone from the card by the time tmux is
            // asked to take it, and nothing retries.
            var effects: [Effect] = [
                .journalQueuedPrompt(cardId: cardId, prompt: prompt, reason: .sent),
                .upsertLink(link),
            ]
            // His own prompt counts from when he wrote it, not from when the
            // queue let it go.
            if let writtenAt = prompt.humanWrittenAt {
                effects.append(.recordHumanMessage(cardId: cardId, text: prompt.body, at: writtenAt,
                                                   sessionId: link.sessionLink?.sessionId))
            }
            effects.append(sendEffect)
            return effects

        case .reorderQueuedPrompts(let cardId, let promptIds):
            guard var link = state.links[cardId],
                  let prompts = link.queuedPrompts else { return [] }
            let byId = Dictionary(prompts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            link.queuedPrompts = promptIds.compactMap { byId[$0] }
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .addBrowserTab(let cardId, let tabId, let url):
            guard var link = state.links[cardId] else { return [] }
            var tabs = link.browserTabs ?? []
            tabs.append(BrowserTabInfo(id: tabId, url: url))
            link.browserTabs = tabs
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .removeBrowserTab(let cardId, let tabId):
            guard var link = state.links[cardId] else { return [] }
            link.browserTabs?.removeAll { $0.id == tabId }
            if link.browserTabs?.isEmpty == true { link.browserTabs = nil }
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .updateBrowserTab(let cardId, let tabId, let url, let title):
            guard var link = state.links[cardId] else { return [] }
            guard var tabs = link.browserTabs,
                  let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return [] }
            if let url { tabs[idx].url = url }
            if let title { tabs[idx].title = title }
            link.browserTabs = tabs
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .moveCardToProject(let cardId, let projectPath):
            guard var link = state.links[cardId] else { return [] }
            let oldProjectPath = link.projectPath
            link.projectPath = projectPath
            // Clear repo-specific links — different project means different repo
            link.worktreeLink = nil
            link.prLinks = []
            link.discoveredBranches = nil
            link.discoveredRepos = nil
            link.subagentBranches = nil
            // Kill tmux sessions — they're running in the old project
            var effects: [Effect] = []
            if let tmux = link.tmuxLink {
                effects.append(.killTmuxSessions(tmux.allSessionNames))
                effects.append(.cleanupTerminalCache(sessionNames: tmux.allSessionNames))
                link.tmuxLink = nil
            }
            link.updatedAt = .now
            state.links[cardId] = link
            effects.insert(.upsertLink(link), at: 0)
            // Move the .jsonl file to the new project folder
            if let sessionId = link.sessionLink?.sessionId,
               let oldPath = link.sessionLink?.sessionPath,
               oldProjectPath != projectPath {
                effects.append(.moveSessionFile(
                    cardId: cardId,
                    sessionId: sessionId,
                    oldPath: oldPath,
                    newProjectPath: projectPath
                ))
            }
            KanbanCodeLog.info("store", "MoveToProject: card=\(cardId.prefix(12)) → \(projectPath)")
            return effects

        case .moveCardToFolder(let cardId, let folderPath, let parentProjectPath):
            guard var link = state.links[cardId] else { return [] }
            let oldProjectPath = link.projectPath
            link.projectPath = parentProjectPath
            // Only clear repo-specific links if the parent project actually changed
            if oldProjectPath != parentProjectPath {
                link.worktreeLink = nil
                link.prLinks = []
                link.discoveredBranches = nil
                link.discoveredRepos = nil
                link.subagentBranches = nil
            }
            var effects: [Effect] = []
            if let tmux = link.tmuxLink {
                effects.append(.killTmuxSessions(tmux.allSessionNames))
                effects.append(.cleanupTerminalCache(sessionNames: tmux.allSessionNames))
                link.tmuxLink = nil
            }
            link.updatedAt = .now
            state.links[cardId] = link
            effects.insert(.upsertLink(link), at: 0)
            // Move the session file — use folderPath for file location (not parentProjectPath)
            if let sessionId = link.sessionLink?.sessionId,
               let oldPath = link.sessionLink?.sessionPath {
                effects.append(.moveSessionFile(
                    cardId: cardId,
                    sessionId: sessionId,
                    oldPath: oldPath,
                    newProjectPath: folderPath
                ))
            }
            KanbanCodeLog.info("store", "MoveToFolder: card=\(cardId.prefix(12)) folder=\(folderPath) project=\(parentProjectPath)")
            return effects

        case .beginMigration(let cardId):
            guard var link = state.links[cardId] else { return [] }
            link.isLaunching = true
            link.launchedAt = .now
            link.updatedAt = .now
            state.links[cardId] = link
            state.busyCards.insert(cardId)
            return []

        case .migrateSession(let cardId, let newAssistant, let newSessionId, let newSessionPath):
            guard var link = state.links[cardId] else { return [] }
            // Mark old session as deleted so reconciler won't recreate a card for it
            if let oldSessionId = link.sessionLink?.sessionId {
                state.deletedSessionIds.insert(oldSessionId)
            }
            if link.effectiveAssistant != newAssistant {
                link.apiServiceId = nil
                link.modelOverride = nil
                if !newAssistant.supportsContextThresholdSelfCompact {
                    link.queuedPrompts?.removeAll { $0.selfCompactThresholdTokens != nil }
                }
            }
            link.assistant = newAssistant
            link.sessionLink = SessionLink(sessionId: newSessionId, sessionPath: newSessionPath)
            // Kill tmux sessions — the old assistant process must stop
            var effects: [Effect] = []
            if let tmux = link.tmuxLink {
                effects.append(.killTmuxSessions(tmux.allSessionNames))
                effects.append(.cleanupTerminalCache(sessionNames: tmux.allSessionNames))
                link.tmuxLink = nil
            }
            link.isLaunching = nil
            link.updatedAt = .now
            state.links[cardId] = link
            state.busyCards.remove(cardId)
            KanbanCodeLog.info("store", "MigrateSession: card=\(cardId.prefix(12)) → \(newAssistant)")
            effects.insert(.upsertLink(link), at: 0)
            return effects

        case .migrationFailed(let cardId, let error):
            guard var link = state.links[cardId] else { return [] }
            link.isLaunching = nil
            link.updatedAt = .now
            state.links[cardId] = link
            state.busyCards.remove(cardId)
            state.notice = Notice("Migration failed: \(error)")
            return []

        // MARK: Async Completions

        case .handoverProgress(let cardId, let progress):
            if let progress {
                if state.cardStarts[cardId] != .moving(progress) { state.cardStarts[cardId] = .moving(progress) }
            } else if case .moving = state.cardStarts[cardId] {
                state.cardStarts[cardId] = nil
            }
            return []

        case .cardStartReported(let cardId, let report):
            if state.cardStarts[cardId] != report { state.cardStarts[cardId] = report }
            return []

            return []

        case .launchProgress(let cardId, let message):
            guard var link = state.links[cardId], link.isLaunching == true else { return [] }
            state.cardStarts[cardId] = .step(message)
            link.updatedAt = .now
            state.links[cardId] = link
            return []

        case .launchCompleted(let cardId, let tmuxName, let sessionLink, let worktreeLink, let isRemote):
            guard var link = state.links[cardId] else { return [] }
            state.cardStarts[cardId] = nil
            let existingExtras = link.tmuxLink?.extraSessions
            link.tmuxLink = TmuxLink(sessionName: tmuxName, extraSessions: existingExtras)
            if let sl = sessionLink { link.sessionLink = sl }
            if let wl = worktreeLink, link.worktreeLink == nil { link.worktreeLink = wl }
            // Clear isLaunching immediately so the terminal shows without waiting
            // for reconciliation (5s). Setting lastActivity prevents column bounce
            // to .allSessions — card lands in .waiting until hooks confirm .inProgress.
            link.isLaunching = nil
            link.lastActivity = .now
            link.isRemote = isRemote
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .launchTmuxReady(let cardId):
            guard var link = state.links[cardId] else { return [] }
            state.cardStarts[cardId] = nil
            // Clear isLaunching so the UI shows the terminal immediately.
            // tmuxLink was already set by launchCard — we just flip the flag.
            link.isLaunching = nil
            link.lastActivity = .now
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .launchFailed(let cardId, let error):
            guard var link = state.links[cardId] else { return [] }
            link.tmuxLink = nil
            link.isLaunching = nil
            link.updatedAt = .now
            state.links[cardId] = link
            state.cardStarts[cardId] = .failed("Launch failed: \(error)")
            state.notice = Notice("Launch failed: \(error)")
            return [.upsertLink(link)]

        case .resumeCompleted(let cardId, let tmuxName, let isRemote):
            guard var link = state.links[cardId] else { return [] }
            state.cardStarts[cardId] = nil
            let existingExtras = link.tmuxLink?.extraSessions
            link.tmuxLink = TmuxLink(sessionName: tmuxName, extraSessions: existingExtras)
            link.isRemote = isRemote
            link.isLaunching = nil
            link.lastActivity = .now
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .resumeFailed(let cardId, let error):
            guard var link = state.links[cardId] else { return [] }
            link.tmuxLink = nil
            link.isLaunching = nil
            link.updatedAt = .now
            state.links[cardId] = link
            state.cardStarts[cardId] = .failed("Resume failed: \(error)")
            state.notice = Notice("Resume failed: \(error)")
            return [.upsertLink(link)]

        case .terminalCreated(let cardId, _):
            state.busyCards.remove(cardId)
            return []

        case .terminalFailed(let cardId, let error):
            guard var link = state.links[cardId] else { return [] }
            link.tmuxLink = nil
            link.updatedAt = .now
            state.links[cardId] = link
            state.busyCards.remove(cardId)
            state.notice = Notice("Terminal failed: \(error)")
            return [.upsertLink(link)]

        case .extraTerminalCreated(let cardId, _):
            state.busyCards.remove(cardId)
            return []

        case .extraTerminalFailed(let cardId, let sessionName, let error):
            guard var link = state.links[cardId] else { return [] }
            // Only the shell that failed goes away. The session of the card
            // keeps running: it has nothing to do with this tab.
            let remaining = (link.tmuxLink?.extraSessions ?? []).filter { $0 != sessionName }
            link.tmuxLink?.extraSessions = remaining
            link.updatedAt = .now
            state.links[cardId] = link
            state.busyCards.remove(cardId)
            state.notice = Notice("Terminal failed: \(error)", kind: .error)
            return [.upsertLink(link)]

        case .renameTerminalTab(let cardId, let sessionName, let label):
            guard var link = state.links[cardId],
                  var tmux = link.tmuxLink else { return [] }
            var names = tmux.tabNames ?? [:]
            if label.isEmpty {
                names.removeValue(forKey: sessionName)
            } else {
                names[sessionName] = label
            }
            tmux.tabNames = names.isEmpty ? nil : names
            link.tmuxLink = tmux
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .reorderTerminalTab(let cardId, let sessionName, let beforeSession):
            guard var link = state.links[cardId],
                  var tmux = link.tmuxLink,
                  var extras = tmux.extraSessions,
                  let fromIndex = extras.firstIndex(of: sessionName) else { return [] }
            extras.remove(at: fromIndex)
            if let before = beforeSession, let toIndex = extras.firstIndex(of: before) {
                extras.insert(sessionName, at: toIndex)
            } else {
                extras.append(sessionName)
            }
            tmux.extraSessions = extras
            link.tmuxLink = tmux
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        // MARK: Background Reconciliation

        case .rushQueuesScanned(let queues):
            let nonEmpty = queues.filter { !$0.value.isEmpty }
            if state.rushQueues != nonEmpty { state.rushQueues = nonEmpty }
            return []

        case .rushNeedsScanned(let needs):
            if state.rushNeeds != needs { state.rushNeeds = needs }
            return []

        case .claudeProcessesScanned(let processes):
            if state.claudeProcesses != processes { state.claudeProcesses = processes }
            return []

        case .rushLimitsScanned(let limits):
            if state.rushLimits != limits { state.rushLimits = limits }
            return []

        case .slashCommandsLoaded(let cardId, let commands):
            if state.slashCommands[cardId] != commands { state.slashCommands[cardId] = commands }
            return []

        case .rushQueueRead(let sessionName, let queue):
            if state.rushQueues[sessionName] ?? [] != queue {
                state.rushQueues[sessionName] = queue.isEmpty ? nil : queue
            }
            return []

        case .tmuxLivenessScanned(let live):
            if state.tmuxSessions != live { state.tmuxSessions = live }

            var linksChanged = false
            var removedSessionNames: [String] = []
            for (id, var link) in state.links {
                guard link.tmuxLink != nil, link.isLaunching != true,
                      !link.manualOverrides.tmuxSession, state.isOwnedLocally(link) else { continue }
                // A remote card whose machine is paused or unreachable is not
                // in the scan; its tmux session is still there.
                if let remote = link.remote, link.isRemote,
                   state.remoteMachineStates[remote.machineName]?.isConnected != true { continue }
                let before = link.tmuxLink?.allSessionNames ?? []
                guard CardReconciler.applyTmuxLiveness(to: &link, liveTmuxNames: live) else { continue }
                let after = link.tmuxLink?.allSessionNames ?? []
                removedSessionNames.append(contentsOf: before.filter { !after.contains($0) })
                link.updatedAt = .now
                state.links[id] = link
                linksChanged = true
            }
            guard linksChanged else { return [] }

            KanbanCodeLog.info(
                "reconcile",
                "tmux liveness: cleared \(removedSessionNames.count) dead session(s): \(removedSessionNames.prefix(5).joined(separator: ", "))\(removedSessionNames.count > 5 ? ", …" : "")"
            )
            var effects: [Effect] = [.persistLinks(Array(state.links.values))]
            if !removedSessionNames.isEmpty {
                effects.append(.cleanupTerminalCache(sessionNames: removedSessionNames))
            }
            return effects

        case .reconciled(let result):

            // Equality-gated assignments — only trigger @Observable change notifications
            // for fields that actually differ. Prevents unnecessary SwiftUI re-renders
            // when reconciliation produces the same data as the previous cycle.
            //
            // NOTE: configuredProjects, excludedPaths, and globalRemoteSettings are
            // NOT updated from the reconciled result. Reconcile captures them at the
            // start (~250ms ago) and a concurrent addProject would be reverted.
            // settingsLoaded is the only action that updates them.
            if state.tmuxSessions != result.tmuxSessions { state.tmuxSessions = result.tmuxSessions }
            if state.openGoalSessions != result.openGoalSessions { state.openGoalSessions = result.openGoalSessions }
            if state.discoveredProjectPaths != result.discoveredProjectPaths { state.discoveredProjectPaths = result.discoveredProjectPaths }

            // Rebuild sessions map
            let newSessions = Dictionary(
                result.sessions.map { ($0.id, $0) },
                uniquingKeysWith: { a, _ in a }
            )
            if state.sessions != newSessions {
                state.sessions = newSessions
            }
            if state.activityMap != result.activityMap {
                state.activityMap = result.activityMap
            }

            // Merge reconciled links using last-writer-wins on updatedAt.
            // Reconciliation takes seconds of async work. Any in-memory changes
            // made during that window (launch, create terminal, move card) have a
            // newer updatedAt than the stale snapshot the reconciler used.
            var mergedLinks = state.links
            var preservedIds: Set<String> = []
            // Worktrees of deleted cards. Deleting a card leaves its worktree
            // on disk, and the reconciler would make a new card for it as an
            // orphan on the next pass.
            let deletedWorktreePaths = Set(state.tombstones.values.compactMap { $0.worktreeLink?.path })
            for reconciledLink in result.links {
                var link = reconciledLink
                // Skip cards deliberately deleted during this reconciliation cycle
                if state.deletedCardIds.contains(link.id) {
                    continue
                }
                // Skip a new orphan-worktree card for a deleted card's worktree.
                // A session started in that worktree still gets its card.
                if mergedLinks[link.id] == nil, link.source == .discovered,
                   link.sessionLink == nil, link.tmuxLink == nil,
                   let path = link.worktreeLink?.path, deletedWorktreePaths.contains(path) {
                    continue
                }
                // Skip cards whose session was deliberately deleted
                if let sessionId = link.sessionLink?.sessionId, state.deletedSessionIds.contains(sessionId) {
                    continue
                }
                if let existing = mergedLinks[link.id] {
                    // A card another master runs is its owner's to update,
                    // except for the pull requests the polling master finds.
                    if !state.isOwnedLocally(existing) {
                        if state.isPRPollingLeader {
                            let prs = LinkSync.mergedPRLinks(current: existing, polled: link.prLinks)
                            if prs != existing.prLinks {
                                var updated = existing
                                updated.prLinks = prs
                                mergedLinks[link.id] = updated
                            }
                        }
                        continue
                    }
                    link.parentCardId = existing.parentCardId
                    link.modelOverride = existing.modelOverride
                    link.modelVariantOverride = existing.modelVariantOverride
                    link.selfCompactContextThresholdTokens = existing.selfCompactContextThresholdTokens
                    // The machine record is written by the supervisor, never
                    // by the reconciler. A snapshot taken before the machine
                    // was assigned must not take it away again.
                    if link.remote == nil, let remote = existing.remote {
                        link.remote = remote
                        link.isRemote = existing.isRemote
                    }
                    // Manual ordering is UI-owned: the reconciler only ever echoes
                    // back whatever links.json held when it took its snapshot. A
                    // drag that lands mid-cycle carries no updatedAt bump (it would
                    // reset every "x ago" label in the column), so last-writer-wins
                    // cannot protect it and the card would visibly jump back.
                    link.sortOrder = existing.sortOrder
                    link.pinnedSortOrder = existing.pinnedSortOrder
                    if existing.isLaunching == true {
                        // Check if activity hook has confirmed the session is running.
                        // A card on a machine keeps the flag until its launch
                        // reports: its mirrored transcript looks active as
                        // soon as the bridge reconnects, long before the
                        // session is back. So does a launch that is still
                        // reporting progress, and a resume whose old
                        // transcript only says the session it replaces ended.
                        let activity = result.activityMap[existing.sessionLink?.sessionId ?? ""]
                        let stillReporting = state.launchStep(link.id) != nil
                        if let activity, activity != .ended, activity != .stale, existing.remote == nil, !stillReporting {
                            // Activity detected — clear isLaunching, let column recomputation run
                            var cleared = existing
                            cleared.isLaunching = nil
                            mergedLinks[link.id] = cleared
                            KanbanCodeLog.info("store", "Cleared isLaunching on card=\(link.id.prefix(12)) (activity=\(activity))")
                            continue
                        }
                        // Stale launch timeout: clear isLaunching after 30s
                        // (crash recovery). The in-memory link is kept, so
                        // everything the launch wrote so far (machine, worktree)
                        // survives; only the flag goes.
                        if Date.now.timeIntervalSince(existing.updatedAt) > 30 {
                            var cleared = existing
                            cleared.isLaunching = nil
                            cleared.updatedAt = .now
                            mergedLinks[link.id] = cleared
                            KanbanCodeLog.info("store", "Cleared stale isLaunching on card=\(link.id.prefix(12))")
                            continue
                        }
                        // Still launching, no activity yet — preserve
                        preservedIds.insert(link.id)
                        continue
                    }
                    // In-memory state is newer → preserve it, skip stale reconciled data.
                    // The next reconciliation cycle (5s) will incorporate these changes.
                    if existing.updatedAt > link.updatedAt {
                        preservedIds.insert(link.id)
                        continue
                    }
                }
                mergedLinks[link.id] = link
            }

            // Honor reconciler removals for bare orphan worktree cards.
            //
            // `mergedLinks` starts from full in-memory state so concurrent edits
            // survive an async reconcile. That also means cards removed by the
            // reconciler stay alive unless the reducer explicitly drops them.
            // When worktree branches are refreshed by path, several stale orphan
            // worktree cards can collapse to one keeper in `CardReconciler`. If
            // we keep the removed orphans here, the next reconcile sees them
            // again, logs the same branch-change/dedup work every few seconds,
            // and creates avoidable UI hitches.
            // Headless cards in a globally excluded folder go: discovery no
            // longer tracks their sessions.
            let exclusion = state.pathExclusion
            if !exclusion.isEmpty {
                var dropped = 0
                for (id, link) in mergedLinks
                where link.isLaunching != true && state.isOwnedLocally(link)
                    && exclusion.matches(link.projectPath)
                    && (link.isUnclaimedHeadless
                        // A card made before its session was known to be
                        // headless (an Agent SDK run) never got the flag.
                        || (!link.isClaimed && link.sessionLink.map {
                            result.excludedHeadlessSessionIds.contains($0.sessionId) } == true)) {
                    mergedLinks.removeValue(forKey: id)
                    dropped += 1
                }
                if dropped > 0 {
                    KanbanCodeLog.info("store", "Dropped \(dropped) headless card(s) in excluded folders")
                }
            }

            let reconciledIds = Set(result.links.map(\.id))
            for (id, link) in mergedLinks {
                guard !reconciledIds.contains(id),
                      state.isOwnedLocally(link),
                      link.sessionLink == nil,
                      link.source != .manual,
                      link.name == nil,
                      link.worktreeLink != nil
                else { continue }
                mergedLinks.removeValue(forKey: id)
                KanbanCodeLog.info("store", "Dropped reconciler-removed orphan \(id.prefix(12))")
            }

            // A card merged into another with the same session goes, or the
            // next pass finds the pair again and merges it again.
            for (id, keeperId) in result.mergedDuplicates.sorted(by: { $0.key < $1.key }) {
                guard let link = mergedLinks[id], mergedLinks[keeperId] != nil,
                      state.isOwnedLocally(link), link.isLaunching != true else { continue }
                mergedLinks.removeValue(forKey: id)
                KanbanCodeLog.info("store", "Dropped duplicate-session card \(id.prefix(12)), merged into \(keeperId.prefix(12))")
            }

            if !preservedIds.isEmpty {
                KanbanCodeLog.info("store", "Preserved \(preservedIds.count) card(s) modified during reconciliation")
            }

            // Absorb orphan worktree cards (worktreeLink but no sessionLink) into
            // cards that have a session on the same branch. Multiple sessions on the
            // same branch are legitimate (e.g., forked tasks) and must NOT be merged.
            var branchToIds: [String: [String]] = [:]
            for (id, link) in mergedLinks where state.isOwnedLocally(link) {
                if let branch = link.worktreeLink?.branch, !branch.isEmpty {
                    branchToIds[branch, default: []].append(id)
                }
            }
            for (branch, ids) in branchToIds where ids.count > 1 {
                // Split into "real" cards (have a session or were manually created) vs orphans
                let realIds = ids.filter { id in
                    let l = mergedLinks[id]!
                    return l.sessionLink != nil || l.source == .manual || l.name != nil
                }
                let orphanIds = ids.filter { id in
                    let l = mergedLinks[id]!
                    return l.sessionLink == nil && l.source != .manual && l.name == nil
                }
                guard !orphanIds.isEmpty else { continue } // all legitimate — no dedup needed

                // Pick a keeper among real cards (or the first orphan if no real cards)
                let keeperId = realIds.first ?? orphanIds.first!
                var keeper = mergedLinks[keeperId]!

                // Remove all orphans (transfer their data to keeper first)
                for orphanId in orphanIds where orphanId != keeperId {
                    if let orphan = mergedLinks[orphanId] {
                        if keeper.worktreeLink == nil { keeper.worktreeLink = orphan.worktreeLink }
                        if keeper.tmuxLink == nil { keeper.tmuxLink = orphan.tmuxLink }
                        KanbanCodeLog.info("store", "Dedup: absorbing orphan \(orphanId.prefix(12)) (branch=\(branch)) into \(keeperId.prefix(12))")
                    }
                    mergedLinks.removeValue(forKey: orphanId)
                }
                mergedLinks[keeperId] = keeper
            }

            // Recompute columns for cards NOT mid-launch and NOT preserved.
            // Preserved cards have stale tmux/activity data — skip them until
            // the next reconciliation cycle picks up their current state.
            let liveTmuxNames = result.tmuxSessions
            deduplicatePrimaryTmuxLinks(&mergedLinks, liveTmuxNames: liveTmuxNames, localMachine: state.localMachineId)

            let workingParents = SubagentHierarchy.parentsWithWorkingChildren(in: mergedLinks.values)
            for (id, var link) in mergedLinks
            where link.isLaunching != true && !preservedIds.contains(id) && state.isOwnedLocally(link) {
                let activity = result.activityMap[link.sessionLink?.sessionId ?? ""]
                let hasTmux = link.tmuxLink.map { tmux in
                    // Shell-only terminals don't count as "active work" for column assignment
                    guard tmux.isShellOnly != true else { return false }
                    return tmux.allSessionNames.contains(where: { liveTmuxNames.contains($0) })
                } ?? false
                let hasWorktree = link.worktreeLink?.branch != nil

                // Clear manual column override when we have definitive data.
                // Backlog is sticky — the user explicitly parked this card.
                // So is a drag out of Done while its pull requests are all
                // merged: activity would only put it straight back.
                let draggedOutOfDone = link.allPRsDone && link.column != .done && hasTmux
                if link.manualOverrides.column && link.column != .backlog && !draggedOutOfDone {
                    if activity != nil && activity != .stale {
                        link.manualOverrides.column = false
                    } else if link.tmuxLink != nil && !hasTmux {
                        link.tmuxLink = nil
                        link.manualOverrides.column = false
                    }
                }

                UpdateCardColumn.update(
                    link: &link,
                    activityState: activity,
                    hasWorktree: hasWorktree || hasTmux,
                    hasLiveSession: hasTmux,
                    hasRunningShell: (state.cardMemory[link.id]?.runningShells ?? 0) > 0,
                    hasOpenGoal: link.sessionLink.map { state.openGoalSessions.contains($0.sessionId) } ?? false,
                    hasWorkingChild: workingParents.contains(id)
                )

                // Copy session's firstPrompt into link.promptBody
                if link.promptBody == nil,
                   let sessionId = link.sessionLink?.sessionId,
                   let session = newSessions[sessionId],
                   let firstPrompt = session.firstPrompt, !firstPrompt.isEmpty {
                    link.promptBody = firstPrompt
                }

                mergedLinks[id] = link
            }

            let linksChanged = state.links != mergedLinks
            if linksChanged {
                state.links = mergedLinks
            }
            state.lastRefresh = Date()
            if state.isLoading { state.isLoading = false }

            // Validate selected card still exists
            if let selectedId = state.selectedCardId,
               !mergedLinks.keys.contains(selectedId) {
                state.selectedCardId = nil
            }


            return linksChanged ? [.persistLinks(Array(mergedLinks.values))] : []

        case .gitHubIssuesUpdated(let updatedLinks):
            let updatedIds = Set(updatedLinks.map(\.id))
            for link in updatedLinks {
                // Don't overwrite cards modified since the GitHub refresh started
                if let existing = state.links[link.id], existing.updatedAt > link.updatedAt {
                    continue
                }
                state.links[link.id] = link
            }
            // Remove stale GitHub issues no longer in the fetched set
            for (id, link) in state.links {
                if link.source == .githubIssue, link.column == .backlog, !updatedIds.contains(id) {
                    state.links.removeValue(forKey: id)
                }
            }
            state.lastGitHubRefresh = Date()
            return [.persistLinks(Array(state.links.values))]

        case .activityChanged(let activityMap):
            // Lightweight column update — no full reconciliation, just activity → column
            let previousActivity = state.activityMap
            let changed = applyActivityToColumns(state, activityMap: activityMap, only: nil)
            if state.activityMap != activityMap { state.activityMap = activityMap }
            var effects = titleRefinementEffects(
                state: state, previous: previousActivity, updated: activityMap)
            if changed { effects.append(.persistLinks(Array(state.links.values))) }
            return effects

        case .sessionActivityChanged(let updates):
            // Same as .activityChanged, limited to the sessions in `updates`.
            guard !updates.isEmpty else { return [] }
            let previousActivity = state.activityMap
            var merged = state.activityMap
            for (sessionId, activity) in updates {
                if activity == .stale { merged[sessionId] = nil } else { merged[sessionId] = activity }
            }
            let changed = applyActivityToColumns(state, activityMap: merged, only: Set(updates.keys))
            if state.activityMap != merged { state.activityMap = merged }
            var effects = titleRefinementEffects(
                state: state, previous: previousActivity, updated: merged)
            if changed { effects.append(.persistLinks(Array(state.links.values))) }
            return effects

        // MARK: Busy State

        case .setBusy(let cardId, let busy):
            if busy {
                state.busyCards.insert(cardId)
            } else {
                state.busyCards.remove(cardId)
            }
            return []

        // MARK: Settings / Misc

        case .settingsLoaded(let projects, let excludedPaths, let remote, let remoteMode, let boxd, let sessionExclusion):
            let filterChanged = state.excludedPaths != excludedPaths || state.sessionExclusion != sessionExclusion
            state.configuredProjects = projects
            state.excludedPaths = excludedPaths
            state.sessionExclusion = sessionExclusion
            state.globalRemoteSettings = remote
            state.remoteMode = remoteMode
            state.boxdSettings = boxd
            if filterChanged { state.rebuildCards() }
            return []

        // MARK: Remote machines

        case .remoteMachineAssigned(let cardId, let remote):
            guard var link = state.links[cardId] else { return [] }
            link.remote = remote
            link.isRemote = true
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .remoteMachineStateChanged(let machineName, let machineState):
            if case .destroyed = machineState {
                state.remoteMachineStates[machineName] = nil
            } else {
                state.remoteMachineStates[machineName] = machineState
            }
            var effects: [Effect] = []
            for id in state.cardIds(onMachine: machineName) {
                guard var link = state.links[id], var remote = link.remote else { continue }
                switch machineState {
                case .paused(let reason):
                    remote.pausedReason = reason
                    remote.pausedAt = .now
                    remote.lastStatus = "standby"
                case .connected, .connecting:
                    remote.pausedReason = nil
                    remote.pausedAt = nil
                    remote.lastStatus = "running"
                case .unreachable, .reconnecting:
                    break
                case .destroyed:
                    link.remote = nil
                    link.isRemote = false
                    link.updatedAt = .now
                    state.links[id] = link
                    effects.append(.upsertLink(link))
                    continue
                }
                guard remote != link.remote else { continue }
                link.remote = remote
                link.updatedAt = .now
                state.links[id] = link
                effects.append(.upsertLink(link))
            }
            return effects

        case .stopRemoteMachine(let cardId, let reason):
            guard let remote = state.links[cardId]?.remote, remote.mode == .boxd else { return [] }
            return [.stopRemoteMachine(machineName: remote.machineName, reason: reason)]

        case .destroyRemoteMachine(let cardId):
            guard var link = state.links[cardId], let remote = link.remote, remote.mode == .boxd else { return [] }
            var effects: [Effect] = []
            if let tmux = link.tmuxLink {
                effects.append(.killTmuxSessions(tmux.allSessionNames))
                effects.append(.cleanupTerminalCache(sessionNames: tmux.allSessionNames))
                link.tmuxLink = nil
                link.isLaunching = nil
            }
            effects.append(contentsOf: releaseRemoteMachine(of: &link, in: state, destroy: true))
            state.links[cardId] = link
            effects.insert(.upsertLink(link), at: 0)
            return effects

        case .localMachineLoaded(let identity):
            state.localMachineId = identity.id
            state.localMachineName = identity.name
            state.localMachineAlwaysOn = identity.alwaysOn == true
            return []

        case .knownMachineNamesLoaded(let names):
            // A name a peer reported this run is newer than the stored one.
            let merged = names.merging(state.knownMachineNames) { _, live in live }
            if merged != state.knownMachineNames { state.knownMachineNames = merged }
            return []

        case .peerLinksMerged(let peer, let links):
            return reducePeerLinksMerged(state: state, peer: peer, incoming: links)

        case .peerRepoSlugsLoaded(_, let slugs):
            for (path, slug) in slugs { state.peerRepoSlugs[path] = slug }
            return []

        case .localProjectSlugsResolved(let slugs):
            guard state.localProjectSlugs != slugs else { return [] }
            state.localProjectSlugs = slugs
            return []

        case .peerStatusChanged(let status):
            if state.peerStatuses[status.peerId] != status { state.peerStatuses[status.peerId] = status }
            if let machine = status.machine, !machine.name.isEmpty,
               state.knownMachineNames[machine.id] != machine.name {
                state.knownMachineNames[machine.id] = machine.name
                return [.persistKnownMachineNames(state.knownMachineNames)]
            }
            return []

        case .peerTranscriptsMirrored(let paths):
            let merged = state.peerTranscriptPaths.merging(paths) { _, new in new }
            if merged != state.peerTranscriptPaths { state.peerTranscriptPaths = merged }
            return []

        case .peerTranscriptCopiesFound(let paths):
            let merged = state.peerTranscriptPaths.merging(paths) { current, _ in current }
            if merged != state.peerTranscriptPaths { state.peerTranscriptPaths = merged }
            return []

        case .peerActivityScanned(let cards):
            if state.peerCards != cards { state.peerCards = cards }
            return []

        case .peerCardRead(let cardId, let card):
            if state.peerCards[cardId] != card { state.peerCards[cardId] = card }
            return []

        case .openConversation(let cardId, let conversationId):
            if state.openConversations[cardId] != conversationId { state.openConversations[cardId] = conversationId }
            return []

        case .conversationsLoaded(let cardId, let conversations):
            if conversations.isEmpty {
                if state.conversations[cardId] != nil { state.conversations[cardId] = nil }
            } else if state.conversations[cardId] != conversations {
                state.conversations[cardId] = conversations
            }
            return []

        case .releaseCardOwnership(let cardId, let machine):
            guard var link = state.links[cardId], state.isOwnedLocally(link),
                  machine != state.localMachineId, link.isLaunching != true
            else { return [] }
            link.ownerMachine = machine
            link.migrating = true
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .adoptCard(let cardId, let sessionLink, let worktreeLink, let projectPath):
            guard var link = state.links[cardId], link.ownerMachine == state.localMachineId,
                  !state.localMachineId.isEmpty
            else { return [] }
            state.cardStarts[cardId] = nil
            link.migrating = nil
            link.tmuxLink = nil
            link.remote = nil
            link.isRemote = false
            link.isLaunching = nil
            if let sessionLink { link.sessionLink = sessionLink }
            if let worktreeLink { link.worktreeLink = worktreeLink }
            if let projectPath { link.projectPath = projectPath }
            link.updatedAt = .now
            state.links[cardId] = link
            return [.upsertLink(link)]

        case .remoteMachineDestroyed(let machineName):
            state.remoteMachineStates[machineName] = nil
            state.notice = Notice("Machine \(machineName) destroyed", kind: .success)
            var effects: [Effect] = []
            for id in state.cardIds(onMachine: machineName) {
                guard var link = state.links[id] else { continue }
                link.remote = nil
                link.isRemote = false
                if link.tmuxLink != nil {
                    effects.append(.cleanupTerminalCache(sessionNames: link.tmuxLink?.allSessionNames ?? []))
                    link.tmuxLink = nil
                    link.isLaunching = nil
                }
                link.updatedAt = .now
                state.links[id] = link
                effects.append(.upsertLink(link))
            }
            return effects

        case .setError(let message):
            state.notice = message.map { Notice($0) }
            return []

        case .conversationMessageSent(let cardId, let prompt):
            var outbox = state.conversationOutbox[cardId] ?? []
            outbox.removeAll { $0.id == prompt.id }
            outbox.append(prompt)
            state.conversationOutbox[cardId] = outbox
            return []

        case .conversationMessagesDelivered(let cardId, let promptIds):
            guard var outbox = state.conversationOutbox[cardId] else { return [] }
            outbox.removeAll { promptIds.contains($0.id) }
            state.conversationOutbox[cardId] = outbox.isEmpty ? nil : outbox
            return []

        case .promptSendFailed(let cardId, let prompt, let message):
            if var outbox = state.conversationOutbox[cardId] {
                outbox.removeAll { $0.id == prompt.id }
                state.conversationOutbox[cardId] = outbox.isEmpty ? nil : outbox
            }
            var failed = state.failedPrompts[cardId] ?? []
            failed.removeAll { $0.id == prompt.id }
            failed.append(FailedPrompt(prompt: prompt, message: message))
            state.failedPrompts[cardId] = failed
            return [.journalQueuedPrompt(cardId: cardId, prompt: prompt, reason: .failed)]

        case .dismissFailedPrompt(let cardId, let promptId):
            guard var failed = state.failedPrompts[cardId] else { return [] }
            failed.removeAll { $0.id == promptId }
            state.failedPrompts[cardId] = failed.isEmpty ? nil : failed
            return []

        case .setNotice(let message, let kind):
            state.notice = message.map { Notice($0, kind: kind) }
            return []

        case .setRateLimitedRepos(let repos):
            guard state.rateLimitedRepos != repos else { return [] }
            state.rateLimitedRepos = repos
            return []

        case .setSelectedProject(let path):
            state.selectedProjectPath = path
            return []

        case .projectRelocated(let oldPath, let newPath):
            state.configuredProjects = state.configuredProjects.map {
                $0.path == oldPath ? ProjectRelocation.relocate($0, to: newPath) : $0
            }
            if let selected = state.selectedProjectPath,
               let moved = ProjectRelocation.relocate(selected, from: oldPath, to: newPath) {
                state.selectedProjectPath = moved
            }
            var effects: [Effect] = []
            for (id, link) in state.links {
                guard var moved = ProjectRelocation.relocate(link, from: oldPath, to: newPath) else { continue }
                moved.updatedAt = .now
                state.links[id] = moved
                effects.append(.upsertLink(moved))
                // A running session still writes to its old transcript, so
                // only stopped cards take theirs along.
                if moved.tmuxLink == nil,
                   moved.worktreeLink == nil,
                   let sessionId = moved.sessionLink?.sessionId,
                   let sessionPath = moved.sessionLink?.sessionPath,
                   ProjectRelocation.transcriptNeedsMove(moved, from: oldPath) {
                    effects.append(.moveSessionFile(
                        cardId: id, sessionId: sessionId, oldPath: sessionPath, newProjectPath: newPath
                    ))
                }
            }
            KanbanCodeLog.info("store", "ProjectRelocated: \(oldPath) → \(newPath), \(effects.count) effects")
            return effects

        case .setLoading(let loading):
            state.isLoading = loading
            return []

        case .setIsRefreshingBacklog(let refreshing):
            state.isRefreshingBacklog = refreshing
            return []
        }
    }
}

// MARK: - BoardStore

/// Cheap stat()-based fingerprint that detects both worktree add/remove
/// (parent dir mtime) and branch checkout inside an existing worktree
/// (per-worktree HEAD mtime).
struct WorktreeCacheFingerprint: Equatable, Sendable {
    let parentMtime: Date?
    let maxHeadMtime: Date?

    static func capture(repoRoot: String) -> WorktreeCacheFingerprint {
        let fm = FileManager.default
        let parent = (repoRoot as NSString).appendingPathComponent(".git/worktrees")
        let parentMtime = (try? fm.attributesOfItem(atPath: parent))?[.modificationDate] as? Date
        var maxHead: Date?
        if let entries = try? fm.contentsOfDirectory(atPath: parent) {
            for name in entries {
                let head = (parent as NSString).appendingPathComponent("\(name)/HEAD")
                guard let m = (try? fm.attributesOfItem(atPath: head))?[.modificationDate] as? Date else { continue }
                if maxHead == nil || m > maxHead! { maxHead = m }
            }
        }
        return WorktreeCacheFingerprint(parentMtime: parentMtime, maxHeadMtime: maxHead)
    }
}

/// The main store. Replaces BoardState as the single source of truth.
/// All mutations go through dispatch() → Reducer → Effects.
@Observable
@MainActor
public final class BoardStore: @unchecked Sendable {
    public private(set) var state: AppState
    private let effectHandler: EffectHandler

    /// Whether this master has read its own links.json. Until then the
    /// board is not this machine's set: peer pages wait in
    /// `pendingPeerPages`, and no full rewrite of links.json or
    /// tombstones.json runs, so a peer's set can never replace the file.
    public private(set) var localLinksLoaded = false
    private var pendingPeerPages: [(peer: String, links: [Link])] = []
    private var localLinksLoad: Task<Bool, Never>?

    // Dependencies for reconciliation
    private var isReconciling = false
    private var lastGHLookup: ContinuousClock.Instant = .now - .seconds(600)
    private var ghRateLimitedUntil: ContinuousClock.Instant = .now
    private var lastAutoBranchDiscovery: ContinuousClock.Instant = .now - .seconds(120)
    private var lastAutoBranchDiscoveryByCard: [String: ContinuousClock.Instant] = [:]
    /// Bytes of each background-agent transcript already scanned for branches.
    private var subagentScanOffsets: [String: Int] = [:]
    public var appIsActive: Bool = true

    /// Whether sessions found on disk that no card knows become cards (in
    /// All Sessions). A headless master turns it off: it only follows the
    /// sessions it launched or adopted, not those another master runs here.
    public var adoptsDiscoveredSessions = true

    /// Takes the actions on a card another master owns that must run there
    /// (prompts, queue); returns true when it took the action.
    public var foreignCardHandler: (@MainActor (Action) -> Bool)?
    /// True between NSWorkspace willSleep and didWake (set by the app layer).
    /// Reconciles are skipped while the machine sleeps: overnight maintenance
    /// (dark) wakes otherwise fire the refresh timer every few minutes, each
    /// pass spawning discovery work and dozens of gh subprocesses all night.
    public var isSystemSleeping: Bool = false
    /// Cached worktree results by repo root. The fingerprint pairs the
    /// `.git/worktrees/` dir mtime (changes on add/remove) with the max
    /// `.git/worktrees/<name>/HEAD` mtime (changes when Claude does
    /// `git checkout -b` inside an existing worktree). Without the HEAD piece
    /// the cache stays stale across branch switches and reconciler section
    /// B1.5 never picks up Claude's renamed branch — leaving cards unlinked
    /// from PRs whose branch differs from the worktree dir name.
    private var worktreeCache: [String: (fingerprint: WorktreeCacheFingerprint, worktrees: [Worktree])] = [:]
    /// The background GitHub fetch in flight, if any. Reconcile passes never
    /// wait on it: they apply `cachedPRsByBranch`/`cachedPRsByRepoAndNumber`
    /// from the last completed fetch and move on.
    private var prFetchTask: Task<Void, Never>?

    /// Session names seen by the previous reconcile pass, nil before the
    /// first scan. Sudden disappearances point at an outside kill and get
    /// captured by SessionDeathRecorder while the unified log still has
    /// the evidence.
    private var lastTmuxSessionNames: Set<String>?
    private var cachedPRsByBranch: [String: PullRequest] = [:]
    /// GitHub repository ("host/owner/name") of the project paths of the
    /// cards this master runs, served to peers with the links.
    public private(set) var localRepoSlugs: [String: String] = [:]
    /// Roots whose repository did not resolve, with the time of the try.
    private var unresolvedRepoRoots: [String: Date] = [:]
    private var cachedPRsByRepoAndNumber: [String: [Int: PullRequest]] = [:]
    /// "host/owner/name" → number → PR, for pull requests routed by the
    /// repository their own URL names rather than by the card's project.
    private var cachedPRsByRepoKeyAndNumber: [String: [Int: PullRequest]] = [:]
    private let discovery: SessionDiscovery
    private let coordinationStore: CoordinationStore
    private let activityDetector: (any ActivityDetector)?
    private let settingsStore: SettingsStore?
    private let ghAdapter: GhCliAdapter?
    private let worktreeAdapter: GitWorktreeAdapter?
    private let tmuxAdapter: TmuxManagerPort?

    public let sessionStore: SessionStore

    public init(
        effectHandler: EffectHandler,
        discovery: SessionDiscovery,
        coordinationStore: CoordinationStore,
        activityDetector: (any ActivityDetector)? = nil,
        settingsStore: SettingsStore? = nil,
        ghAdapter: GhCliAdapter? = nil,
        worktreeAdapter: GitWorktreeAdapter? = nil,
        tmuxAdapter: TmuxManagerPort? = nil,
        sessionStore: SessionStore = ClaudeCodeSessionStore()
    ) {
        self.state = AppState()
        self.effectHandler = effectHandler
        self.discovery = discovery
        self.coordinationStore = coordinationStore
        self.activityDetector = activityDetector
        self.settingsStore = settingsStore
        self.ghAdapter = ghAdapter
        self.worktreeAdapter = worktreeAdapter
        self.tmuxAdapter = tmuxAdapter
        self.sessionStore = sessionStore
    }

    /// The queues of the rush hosts in a session scan, by session name.
    nonisolated static func rushQueues(in sessions: [TmuxSession]) -> [String: [String]] {
        var queues: [String: [String]] = [:]
        for session in sessions {
            if let queue = session.rushQueue, !queue.isEmpty { queues[session.name] = queue }
        }
        return queues
    }

    /// The usage limits rush hosts in a session scan stopped on, by session name.
    nonisolated static func rushLimits(in sessions: [TmuxSession]) -> [String: RemoteUsageLimit] {
        var limits: [String: RemoteUsageLimit] = [:]
        for session in sessions {
            if let limit = session.rushLimit { limits[session.name] = limit }
        }
        return limits
    }

    /// What the blocked rush hosts in a session scan wait on, by session name.
    nonisolated static func rushNeeds(in sessions: [TmuxSession]) -> [String: String] {
        var needs: [String: String] = [:]
        for session in sessions {
            if let need = session.rushNeeds, !need.isEmpty { needs[session.name] = need }
        }
        return needs
    }

    /// Dispatch an action. Reducer runs synchronously, effects run async.
    public func dispatch(_ action: Action) {
        if let foreignCardHandler, foreignCardHandler(action) { return }
        if deferUntilLocalLinksLoad(action) { return }
        // Mirror gives the case name without serializing associated values.
        let actionName = Mirror(reflecting: action).children.first?.label ?? String(describing: action)
        LastDispatchedAction.shared.set(actionName)
        UsageLog.recordAction(actionName)
        #if canImport(os)
        let sp = PerfSignposts.store
        let spID = sp.makeSignpostID()
        let dispatchState = sp.beginInterval("dispatch", id: spID, "\(actionName, privacy: .public)")
        #endif
        let t = DispatchTime.now().uptimeNanoseconds
        let effects = guardedEffects(Reducer.reduce(state: state, action: action))
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - t) / 1_000_000
        if totalMs > 16 {
            KanbanCodeLog.info("dispatch-perf", String(format: "dispatch(%@): %.1fms", actionName, totalMs))
        }
        #if canImport(os)
        let effectsState = sp.beginInterval("effects", id: spID, "\(effects.count) effects")
        #endif
        for effect in effects {
            Task { [weak self] in
                guard let self else { return }
                await self.effectHandler.execute(effect, dispatch: self.dispatch)
            }
        }
        #if canImport(os)
        sp.endInterval("effects", effectsState)
        sp.endInterval("dispatch", dispatchState)
        #endif
    }

    /// Dispatch an action and wait for all its effects to complete.
    public func dispatchAndWait(_ action: Action) async {
        if deferUntilLocalLinksLoad(action) { return }
        UsageLog.recordAction(Mirror(reflecting: action).children.first?.label ?? String(describing: action))
        let effects = guardedEffects(Reducer.reduce(state: state, action: action))
        await withTaskGroup(of: Void.self) { group in
            for effect in effects {
                group.addTask { [weak self] in
                    guard let self else { return }
                    await self.effectHandler.execute(effect, dispatch: self.dispatch)
                }
            }
        }
    }

    /// Holds a peer page back until this master has read its own links: a
    /// page merged into the empty board of a starting master would be
    /// persisted as the whole of links.json.
    private func deferUntilLocalLinksLoad(_ action: Action) -> Bool {
        guard !localLinksLoaded, case .peerLinksMerged(let peer, let links) = action else { return false }
        pendingPeerPages.append((peer, links))
        return true
    }

    /// Drops the full rewrites of links.json and tombstones.json while the
    /// local links are not loaded: the board then holds no more than what
    /// arrived since startup, and writing it would replace the file.
    private func guardedEffects(_ effects: [Effect]) -> [Effect] {
        guard !localLinksLoaded else { return effects }
        return effects.filter { effect in
            switch effect {
            case .persistLinks, .persistTombstones:
                KanbanCodeLog.warn("store", "Skipped a links.json rewrite before the local links loaded")
                return false
            default:
                return true
            }
        }
    }

    /// Reads this master's links.json and tombstones.json into the board,
    /// once. Concurrent callers share the same read. A card already on the
    /// board is newer than its copy on disk and is kept. Peer pages that
    /// arrived meanwhile are merged afterwards. Returns false when the file
    /// could not be read, so the caller does not act on a partial board.
    @discardableResult
    public func loadLocalLinks() async -> Bool {
        if localLinksLoaded { return true }
        if let localLinksLoad { return await localLinksLoad.value }
        let task = Task { @MainActor [self] () -> Bool in
            let t = ContinuousClock.now
            guard let cached = try? await coordinationStore.readLinks() else {
                KanbanCodeLog.warn("store", "Could not read links.json, the board waits for the next try")
                return false
            }
            let tombstones = (try? await coordinationStore.readTombstones()) ?? []
            for link in cached where state.links[link.id] == nil {
                state.links[link.id] = link
            }
            state.loadSyncState(tombstones: tombstones)
            state.rebuildCards()
            localLinksLoaded = true
            KanbanCodeLog.info("reconcile", "cached links: \(t.duration(to: .now)) (\(cached.count) links)")
            let pending = pendingPeerPages
            pendingPeerPages = []
            for page in pending {
                dispatch(.peerLinksMerged(peer: page.peer, links: page.links))
            }
            return true
        }
        localLinksLoad = task
        let loaded = await task.value
        if !loaded { localLinksLoad = nil }
        return loaded
    }

    // MARK: - Activity Refresh (fast path)

    /// Lightweight activity-only refresh. Queries the activity detector for all
    /// sessions with hook data and recomputes columns immediately — no discovery,
    /// no worktree scan, no PR fetch. Runs in <1ms.
    /// Targeted version for hook events: only the given sessions are polled
    /// and re-columned. A session the board has not discovered yet needs a
    /// full pass, which is requested here.
    public func refreshActivity(sessionIds: [String]) async {
        defer { LatencyMetrics.shared.hookWritesApplied() }
        guard let activityDetector else { return }
        guard !sessionIds.isEmpty else { return }
        var paths: [String: String] = [:]
        var unknown = false
        for id in sessionIds {
            if let path = state.sessions[id]?.jsonlPath {
                paths[id] = path
                reconciledForUnknown.remove(id)
            } else if reconciledForUnknown.insert(id).inserted {
                // Once per session: an excluded or headless session never
                // becomes known and must not cost a full pass per event.
                unknown = true
            }
        }
        if reconciledForUnknown.count > 512 { reconciledForUnknown.removeAll() }
        if !paths.isEmpty {
            let updates = await currentActivityUpdates(sessionPaths: paths, detector: activityDetector)
            var changed: [String: ActivityState] = [:]
            for (id, activity) in updates {
                let current = state.activityMap[id]
                if activity == .stale ? current != nil : current != activity { changed[id] = activity }
            }
            if !changed.isEmpty {
                KanbanCodeLog.info("activity", "hook refresh (targeted): \(changed.map { "\($0.key.prefix(8))=\($0.value)" }.joined(separator: ","))")
                dispatch(.sessionActivityChanged(changed))
            }
        }
        if unknown { await reconcile(rerunIfBusy: true) }
    }

    private nonisolated func currentActivityUpdates(
        sessionPaths: [String: String], detector: ActivityDetector
    ) async -> [String: ActivityState] {
        _ = await detector.pollActivity(sessionPaths: sessionPaths)
        var result: [String: ActivityState] = [:]
        for id in sessionPaths.keys { result[id] = await detector.activityState(for: id) }
        return result
    }

    public func refreshActivity() async {
        // Hook events were applied once this returns: closes the staleness sample.
        defer { LatencyMetrics.shared.hookWritesApplied() }
        guard let activityDetector else { return }
        if state.sessions.isEmpty {
            // Session discovery has not delivered yet (first reconcile still
            // running); there is nothing to map hook events onto.
            KanbanCodeLog.info("activity", "hook refresh skipped: no sessions yet")
            return
        }
        let activityMap = await currentActivityMap(
            sessions: Array(state.sessions.values),
            detector: activityDetector
        )
        if state.activityMap != activityMap {
            let started = activityMap.filter {
                $0.value == .activelyWorking && state.activityMap[$0.key] != .activelyWorking
            }.keys.map { $0.prefix(8) }.joined(separator: ",")
            let stopped = state.activityMap.filter {
                $0.value == .activelyWorking && activityMap[$0.key] != .activelyWorking
            }.keys.map { $0.prefix(8) }.joined(separator: ",")
            var transitions = ""
            if !started.isEmpty { transitions += " started=[\(started)]" }
            if !stopped.isEmpty { transitions += " stopped=[\(stopped)]" }
            KanbanCodeLog.info("activity", "hook refresh: \(activitySummary(activityMap))\(transitions)")
            dispatch(.activityChanged(activityMap))
        }
    }

    /// Runs off the main actor: it asks the detectors about every session,
    /// and each answer would otherwise hop back to the main thread.
    private nonisolated func currentActivityMap(
        sessions: [Session],
        detector: ActivityDetector
    ) async -> [String: ActivityState] {
        let sessionPaths: [String: String] = Dictionary(
            uniqueKeysWithValues: sessions.compactMap { session in
                guard let path = session.jsonlPath else { return nil }
                return (session.id, path)
            }
        )
        guard !sessionPaths.isEmpty else { return [:] }

        // Poll first to seed per-detector path/mtime caches, then ask for the
        // resolved state so hook-confirmed activity can still win for Claude and Gemini.
        _ = await detector.pollActivity(sessionPaths: sessionPaths)

        var activityMap: [String: ActivityState] = [:]
        for sessionId in sessionPaths.keys {
            let activity = await detector.activityState(for: sessionId)
            if activity != .stale {
                activityMap[sessionId] = activity
            }
        }
        return activityMap
    }

    /// Sessions of live cards with a pull request that have a `/goal` still
    /// open. A card without one goes to Waiting when it stops either way.
    private func currentOpenGoals(links: [Link], detector: ActivityDetector) async -> Set<String> {
        var open: Set<String> = []
        for link in links where !link.manuallyArchived && !link.prLinks.isEmpty {
            guard let sessionId = link.sessionLink?.sessionId else { continue }
            if await detector.openGoal(for: sessionId) { open.insert(sessionId) }
        }
        return open
    }

    private func activitySummary(_ activityMap: [String: ActivityState]) -> String {
        let working = activityMap.values.filter { $0 == .activelyWorking }.count
        let needsAttention = activityMap.values.filter { $0 == .needsAttention }.count
        let idle = activityMap.values.filter { $0 == .idleWaiting }.count
        let ended = activityMap.values.filter { $0 == .ended }.count
        return "\(activityMap.count) tracked, \(working) working, \(needsAttention) attention, \(idle) idle, \(ended) ended"
    }

    // MARK: - Eager settings load

    /// Load settings and cached links immediately — populates project list
    /// and cards before the full reconcile finishes.
    public func loadSettingsAndCache() async {
        if let store = settingsStore {
            if let settings = try? await store.read() {
                dispatch(.settingsLoaded(
                    projects: settings.projects,
                    excludedPaths: settings.globalView.excludedPaths,
                    remote: settings.remote,
                    remoteMode: settings.remoteMode,
                    boxd: settings.boxd,
                    sessionExclusion: settings.globalView.sessionExclusion
                ))
            }
        }
        // Also load cached links so cards appear instantly
        await loadLocalLinks()
    }

    // MARK: - Event sources

    /// Set by the hook file watcher once it is observing `hook-events.jsonl`.
    public var hookWatcherRunning = false
    /// Whether hook events are reliable enough for a slow fallback poll.
    public private(set) var eventSourcesHealthy = false

    /// Interval for the next full reconcile; see `ReconcilePolicy`.
    public var reconcileInterval: Duration {
        ReconcilePolicy.interval(appIsActive: appIsActive, eventSourcesHealthy: eventSourcesHealthy)
    }

    /// Re-checks which assistants have hooks installed (small file reads, off
    /// the main actor) and updates `reconcileInterval` accordingly.
    public func refreshEventSourceHealth() async {
        let enabled = ((try? await settingsStore?.read())?.enabledAssistants) ?? CodingAssistant.allCases
        let withSessions = Set(state.sessions.values.map(\.assistant))
        let watcher = hookWatcherRunning
        let installed = await Self.installedHooks(for: enabled)
        let healthy = ReconcilePolicy.eventSourcesHealthy(
            hookWatcherRunning: watcher,
            enabledAssistants: enabled,
            hooksInstalled: installed,
            assistantsWithSessions: withSessions
        )
        if healthy != eventSourcesHealthy {
            KanbanCodeLog.info("reconcile", "event sources \(healthy ? "healthy: fallback poll every \(ReconcilePolicy.eventDriven)" : "not healthy: fast poll")")
            eventSourcesHealthy = healthy
        }
    }

    private nonisolated static func installedHooks(for assistants: [CodingAssistant]) async -> Set<CodingAssistant> {
        Set(assistants.filter { $0.supportsHooks && HookManager.isInstalled(for: $0) })
    }

    /// Runs until cancelled: notices tmux sessions that were created or killed
    /// outside the app well before the next full reconcile.
    ///
    /// It only reads (`tmux list-sessions`), and only while a card has a tmux
    /// link. Dead sessions are cleared through `.tmuxLivenessScanned`; a new
    /// session name needs the full pass to be matched to a card.
    public func runTmuxWatch(activeInterval: Duration = .milliseconds(400),
                             backgroundInterval: Duration = .seconds(3)) async {
        guard let tmuxAdapter else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: appIsActive ? activeInterval : backgroundInterval)
            guard !Task.isCancelled else { break }
            guard !isSystemSleeping, !isReconciling,
                  state.links.values.contains(where: { $0.tmuxLink != nil && !$0.isRemote }),
                  let live = try? await tmuxAdapter.listSessions() else { continue }
            let names = Set(live.map(\.name))
            // A pass or a launch may have started while tmux was answering.
            guard !isReconciling, names != state.tmuxSessions else { continue }
            let added = names.subtracting(state.tmuxSessions)
            KanbanCodeLog.info("tmux", "watch: +\(added.count) -\(state.tmuxSessions.subtracting(names).count)")
            dispatch(.tmuxLivenessScanned(live: names))
            if !added.isEmpty { await reconcile(rerunIfBusy: true) }
        }
    }

    // MARK: - Reconciliation

    /// Full reconciliation: discover sessions, load links, merge, assign columns.
    /// Replaces BoardState.refresh(). The async work happens here; the state mutation
    /// happens atomically via dispatch(.reconciled(...)).
    ///
    /// `rerunIfBusy`: when a pass is already running, run one more right after
    /// it. Event-driven callers need this because their trigger may postdate
    /// what the running pass has already read, and with a slow poll nothing
    /// else would pick it up soon.
    public func reconcile(rerunIfBusy: Bool = false) async {
        guard !isSystemSleeping else { return }
        if isReconciling {
            if rerunIfBusy { rerunReconcileRequested = true }
            return
        }
        repeat {
            rerunReconcileRequested = false
            await performReconcile()
        } while rerunReconcileRequested && !isSystemSleeping
    }

    private var rerunReconcileRequested = false
    private var reconciledForUnknown = Set<String>()

    private func performReconcile() async {
        // Prevent concurrent reconciliation — overlapping calls create orphan cards
        // with different IDs from the same data.
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        // Only show loading indicator on first reconcile, not periodic refreshes
        if state.links.isEmpty { dispatch(.setLoading(true)) }
        let reconcileStart = ContinuousClock.now
        // Phase timings + signposts; see ReconcilePhases. Observation only.
        let ph = ReconcilePhases(start: reconcileStart)

        do {
            await ph.probeMainActorHop()
            let tSettings = ph.begin("settings")
            // Use in-memory settings (loaded at startup, updated via .settingsLoaded action)
            // Fall back to reading from disk if settings haven't been loaded yet
            var configuredProjects = state.configuredProjects
            var excludedPaths = state.excludedPaths
            var globalRemoteSettings = state.globalRemoteSettings
            if configuredProjects.isEmpty, let store = settingsStore {
                if let settings = try? await store.read() {
                    configuredProjects = settings.projects
                    excludedPaths = settings.globalView.excludedPaths
                    globalRemoteSettings = settings.remote
                    dispatch(.settingsLoaded(
                        projects: configuredProjects,
                        excludedPaths: excludedPaths,
                        remote: globalRemoteSettings,
                        remoteMode: settings.remoteMode,
                        boxd: settings.boxd,
                        sessionExclusion: settings.globalView.sessionExclusion
                    ))
                }
            }
            ph.end(tSettings, "settings")

            // Show cached data immediately while discovery runs. A board
            // without this master's own links is never reconciled.
            let tLinks = ph.begin("links")
            let localLinksOK = await loadLocalLinks()
            ph.end(tLinks, "links", detail: "links.json + tombstones")
            guard localLinksOK else {
                if state.isLoading { dispatch(.setLoading(false)) }
                return
            }

            // Fast tmux liveness pass. The full pass below can spend a long
            // time in session discovery and gh PR lookups before it reaches
            // the tmux scan (a minute or more at cold start), and the
            // isReconciling guard keeps other reconciles out meanwhile.
            // After a reboot every cached tmux link is stale, so clear dead
            // ones up front — otherwise cards keep offering a terminal whose
            // attach fails in the pane until the first full pass lands.
            let tLiveness = ph.begin("tmuxLiveness")
            if let tmuxAdapter, let live = try? await tmuxAdapter.listSessions() {
                dispatch(.tmuxLivenessScanned(live: Set(live.map(\.name))))
                dispatch(.rushQueuesScanned(Self.rushQueues(in: live)))
                dispatch(.rushNeedsScanned(Self.rushNeeds(in: live)))
                dispatch(.rushLimitsScanned(Self.rushLimits(in: live)))
            }
            ph.end(tLiveness, "tmuxLiveness")

            let t1 = ph.begin("discoverSessions")
            // Headless runs in a globally excluded folder are not tracked
            // at all: a benchmark there can start thousands of them.
            let exclusion = state.pathExclusion
            discovery.setHeadlessExclusion(exclusion)
            let allSessions = try await discovery.discoverSessions()
            let excludedHeadlessIds = discovery.excludedHeadlessSessionIds()
            var sessions = allSessions.filter {
                !state.deletedSessionIds.contains($0.id)
                    && !($0.isHeadless && exclusion.matches($0.projectPath))
            }
            if !adoptsDiscoveredSessions {
                // A headless master reads the sessions its cards already hold,
                // and the session a locally-owned card is still waiting for
                // (its launch may have missed it while the assistant's session
                // store was unreadable). It never takes a session that belongs
                // to another master's card.
                let known = Set(state.links.values.compactMap { $0.sessionLink?.sessionId })
                let waiting = state.links.values.compactMap { link -> (project: String, lower: Date, upper: Date)? in
                    guard state.isOwnedLocally(link), link.sessionLink == nil, link.tmuxLink != nil,
                          link.launchedAt != nil, let project = link.projectPath else { return nil }
                    return (project, link.launchAnchor.addingTimeInterval(-120),
                            link.launchAnchor.addingTimeInterval(120))
                }
                sessions = sessions.filter { session in
                    if known.contains(session.id) { return true }
                    guard let created = session.created, let project = session.projectPath else { return false }
                    return waiting.contains { $0.project == project && created >= $0.lower && created <= $0.upper }
                }
            }
            ph.end(t1, "discoverSessions", detail: "\(sessions.count) sessions")

            // Use in-memory state as source of truth — NOT disk.
            var existingLinks = Array(state.links.values)

            // Deduplicate repo roots — multiple projects can share the same repo
            let uniqueRepoRoots = Set(configuredProjects.map(\.effectiveRepoRoot))

            // Scan worktrees once per unique repo (parallel, with fingerprint caching)
            var worktreesByRepo: [String: [Worktree]] = [:]
            if let worktreeAdapter {
                let t = ph.begin("worktrees")

                // Re-scan when EITHER the parent dir mtime OR any worktree's HEAD
                // mtime changed since last cache. The parent catches add/remove,
                // the HEAD piece catches `git checkout -b` inside a worktree.
                var reposToScan: [String] = []
                let repoRoots = uniqueRepoRoots
                let fingerprints = await Task.detached(priority: .utility) {
                    Dictionary(uniqueKeysWithValues: repoRoots.map { ($0, WorktreeCacheFingerprint.capture(repoRoot: $0)) })
                }.value
                for repoRoot in uniqueRepoRoots {
                    guard let fp = fingerprints[repoRoot] else { continue }
                    if let cached = worktreeCache[repoRoot], cached.fingerprint == fp {
                        worktreesByRepo[repoRoot] = cached.worktrees
                    } else {
                        reposToScan.append(repoRoot)
                    }
                }

                if !reposToScan.isEmpty {
                    let results = await withTaskGroup(of: (String, [Worktree])?.self) { group in
                        for repoRoot in reposToScan {
                            group.addTask {
                                guard let worktrees = try? await worktreeAdapter.listWorktrees(repoRoot: repoRoot) else {
                                    return nil
                                }
                                return (repoRoot, worktrees)
                            }
                        }
                        var collected: [(String, [Worktree])] = []
                        for await result in group {
                            if let result { collected.append(result) }
                        }
                        return collected
                    }
                    for (repo, worktrees) in results {
                        // Re-capture in case HEAD mtime changed during the scan;
                        // otherwise we'd cache a fingerprint older than the
                        // worktree data we just read and miss the next change.
                        let fp = WorktreeCacheFingerprint.capture(repoRoot: repo)
                        worktreeCache[repo] = (fingerprint: fp, worktrees: worktrees)
                        worktreesByRepo[repo] = worktrees
                    }
                }
                // Evict repos no longer configured
                worktreeCache = worktreeCache.filter { uniqueRepoRoots.contains($0.key) }

                let total = worktreesByRepo.values.flatMap { $0 }.count
                ph.end(t, "worktrees", detail: "\(total) across \(uniqueRepoRoots.count) repos, \(reposToScan.count) scanned")
            }

            // Incremental branch scan for watermarked cards.
            // Reads bottom-up from EOF to watermark — stops at the most recent push.
            // File reads run off the main thread.
            let tBranchScan = ph.begin("latestPushedBranch")
            let scanInput = existingLinks
            existingLinks = await Task.detached(priority: .utility) {
                var links = scanInput
                for i in links.indices {
                    guard let watermark = links[i].manualOverrides.branchWatermark,
                          let sessionPath = links[i].sessionLink?.sessionPath else { continue }
                    let attrs = try? FileManager.default.attributesOfItem(atPath: sessionPath)
                    let fileSize = (attrs?[.size] as? Int) ?? 0
                    guard fileSize > watermark else { continue }
                    if let latest = try? await JsonlParser.extractLatestPushedBranch(
                        from: sessionPath, stopAtOffset: watermark
                    ) {
                        links[i].discoveredBranches = [latest.branch]
                        if let repo = latest.repoPath, repo != links[i].projectPath {
                            links[i].discoveredRepos = [latest.branch: repo]
                        } else {
                            links[i].discoveredRepos = nil
                        }
                    }
                    links[i].manualOverrides.branchWatermark = fileSize
                }
                return links
            }.value
            ph.end(tBranchScan, "latestPushedBranch")

            // Automatic branch discovery for recently active in-progress cards.
            // This intentionally scans at most one card per pass and is throttled
            // separately from PR refresh. Manual "Discover Branches and PRs" still
            // does the full eager scan for a single card.
            let tEarly = ph.begin("earlyActivityMap")
            var earlyActivityMap: [String: ActivityState] = [:]
            if let activityDetector {
                earlyActivityMap = await currentActivityMap(
                    sessions: sessions,
                    detector: activityDetector
                )
            }
            ph.end(tEarly, "earlyActivityMap")
            let tAuto = ph.begin("branchAutoDiscovery")
            await autoDiscoverBranchesForRecentlyActiveCards(
                links: &existingLinks,
                activityMap: earlyActivityMap
            )
            ph.end(tAuto, "branchAutoDiscovery")

            // Branches the sessions' background agents made. Every pass, and
            // before the reconciler: an agent's `git worktree add` must be
            // claimed by its card before the worktree shows up as an orphan.
            let tSub = ph.begin("subagentBranches")
            let localIds = Set(existingLinks.filter { state.isOwnedLocally($0) }.map(\.id))
            let subagentInput = existingLinks
            let offsetsInput = subagentScanOffsets
            let subagentScan = await Task.detached(priority: .userInitiated) {
                await Self.scanSubagentBranches(links: subagentInput, onlyIds: localIds, offsets: offsetsInput)
            }.value
            existingLinks = subagentScan.links
            subagentScanOffsets = subagentScan.offsets
            ph.end(tSub, "subagentBranches", detail: "\(subagentScan.offsets.count) transcripts")

            // Collect branches + PR numbers that can still change. Finished
            // cards' merged PRs never move again, and looking them all up made
            // one pass take minutes across a hundred repos.
            let tPRSched = ph.begin("prFetchScheduling")
            let refreshScope = PRRefreshScope.collect(links: existingLinks)
            let branchesByRepo = refreshScope.branchesByRepo
            let prNumbersByRepo = refreshScope.prNumbersByRepo
            let prNumbersByRepoKey = refreshScope.prNumbersByRepoKey
            let lookupDirForRepoKey = refreshScope.lookupDirForRepoKey

            // PR data comes from the last completed background fetch. The
            // fetch can take minutes on a cold gh cache, and running it inline
            // held `isReconciling` for that long: no discovery, no activity
            // map, no column moves, and no spinner for a session that had
            // already started working.
            // Throttle: 30s when active, 5min when backgrounded/hidden, 5min after rate limit.
            let ghInterval: Duration = ghRateLimitedUntil > .now ? .seconds(300)
                : appIsActive ? .seconds(30) : .seconds(300)
            let shouldFetchPRs = ContinuousClock.now - lastGHLookup >= ghInterval
            let pullRequests = cachedPRsByBranch  // branch → PR for reconciler
            let prsByRepoAndNumber = cachedPRsByRepoAndNumber  // repo → number → PR
            let prsByRepoKeyAndNumber = cachedPRsByRepoKeyAndNumber  // "host/owner/name" → number → PR
            // One master polls GitHub for every card (MasterRoles); the
            // others get pull requests with the cards.
            let pollsPRs = state.isPRPollingLeader
            if let ghAdapter {
                await rememberRepoSlugs(links: existingLinks, ghAdapter: ghAdapter, leader: pollsPRs)
            }
            if !pollsPRs {
                cachedPRsByBranch = [:]
                cachedPRsByRepoAndNumber = [:]
                cachedPRsByRepoKeyAndNumber = [:]
            }
            if let ghAdapter, pollsPRs, shouldFetchPRs, prFetchTask == nil {
                lastGHLookup = .now
                prFetchTask = Task { [weak self] in
                    await self?.fetchPRData(
                        ghAdapter: ghAdapter,
                        branchesByRepo: branchesByRepo,
                        prNumbersByRepo: prNumbersByRepo,
                        prNumbersByRepoKey: prNumbersByRepoKey,
                        lookupDirForRepoKey: lookupDirForRepoKey
                    )
                    guard let self else { return }
                    self.prFetchTask = nil
                    // Apply the fresh data right away. If a pass is already
                    // running, its guard skips this call and the refresh
                    // timer applies the cache moments later.
                    await self.reconcile()
                }
            }

            ph.end(tPRSched, "prFetchScheduling", detail: shouldFetchPRs ? "fetch due" : "fetch not due")

            // Scan tmux sessions
            let t2 = ph.begin("tmux")
            // A failed listing is not an empty one: without a scan, what runs
            // stays as it was known.
            let scanned = try? await tmuxAdapter?.listSessions()
            let tmuxSessions = scanned ?? []
            ph.end(t2, "tmux", detail: scanned.map { "\($0.count) sessions" } ?? "not scanned")
            let tDeaths = ph.begin("tmuxDeathScan")
            if scanned != nil {
                dispatch(.rushQueuesScanned(Self.rushQueues(in: tmuxSessions)))
                dispatch(.rushNeedsScanned(Self.rushNeeds(in: tmuxSessions)))
                dispatch(.rushLimitsScanned(Self.rushLimits(in: tmuxSessions)))
                let currentNames = Set(tmuxSessions.map(\.name))
                let home = (NSHomeDirectory() as NSString).appendingPathComponent(".kanban-code")
                // The disk snapshot covers the first pass of a fresh app run:
                // sessions that died while the app was closed (or died with
                // it) would otherwise vanish with no diff to notice them.
                let previous = lastTmuxSessionNames ?? SessionDeathRecorder.readSnapshot(kanbanHome: home)
                if let previous {
                    let vanished = previous.subtracting(currentNames)
                        .filter { !SessionDeathRecorder.isExpectedDeath($0) }.sorted()
                    if !vanished.isEmpty {
                        KanbanCodeLog.warn("reconcile", "tmux sessions gone since the last pass: \(vanished.joined(separator: ", "))")
                    }
                    if vanished.count >= 2 {
                        SessionDeathRecorder.capture(vanished: vanished, kanbanHome: home)
                    }
                }
                if previous != currentNames {
                    SessionDeathRecorder.writeSnapshot(currentNames, kanbanHome: home)
                }
                lastTmuxSessionNames = currentNames
            }
            ph.end(tDeaths, "tmuxDeathScan")

            // Reconcile — pullRequests map feeds branch→PR matching in the reconciler
            let t3 = ph.begin("reconciler")
            let connectedMachines = Set(state.remoteMachineStates.filter { $0.value.isConnected }.keys)
            let snapshot = CardReconciler.DiscoverySnapshot(
                sessions: sessions,
                tmuxSessions: tmuxSessions,
                didScanTmux: scanned != nil,
                worktrees: worktreesByRepo,
                pullRequests: pullRequests,
                connectedRemoteMachines: connectedMachines,
                localMachineId: state.localMachineId,
                createsDiscoveredCards: adoptsDiscoveredSessions
            )
            // Pure work over every card and session: keep it off the main thread.
            let reconcileInput = existingLinks
            var mergedLinks = await Task.detached(priority: .userInitiated) {
                CardReconciler.reconcile(existing: reconcileInput, snapshot: snapshot)
            }.value
            // A card moving between masters is frozen until the new owner
            // adopts it: its session and worktree are the releasing master's.
            let migrating = Dictionary(existingLinks.filter { $0.migrating == true }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            if !migrating.isEmpty {
                mergedLinks = mergedLinks.map { migrating[$0.id] ?? $0 }
            }
            ph.end(t3, "reconciler", detail: "\(existingLinks.count) existing → \(mergedLinks.count) merged")
            var mergedDuplicates = CardReconciler.mergedDuplicates(existing: existingLinks, reconciled: mergedLinks)
            for (orphanId, ownerId) in CardReconciler.orphansOfSubagentWork(mergedLinks, localMachineId: state.localMachineId)
            where mergedDuplicates[orphanId] == nil {
                KanbanCodeLog.info("reconciler", "Orphan \(orphanId.prefix(12)) only holds pull requests of card \(ownerId.prefix(12))'s agents → merging")
                mergedDuplicates[orphanId] = ownerId
            }

            // Update existing PR statuses from the by-number results. A pull
            // request is matched by the repository its own URL names, so a
            // card carrying a sibling repository's pull request refreshes it
            // instead of asking its own repository for that number. Cards
            // whose pull request has no URL yet fall back to their project.
            let tPRMerge = ph.begin("prStatusMerge")
            if !prsByRepoKeyAndNumber.isEmpty || !prsByRepoAndNumber.isEmpty {
                for i in mergedLinks.indices {
                    let repoRoot = mergedLinks[i].projectPath
                    for j in mergedLinks[i].prLinks.indices {
                        let number = mergedLinks[i].prLinks[j].number
                        let fromRepoKey = mergedLinks[i].prLinks[j].repoKey
                            .flatMap { prsByRepoKeyAndNumber[$0]?[number] }
                        let fromRoot = repoRoot.flatMap { prsByRepoAndNumber[$0]?[number] }
                        guard let pr = fromRepoKey ?? fromRoot else { continue }
                        mergedLinks[i].prLinks[j].status = pr.status
                        mergedLinks[i].prLinks[j].title = pr.title
                        mergedLinks[i].prLinks[j].url = pr.url
                        mergedLinks[i].prLinks[j].mergeStateStatus = pr.mergeStateStatus
                    }
                }
            }

            // Build activity map — computed here, at the end of the pass, so
            // the dispatched map reflects sessions as they are now. Reusing
            // `earlyActivityMap` shipped a snapshot as old as the pass was
            // long, and a slow pass then turned off the spinner of a session
            // that had started working while the pass ran.
            ph.end(tPRMerge, "prStatusMerge")
            let t4 = ph.begin("activityMap")
            var activityMap = earlyActivityMap
            var openGoalSessions: Set<String> = []
            if let activityDetector {
                activityMap = await currentActivityMap(sessions: sessions, detector: activityDetector)
                openGoalSessions = await currentOpenGoals(links: mergedLinks, detector: activityDetector)
            }
            ph.end(t4, "activityMap", detail: activitySummary(activityMap))

            // Compute discovered project paths
            let tProj = ph.begin("projectPaths")
            let sessionPaths = mergedLinks.map { $0.projectPath }
            let projectsForDiscovery = configuredProjects
            let discoveredProjectPaths = await Task.detached(priority: .userInitiated) {
                ProjectDiscovery.findUnconfiguredPaths(
                    sessionPaths: sessionPaths,
                    configuredProjects: projectsForDiscovery
                )
            }.value
            ph.end(tProj, "projectPaths")

            // Dispatch reconciled result — reducer handles all state mutations atomically
            await ph.probeMainActorHop()
            let t5 = ph.begin("dispatch")
            let result = ReconciliationResult(
                links: mergedLinks,
                sessions: sessions,
                activityMap: activityMap,
                tmuxSessions: scanned.map { Set($0.map(\.name)) } ?? state.tmuxSessions,
                configuredProjects: configuredProjects,
                excludedPaths: excludedPaths,
                discoveredProjectPaths: discoveredProjectPaths,
                globalRemoteSettings: globalRemoteSettings,
                mergedDuplicates: mergedDuplicates,
                excludedHeadlessSessionIds: excludedHeadlessIds,
                openGoalSessions: openGoalSessions
            )
            dispatch(.reconciled(result))
            ph.end(t5, "dispatch")

            // Fetch GitHub issues if enough time has elapsed
            let t6 = ph.begin("gitHubIssues")
            await refreshGitHubIssuesIfNeeded()
            ph.end(t6, "gitHubIssues")

            ph.logTotal()
        } catch {
            KanbanCodeLog.info("reconcile", "FAILED after \(reconcileStart.duration(to: .now)): \(error)")
            dispatch(.setError(error.localizedDescription))
            dispatch(.setLoading(false))
        }
    }

    /// Resolves the repository of each project path this master's cards
    /// use (local git, cached), for peers; the polling master also learns
    /// the repositories of paths only a peer has.
    private func rememberRepoSlugs(links: [Link], ghAdapter: GhCliAdapter, leader: Bool) async {
        var roots: Set<String> = []
        for link in links where state.isOwnedLocally(link) {
            if let root = link.projectPath, !root.isEmpty { roots.insert(root) }
            for repo in (link.discoveredRepos ?? [:]).values { roots.insert(repo) }
        }
        // A root that did not resolve (gone, or not a repository) is tried
        // again every few minutes, not on every pass.
        let now = Date()
        let pending = roots.filter { root in
            localRepoSlugs[root] == nil
                && (unresolvedRepoRoots[root].map { now.timeIntervalSince($0) > 600 } ?? true)
        }
        let projectPaths = state.configuredProjects.map(\.path)
        let peerSlugs = leader ? state.peerRepoSlugs : [:]
        // File checks and git calls run off the main thread.
        let (resolved, projectSlugs) = await Task.detached(priority: .utility) {
            var resolved: [String: String?] = [:]
            for root in pending {
                guard FileManager.default.fileExists(atPath: root),
                      let slug = await ghAdapter.resolveRepoSlug(repoRoot: root)
                else { resolved[root] = .some(nil); continue }
                resolved[root] = "\(slug.host)/\(slug.owner)/\(slug.name)"
            }
            var projectSlugs: [String: String] = [:]
            for path in projectPaths where FileManager.default.fileExists(atPath: path) {
                if let slug = await ghAdapter.resolveRepoSlug(repoRoot: path) {
                    projectSlugs[path] = "\(slug.host)/\(slug.owner)/\(slug.name)"
                }
            }
            for (root, slug) in peerSlugs where !FileManager.default.fileExists(atPath: root) {
                ghAdapter.rememberSlug(slug, forRoot: root)
            }
            return (resolved, projectSlugs)
        }.value
        for (root, slug) in resolved {
            if let slug {
                localRepoSlugs[root] = slug
                unresolvedRepoRoots[root] = nil
            } else {
                unresolvedRepoRoots[root] = now
            }
        }
        for (path, slug) in projectSlugs { localRepoSlugs[path] = slug }
        if projectSlugs != state.localProjectSlugs { dispatch(.localProjectSlugsResolved(projectSlugs)) }
    }

    /// Fetch PR data via targeted GraphQL — concurrent across repos (max 5).
    /// Runs as a background task kicked off by reconcile; the results land in
    /// `cachedPRsByBranch`/`cachedPRsByRepoAndNumber` for the next pass.
    private func fetchPRData(
        ghAdapter: GhCliAdapter,
        branchesByRepo: [String: Set<String>],
        prNumbersByRepo: [String: Set<Int>],
        prNumbersByRepoKey: [String: Set<Int>],
        lookupDirForRepoKey: [String: String]
    ) async {
        let t = ContinuousClock.now
        let allRepos = Set(branchesByRepo.keys).union(prNumbersByRepo.keys)

        // Worktrees of one repository are one GitHub repo: group the
        // lookups by remote slug so N worktrees cost one batched query
        // instead of N. Slug resolution is local git plus a cache, so
        // the grouping itself spends no API points.
        let groups = await PRLookupGrouping.group(
            branchesByRepo: branchesByRepo,
            prNumbersByRepo: prNumbersByRepo,
            prNumbersByRepoKey: prNumbersByRepoKey,
            lookupDirForRepoKey: lookupDirForRepoKey,
            slugForRoot: { await ghAdapter.resolveRepoSlug(repoRoot: $0) }
        )

        typealias PRResult = (String, [String: PullRequest], [Int: PullRequest], Bool)
        let results: [PRResult] = await withTaskGroup(of: PRResult.self) { group in
            var pending = 0
            var collected: [PRResult] = []
            for (key, repoRoot) in groups.representativeRoot.sorted(by: { $0.key < $1.key }) {
                let branches = Array(groups.branches[key] ?? [])
                let numbers = Array(groups.numbers[key] ?? [])
                let explicitRepo = groups.explicitRepo[key]

                // Concurrency limit: drain one before adding more
                if pending >= 5, let result = await group.next() {
                    collected.append(result)
                    pending -= 1
                }

                group.addTask {
                    let tBatch = ContinuousClock.now
                    do {
                        let (byBranch, byNumber) = try await ghAdapter.batchPRLookup(
                            repoRoot: repoRoot, branches: branches, prNumbers: numbers,
                            repoOwner: explicitRepo?.owner, repoName: explicitRepo?.name
                        )
                        KanbanCodeLog.info("reconcile", "  batchPRLookup(\(key)): \(tBatch.duration(to: .now)) (\(branches.count) branches, \(numbers.count) PRs)")
                        return (key, byBranch, byNumber, false)
                    } catch is GhCliError {
                        return (key, [:], [:], true)
                    } catch {
                        return (key, [:], [:], false)
                    }
                }
                pending += 1
            }
            for await result in group { collected.append(result) }
            return collected
        }

        var pullRequests: [String: PullRequest] = [:]
        var prsByRepoAndNumber: [String: [Int: PullRequest]] = [:]
        var prsByRepoKeyAndNumber: [String: [Int: PullRequest]] = [:]
        var rateLimitedRepos: Set<String> = []
        for (key, byBranch, byNumber, rateLimited) in results {
            let members = groups.members[key] ?? []
            if rateLimited { rateLimitedRepos.formUnion(members) }
            for (branch, pr) in byBranch {
                pullRequests[branch] = pr
            }
            if !byNumber.isEmpty { prsByRepoKeyAndNumber[key] = byNumber }
            PRLookupGrouping.distribute(
                byNumber: byNumber,
                toMembers: members,
                requestedNumbers: prNumbersByRepo,
                into: &prsByRepoAndNumber
            )
        }
        if !rateLimitedRepos.isEmpty {
            ghRateLimitedUntil = .now + .seconds(300)
            dispatch(.setError("GitHub API rate limit exceeded — pausing PR lookups for 5 minutes"))
        }
        dispatch(.setRateLimitedRepos(rateLimitedRepos))
        cachedPRsByBranch = pullRequests
        cachedPRsByRepoAndNumber = prsByRepoAndNumber
        cachedPRsByRepoKeyAndNumber = prsByRepoKeyAndNumber
        let totalByNumber = prsByRepoKeyAndNumber.values.reduce(0) { $0 + $1.count }
        KanbanCodeLog.info("reconcile", "PR lookup: \(t.duration(to: .now)) (\(pullRequests.count) by branch, \(totalByNumber) by number, \(allRepos.count) repos, background)")
    }

    /// How far back from the end of a session the automatic branch scan
    /// reads. A full read of a 150 MB session held the reconcile for 23 s on a
    /// loaded host; the manual "Discover Branches and PRs" still reads it all.
    static let autoBranchScanBytes = 8 * 1024 * 1024

    /// Reads what is new in the background-agent transcripts of the cards
    /// still at work and records the branches the agents created or pushed in
    /// `subagentBranches`. `offsets` holds the bytes already read per file.
    nonisolated static func scanSubagentBranches(
        links: [Link],
        onlyIds: Set<String>? = nil,
        offsets: [String: Int]
    ) async -> (links: [Link], offsets: [String: Int]) {
        let workingColumns: Set<KanbanCodeColumn> = [.inProgress, .waiting, .inReview]
        var links = links
        var nextOffsets: [String: Int] = [:]
        for i in links.indices {
            let link = links[i]
            guard onlyIds?.contains(link.id) ?? true,
                  !link.manuallyArchived,
                  workingColumns.contains(link.column),
                  link.effectiveAssistant == .claude,
                  let sessionPath = link.sessionLink?.sessionPath, !sessionPath.isEmpty
            else { continue }

            var found: [JsonlParser.DiscoveredBranch] = []
            for path in JsonlParser.subagentTranscriptPaths(forSession: sessionPath) {
                let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0
                let start = offsets[path] ?? 0
                nextOffsets[path] = size
                guard size > start else { continue }
                found += JsonlParser.extractPushedBranchesSync(from: path, startOffset: start)
            }

            var claimed = link.subagentBranches ?? [:]
            for discovered in found {
                let branch = discovered.branch
                if link.worktreeLink?.branch == branch || (link.discoveredBranches ?? []).contains(branch) { continue }
                guard claimed[branch] == nil else { continue }
                claimed[branch] = discovered.repoPath ?? link.projectPath ?? ""
                KanbanCodeLog.info("reconcile", "subagent branch: card=\(link.id.prefix(12)) branch=\(branch)")
            }
            if claimed != (link.subagentBranches ?? [:]) {
                links[i].subagentBranches = claimed
            }
        }
        return (links, nextOffsets)
    }

    private func autoDiscoverBranchesForRecentlyActiveCards(
        links: inout [Link],
        activityMap: [String: ActivityState]
    ) async {
        let now = ContinuousClock.now
        guard now - lastAutoBranchDiscovery >= .seconds(120) else { return }

        let recentCutoff = Date.now.addingTimeInterval(-30 * 60)
        var candidates: [(index: Int, activityDate: Date)] = []
        for i in links.indices {
            let link = links[i]
            // Waiting too: a PR opened in a turn's last seconds lands in
            // the transcript after the card has already left In Progress.
            guard link.column == .inProgress || link.column == .waiting,
                  let session = link.sessionLink,
                  let sessionPath = session.sessionPath,
                  !sessionPath.isEmpty else { continue }

            let activity = activityMap[session.sessionId]
            let lastActivity = link.lastActivity ?? link.updatedAt
            let isRecentlyActive = activity == .activelyWorking || lastActivity >= recentCutoff
            guard isRecentlyActive else { continue }

            if let lastScan = lastAutoBranchDiscoveryByCard[link.id],
               now - lastScan < .seconds(600) {
                continue
            }

            candidates.append((i, lastActivity))
        }

        guard let candidate = candidates.max(by: { $0.activityDate < $1.activityDate }) else { return }
        let i = candidate.index
        let link = links[i]
        guard let sessionPath = link.sessionLink?.sessionPath else { return }

        let scanned: [JsonlParser.DiscoveredBranch]
        do {
            switch link.effectiveAssistant {
            case .claude, .gemini:
                if let latest = try await JsonlParser.extractLatestPushedBranch(
                    from: sessionPath, maxBytes: Self.autoBranchScanBytes
                ) {
                    scanned = [latest]
                } else {
                    scanned = []
                }
            case .codex:
                scanned = try await CodexSessionParser.extractPushedBranches(from: sessionPath)
            case .opencode:
                scanned = try OpenCodeSessionStore.extractPushedBranches(sessionPath: sessionPath)
            case .pi:
                scanned = try PiSessionFile.extractPushedBranches(from: sessionPath)
            }
        } catch {
            lastAutoBranchDiscovery = now
            lastAutoBranchDiscoveryByCard[link.id] = now
            return
        }

        lastAutoBranchDiscovery = now
        lastAutoBranchDiscoveryByCard[link.id] = now
        lastAutoBranchDiscoveryByCard = lastAutoBranchDiscoveryByCard.filter { cardId, _ in
            links.contains { $0.id == cardId }
        }

        await autoLinkRecordedPR(links: &links, index: i, sessionPath: sessionPath)

        guard !scanned.isEmpty else { return }

        var branches = links[i].discoveredBranches ?? []
        var repos = links[i].discoveredRepos ?? [:]
        for discovered in scanned {
            if !branches.contains(discovered.branch) {
                branches.append(discovered.branch)
            }
            if let repo = discovered.repoPath,
               repo != links[i].projectPath {
                repos[discovered.branch] = repo
            }
        }
        links[i].discoveredBranches = branches
        links[i].discoveredRepos = repos.isEmpty ? nil : repos
        KanbanCodeLog.info(
            "reconcile",
            "auto branch discovery: card=\(link.id.prefix(12)) branches=\(scanned.map(\.branch).joined(separator: ","))"
        )
    }

    /// Link the pull request the session is working on, when its branch is not
    /// one the session pushed.
    ///
    /// Branch scanning covers the pull requests a card opens itself. It cannot
    /// see one that was opened from another worktree or by someone else, which
    /// is what the session's own record of the pull request is for.
    private func autoLinkRecordedPR(links: inout [Link], index: Int, sessionPath: String) async {
        guard let ghAdapter, links[index].effectiveAssistant != .codex,
              links[index].effectiveAssistant != .pi else { return }
        guard let discovered = try? await JsonlParser.extractLatestLinkedPR(from: sessionPath),
            let repository = discovered.repository,
            !links[index].prLinks.contains(where: { $0.number == discovered.number }),
            !links[index].manualOverrides.isPRDismissed(discovered.number)
        else { return }

        guard
            let pr = (try? await ghAdapter.fetchPRs(
                repository: repository, numbers: [discovered.number]))?[discovered.number]
        else { return }

        links[index].prLinks.append(PRLink(
            number: pr.number, url: pr.url, status: pr.status, title: pr.title,
            approvalCount: pr.approvalCount > 0 ? pr.approvalCount : nil,
            mergeStateStatus: pr.mergeStateStatus
        ))
        KanbanCodeLog.info(
            "reconcile",
            "auto PR discovery: card=\(links[index].id.prefix(12)) PR #\(pr.number) in \(repository)"
        )
    }

    // MARK: - GitHub Issues

    public func refreshBacklog() async {
        state.lastGitHubRefresh = nil
        dispatch(.setIsRefreshingBacklog(true))
        await refreshGitHubIssues()
        dispatch(.setIsRefreshingBacklog(false))
    }

    private func refreshGitHubIssuesIfNeeded() async {
        guard ghAdapter != nil else { return }
        let interval: TimeInterval
        if let store = settingsStore, let settings = try? await store.read() {
            interval = TimeInterval(settings.github.pollIntervalSeconds)
        } else {
            interval = 300
        }
        if let last = state.lastGitHubRefresh, Date.now.timeIntervalSince(last) < interval {
            return
        }
        await refreshGitHubIssues()
    }

    private func refreshGitHubIssues() async {
        guard let ghAdapter else { return }
        guard let settings = try? await settingsStore?.read() else { return }
        // Use in-memory state as source of truth — same principle as reconcile().
        var links = Array(state.links.values)

        var fetchedIssueKeys: Set<String> = []
        var changed = false

        for project in settings.projects {
            guard let filter = project.githubFilter, !filter.isEmpty else { continue }

            do {
                let issues = try await ghAdapter.fetchIssues(repoRoot: project.effectiveRepoRoot, filter: filter)
                for issue in issues {
                    let key = "\(project.path):\(issue.number)"
                    fetchedIssueKeys.insert(key)

                    let existing = links.first(where: {
                        $0.issueLink?.number == issue.number && $0.projectPath == project.path
                    })
                    if existing == nil {
                        let link = Link(
                            name: "#\(issue.number): \(issue.title)",
                            projectPath: project.path,
                            column: .backlog,
                            source: .githubIssue,
                            issueLink: IssueLink(number: issue.number, url: issue.url, body: issue.body, title: issue.title)
                        )
                        links.append(link)
                        changed = true
                    }
                }
            } catch {
                dispatch(.setError("GitHub: \(error.localizedDescription)"))
            }
        }

        // Remove stale GitHub issue links
        let before = links.count
        links.removeAll { link in
            guard link.source == .githubIssue,
                  link.column == .backlog,
                  let issueNum = link.issueLink?.number,
                  let projPath = link.projectPath else { return false }
            return !fetchedIssueKeys.contains("\(projPath):\(issueNum)")
        }
        if links.count != before { changed = true }

        if changed {
            dispatch(.gitHubIssuesUpdated(links: links))
        } else {
            state.lastGitHubRefresh = Date()
        }
    }
}
