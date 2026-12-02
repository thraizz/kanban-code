import Foundation

/// Determines which Kanban column a link should be in based on its state.
/// Respects manual overrides — if the user dragged a card to a column, keep it there.
public enum AssignColumn {

    /// Assign a column to a link based on current state signals.
    /// `hasLiveSession` is whether one of the card's tmux sessions is running
    /// right now — the only signal strong enough to pull an archived card back.
    /// `hasRunningShell` is whether the assistant has a shell running under
    /// its pane (`CardMemory.runningShells`). `hasOpenGoal` is whether its
    /// session has a `/goal` it has not reached yet. `hasWorkingChild` is
    /// whether one of its subagent cards is In Progress.
    public static func assign(
        link: Link,
        activityState: ActivityState? = nil,
        hasPR: Bool = false,
        allPRsDone: Bool = false,
        hasWorktree: Bool = false,
        hasLiveSession: Bool = false,
        hasRunningShell: Bool = false,
        hasOpenGoal: Bool = false,
        hasWorkingChild: Bool = false
    ) -> KanbanCodeColumn {
        // A headless run (`claude -p` from a script) that no card claims is
        // reachable in All Sessions only, whatever its activity says.
        if link.isUnclaimedHeadless {
            return .allSessions
        }

        // Manual backlog override is sticky: the card was parked, or brought
        // back from the archive. Resume/launch (which clear the override)
        // move it out, and so does a turn running in the card's own live
        // session: the card is being worked on, from its terminal. Trailing
        // activity alone does not count: archiving or stopping kills the
        // session while its transcript still reads as fresh for minutes.
        if link.manualOverrides.column && link.column == .backlog
            && !(hasLiveSession && activityState == .activelyWorking) {
            return .backlog
        }

        // Archive is sticky unless the card's own tmux session is running.
        // A worktree is not enough: it can be shared and outlive the card,
        // and archiving kills the session while its transcript and trailing
        // hook events still read as fresh activity for minutes, which used
        // to resurrect a just-self-archived subagent. A legitimately
        // restarted archived card comes back because resume gives it a live
        // session again.
        if link.manuallyArchived && !hasLiveSession {
            return .allSessions
        }

        // Actively working always shows in progress unless the archive guard
        // above proved there is no live work signal.
        if activityState == .activelyWorking {
            return .inProgress
        }

        // Subagent cards are drawn inside their parent, so a parent resting
        // between check-ins (its pull requests merged, its own turn over)
        // would carry working children into Done or Waiting with it. While a
        // child works, the parent's card is work in flight.
        if hasWorkingChild && !link.manuallyArchived {
            return .inProgress
        }

        // A shell the assistant left running in its live session (a
        // backfill it watches, a long build) is work in flight even though
        // the turn ended: the assistant comes back when it finishes. Not a
        // merged PR, not a drag, not Done: In Progress, until a permission
        // prompt blocks it on the human.
        if hasRunningShell && hasLiveSession && activityState != .awaitingPermission {
            return .inProgress
        }

        // Archive wins over everything else.
        if link.manuallyArchived {
            return .allSessions
        }

        // A goal still open is work still to do: the assistant merges its
        // pull request well before the cleanup and checks the goal asks for.
        // Only while its session lives; a dead one will not reach it.
        let pursuesGoal = hasOpenGoal && hasLiveSession

        // The user dragged the card out of Done: their call beats merged
        // pull requests while its session lives. Once it dies, Done again.
        if link.manualOverrides.column && link.column != .done && allPRsDone && hasLiveSession {
            return link.column
        }

        // Terminal PR state
        if allPRsDone && !pursuesGoal {
            return .done
        }

        // Manual drag override (non-terminal)
        if link.manualOverrides.column {
            return link.column
        }

        // A goal that stopped short (a question, a usage limit, checks that
        // keep finding it unmet) waits on the human, not on a review.
        if pursuesGoal, let state = activityState,
           state == .needsAttention || state == .awaitingPermission || state == .idleWaiting {
            return .waiting
        }

        // PR exists and session not actively working → inReview
        // This skips Waiting when addressing review feedback: Claude stops → goes directly to In Review
        if hasPR, let state = activityState,
           state == .needsAttention || state == .awaitingPermission || state == .idleWaiting || state == .ended || state == .stale {
            return .inReview
        }

        // A session's last Stop or Notification keeps reading as needing
        // attention for as long as it stays the last hook event. Once the card
        // has been quiet for a day with no terminal of its own, it is finished
        // work, not a question, and takes the recency rule below.
        let isQuietForADay = !hasLiveSession && link.lastActivity.map {
            Date.now.timeIntervalSince($0) >= 24 * 3600
        } ?? false

        // Activity-based assignment
        if let state = activityState {
            switch state {
            case .activelyWorking:
                return .inProgress // Already handled above, but keep for exhaustive switch
            case .needsAttention, .awaitingPermission:
                if !isQuietForADay { return .waiting }
            case .idleWaiting:
                // Claude is idle/waiting for user — that's Waiting, not In Progress.
                // Only .activelyWorking should keep a card in In Progress.
                return .waiting
            case .ended:
                // The session exited (SessionEnd): the work is finished, so
                // the card goes to Done. This covers sessions run outside
                // Kanban Code too; one still open there never sends
                // SessionEnd and stays in Waiting. Not while a terminal of the
                // card's own is still up, and not for a hibernated card: its
                // session was stopped by Kanban Code, not finished. Only cards
                // on the board or active in the last day move, so old
                // sessions in All Sessions don't all flood into Done.
                let isRecent = link.lastActivity.map {
                    Date.now.timeIntervalSince($0) < 24 * 3600
                } ?? false
                if !hasLiveSession && link.hibernation == nil
                    && (link.column != .allSessions || isRecent) {
                    return .done
                }
                if hasWorktree { return .waiting }
                // No worktree: fall through to recency check below
            case .stale:
                break // No hook data: fall through to recency check below
            }
        }

        // GitHub issue source without a session yet → backlog
        if link.source == .githubIssue && link.sessionLink == nil {
            return .backlog
        }

        // Manual task without a session yet → backlog
        // BUT if tmuxLink is set and NOT shell-only, it's being actively launched → stay in progress
        if link.source == .manual && link.sessionLink == nil {
            if link.tmuxLink != nil && link.tmuxLink?.isShellOnly != true {
                KanbanCodeLog.info("assign-column", "Manual card \(link.id.prefix(12)) has tmuxLink → inProgress (launching)")
                return .inProgress
            }
            return .backlog
        }

        // Live tmux session → at least waiting (never allSessions)
        // A card with an active tmux session is still in-flight, even if
        // we haven't received hook data yet.
        // Orphan worktree cards (discovered from `git worktree list`, nothing
        // ever ran in them) age out like any other idle card, so leftover
        // worktrees don't pin cards in Waiting for as long as they exist.
        if hasWorktree && !isOrphanWorktree(link: link, hasLiveSession: hasLiveSession) {
            return .waiting
        }

        // Recently active (within 24h) → waiting
        // These sessions are recent but not confirmed active by hooks/polling.
        // In Progress is reserved for hook-confirmed actively working sessions.
        // User can triage from here: drag to All Sessions to archive, or resume.
        // Orphans have no activity of their own; their discovery time stands in.
        let isOrphan = hasWorktree && isOrphanWorktree(link: link, hasLiveSession: hasLiveSession)
        if let lastActivity = link.lastActivity ?? (isOrphan ? link.createdAt : nil) {
            let hoursSinceActivity = Date.now.timeIntervalSince(lastActivity) / 3600
            if hoursSinceActivity < 24 {
                return .waiting
            }
        }

        // Default: allSessions
        return .allSessions
    }

    /// A card the reconciler created for an unmatched worktree: only a
    /// worktree link, no session, no terminal.
    static func isOrphanWorktree(link: Link, hasLiveSession: Bool) -> Bool {
        link.source == .discovered
            && link.worktreeLink != nil
            && link.sessionLink == nil
            && link.tmuxLink == nil
            && !hasLiveSession
    }
}
