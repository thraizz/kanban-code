import Foundation

/// Detects Claude Code session activity from hook events and .jsonl file polling.
public actor ClaudeCodeActivityDetector: ActivityDetector {
    /// Stores the last known event per session.
    private var lastEvents: [String: HookEvent] = [:]
    /// Stores the last known mtime per session (for polling fallback).
    private var lastMtimes: [String: Date] = [:]
    /// Stores the last polled activity state per session.
    private var polledStates: [String: ActivityState] = [:]
    /// Session transcript paths (populated by pollActivity, used for direct mtime checks).
    private var sessionPaths: [String: String] = [:]
    /// Sessions that received a Stop but might get a follow-up prompt.
    private var pendingStops: [String: Date] = [:]
    /// Last time UserPromptSubmit was seen per session — survives later Stop/Notification events.
    /// Used by Stop/Notification handlers to tell "mid-conversation" from "dormant session".
    private var lastUserPromptTimes: [String: Date] = [:]
    /// Delay before treating a Stop as final (seconds).
    private let stopDelay: TimeInterval
    /// When each subagent still running under a session was started.
    ///
    /// A subagent sent to the background outlives the turn that started it:
    /// the main agent goes back to the prompt, Stop fires, and the work
    /// carries on. Nothing else reports it, because the transcript gets no
    /// lines while a subagent works.
    ///
    /// Each entry carries the subagent's id when the hook reported one, so a
    /// stop removes its own start. Claude Code also sends stops that have no
    /// start (one follows many a Stop), and counting those against the
    /// running agents ended the work of background agents still busy, and
    /// moved their card to Done.
    private var runningSubagents: [String: [RunningSubagent]] = [:]

    private struct RunningSubagent {
        let agentId: String?
        let started: Date
    }
    /// Each session's newest `/goal` record, read again only when its
    /// transcript changes.
    private var goalStatuses: [String: (mtime: Date, status: JsonlParser.GoalStatus?)] = [:]
    /// How long a subagent counts as running without its stop event.
    ///
    /// A session killed while its subagents work never sends them, and the
    /// card would show work that nothing is doing.
    private let subagentTimeout: TimeInterval

    public init(
        stopDelay: TimeInterval = 3.0,
        activeTimeout: TimeInterval = 300,
        toolCallTimeout: TimeInterval = 30 * 60,
        subagentTimeout: TimeInterval = 2 * 60 * 60
    ) {
        self.stopDelay = stopDelay
        self.activeTimeout = activeTimeout
        self.toolCallTimeout = toolCallTimeout
        self.subagentTimeout = subagentTimeout
    }

    public func handleHookEvent(_ event: HookEvent) async {
        // Drop events whose transcriptPath is clearly owned by another assistant.
        // The composite detector forwards every event to every detector, and
        // without this check a Gemini UserPromptSubmit would stamp
        // `.activelyWorking` into Claude's lastEvents for a non-Claude session.
        // Paths that aren't under any known assistant dir (e.g. test fixtures)
        // still pass through, so tests don't need to mirror the real layout.
        if let path = event.transcriptPath,
           !path.isEmpty,
           CodingAssistant.claude.ownedByOther(sessionPath: path) {
            return
        }

        // Subagent events say what runs under the session, not what the
        // session itself is doing, so they must not become its last event.
        if event.eventName == "SubagentStart" {
            var running = runningSubagents[event.sessionId] ?? []
            // A subagent continued after it stopped starts again under its
            // own id; it is one agent, not two.
            if let id = event.agentId { running.removeAll { $0.agentId == id } }
            running.append(RunningSubagent(agentId: event.agentId, started: event.timestamp))
            runningSubagents[event.sessionId] = running
            return
        }
        if event.eventName == "SubagentStop" {
            var running = runningSubagents[event.sessionId] ?? []
            if let id = event.agentId {
                // A stop for a subagent never seen starting is not about
                // any of the running ones.
                if let index = running.firstIndex(where: { $0.agentId == id }) {
                    running.remove(at: index)
                }
            } else if let index = running.firstIndex(where: { $0.agentId == nil }) {
                // Events from a hook script that did not report ids: count.
                running.remove(at: index)
            }
            runningSubagents[event.sessionId] = running.isEmpty ? nil : running
            return
        }

        // A compaction fires SessionStart inside the same living process:
        // the turn, its pending stop, and its background subagents all carry
        // on through it, so it must not touch any of the session's state.
        if event.eventName == "SessionStart", event.source == "compact" {
            return
        }

        lastEvents[event.sessionId] = event

        if event.eventName == "Stop" {
            // Record stop — will be resolved after stopDelay if no follow-up prompt
            pendingStops[event.sessionId] = event.timestamp
        } else if event.eventName == "UserPromptSubmit" {
            // Clear pending stops on any new activity
            pendingStops.removeValue(forKey: event.sessionId)
            lastUserPromptTimes[event.sessionId] = event.timestamp
        } else if event.eventName == "SessionStart" {
            pendingStops.removeValue(forKey: event.sessionId)
            runningSubagents.removeValue(forKey: event.sessionId)
        } else if event.eventName == "SessionEnd" {
            runningSubagents.removeValue(forKey: event.sessionId)
        }
    }

    /// Whether the session still has subagents working under it.
    private func hasRunningSubagents(_ sessionId: String) -> Bool {
        guard let started = runningSubagents[sessionId], !started.isEmpty else { return false }
        let cutoff = Date.now.addingTimeInterval(-subagentTimeout)
        let live = started.filter { $0.started > cutoff }
        if live.count != started.count {
            runningSubagents[sessionId] = live.isEmpty ? nil : live
        }
        return !live.isEmpty
    }

    /// Timeout (seconds) before treating a hook-active session as timed out.
    /// Matches Claude Code's own ~5-minute timeout for long-running tool calls.
    private let activeTimeout: TimeInterval
    /// How long a quiet transcript still counts as working while its last
    /// entry is a tool call with no result yet: a long build or test run
    /// writes nothing until it finishes. Capped so a session killed
    /// mid-tool doesn't show work forever.
    private let toolCallTimeout: TimeInterval

    public func pollActivity(sessionPaths: [String: String]) async -> [String: ActivityState] {
        // Drop session paths clearly owned by another assistant (Gemini, Codex).
        // See handleHookEvent for rationale. Unowned paths (test fixtures) pass
        // through so existing tests don't need to mirror the real directory layout.
        let filtered = sessionPaths.filter { !CodingAssistant.claude.ownedByOther(sessionPath: $0.value) }

        // Cache paths for direct mtime checks in activityState()
        for (id, path) in filtered {
            self.sessionPaths[id] = path
        }

        let fileManager = FileManager.default
        var states: [String: ActivityState] = [:]

        for (sessionId, path) in filtered {
            guard let attrs = try? fileManager.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date else {
                states[sessionId] = .ended
                continue
            }

            lastMtimes[sessionId] = mtime

            let timeSinceModified = Date.now.timeIntervalSince(mtime)

            // Polling NEVER returns .activelyWorking — only hooks can confirm active work.
            // This prevents false "In Progress" cards for sessions started externally.
            if timeSinceModified < activeTimeout {
                // Modified within timeout window — session might be active but unconfirmed by hooks
                states[sessionId] = .idleWaiting
            } else if timeSinceModified < 3600 {
                // No activity for 5min-1hr — likely needs attention
                states[sessionId] = .needsAttention
            } else if timeSinceModified < 86400 {
                // A quiet transcript is not an exit: a session left open in a
                // terminal outside Kanban Code reads the same. Only SessionEnd
                // says the session is over (`.ended` moves the card to Done).
                states[sessionId] = .needsAttention
            } else {
                states[sessionId] = .stale
            }
        }

        // Store poll results for use by activityState(for:)
        for (id, state) in states {
            polledStates[id] = state
        }

        return states
    }

    public func activityState(for sessionId: String) async -> ActivityState {
        // A permission prompt blocks the main agent until the user answers,
        // whatever its subagents are doing.
        if isAwaitingPermission(sessionId) {
            return .awaitingPermission
        }

        // Subagents still running keep the session at work, whatever its own
        // last event says. The main agent can be back at the prompt with the
        // Stop hook already fired while they carry on.
        if hasRunningSubagents(sessionId), lastEvents[sessionId]?.eventName != "SessionEnd" {
            return .activelyWorking
        }

        // Check hook-based detection first
        guard let lastEvent = lastEvents[sessionId] else {
            // No hook events — use polled state if available.
            // Polling never returns .activelyWorking, so sessions without hooks
            // never appear in "In Progress".
            return polledStates[sessionId] ?? .stale
        }

        switch lastEvent.eventName {
        case "UserPromptSubmit":
            // After a prompt, Claude is actively working. Stay in this state until:
            // 1. A Stop hook fires (handled by the "Stop" case below)
            // 2. File stale >3s AND last jsonl line is "[Request interrupted by user]"
            //    → Ctrl+C detected instantly without waiting for 5-minute timeout
            // 3. File hasn't been modified for >5 minutes (safety net timeout)
            //    Handles: killed process, Claude's own tool timeout, abandoned sessions
            // 4. No file path cached (shouldn't happen) — fall back to hook age
            guard let path = sessionPaths[sessionId] else {
                let timeSince = Date.now.timeIntervalSince(lastEvent.timestamp)
                if timeSince > activeTimeout {
                    return polledStates[sessionId] ?? .needsAttention
                }
                return .activelyWorking
            }

            guard let fileAge = Self.fileAge(path) else {
                return .activelyWorking
            }

            // Safety net: 5-minute timeout for killed processes / abandoned sessions,
            // unless a tool call is still running
            if fileAge > activeTimeout {
                return isRunningToolCall(path: path, fileAge: fileAge) ? .activelyWorking : .needsAttention
            }

            // Fast Ctrl+C detection: file stopped changing >3s ago, check last line
            if fileAge > 3, Self.lastLineContainsInterrupt(path) {
                return .needsAttention
            }

            return .activelyWorking

        case "SessionStart":
            // Session opened or resumed — Claude is at the prompt waiting for input.
            // NOT actively working yet (that requires UserPromptSubmit).
            return .idleWaiting

        case "Stop":
            // Stop is the authoritative "turn ended" signal from Claude Code.
            // BUT: ralph loops and fast human replies fire a new UserPromptSubmit
            // within 1-2 seconds of Stop, and demoting for a few hundred ms
            // before the next prompt causes a visible Waiting ↔ In Progress
            // flicker. Use a short grace period (`stopDelay`) where we keep
            // showing activelyWorking; after that, snap to needsAttention.
            let sinceStop = Date.now.timeIntervalSince(lastEvent.timestamp)
            if sinceStop < stopDelay {
                return .activelyWorking
            }
            // Continuation detection: ralph-loop (and similar stop-hook
            // continuation frameworks) inject `additionalContext` on Stop,
            // so Claude runs another turn WITHOUT firing a new UserPromptSubmit.
            // The only signal we have is the transcript file being written to
            // after the Stop event. If mtime advanced past the Stop timestamp,
            // Claude is still working.
            if let path = sessionPaths[sessionId],
               let fileAge = Self.fileAge(path),
               fileAge < activeTimeout {
                let fileMtime = Date.now.addingTimeInterval(-fileAge)
                if fileMtime.timeIntervalSince(lastEvent.timestamp) > 1.0,
                   Self.hasEntry(after: lastEvent.timestamp.addingTimeInterval(1.0), path: path) {
                    return .activelyWorking
                }
            }
            // A `/goal` is checked by a Stop hook of its own: a model call
            // that writes nothing until it decides, after which an unmet goal
            // carries on with the next turn. Until its record lands, the
            // stop is that check running, not the end of the work.
            if sinceStop < activeTimeout, let goal = goalStatus(sessionId), !goal.met,
               (goal.at ?? .distantPast) < lastEvent.timestamp {
                return .activelyWorking
            }
            return .needsAttention
        case "SessionEnd":
            return .ended
        case "Notification":
            // Notification fires when Claude wants user attention (tool
            // approval, bash permission prompt, etc). Default to
            // needsAttention unless the transcript is still being written to
            // very recently — which indicates the user just auto-approved and
            // Claude is already resuming work.
            if let path = sessionPaths[sessionId],
               let fileAge = Self.fileAge(path) {
                let fileMtime = Date.now.addingTimeInterval(-fileAge)
                if fileAge < 5, Self.hasEntry(after: fileMtime.addingTimeInterval(-5), path: path) {
                    return .activelyWorking
                }
                // Answering the prompt (a permission, an AskUserQuestion)
                // fires no UserPromptSubmit, so this Notification stays the
                // last event for the rest of the turn. A transcript written
                // after it means the prompt was answered and Claude went on;
                // without this, every tool call longer than 5s read as
                // Waiting. The margin covers the hook timestamp's
                // whole-second resolution.
                if fileMtime.timeIntervalSince(lastEvent.timestamp) > 2.0,
                   fileAge < activeTimeout || isRunningToolCall(path: path, fileAge: fileAge),
                   Self.hasEntry(after: lastEvent.timestamp.addingTimeInterval(2.0), path: path) {
                    return .activelyWorking
                }
            }
            return .needsAttention
        default:
            // Unknown hook events — use polled state, never promote to activelyWorking
            return polledStates[sessionId] ?? .idleWaiting
        }
    }

    /// Whether the session has a `/goal` it has not reached yet.
    public func openGoal(for sessionId: String) async -> Bool {
        goalStatus(sessionId)?.met == false
    }

    private func goalStatus(_ sessionId: String) -> JsonlParser.GoalStatus? {
        guard let path = sessionPaths[sessionId] ?? lastEvents[sessionId]?.transcriptPath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        if let cached = goalStatuses[sessionId], cached.mtime == mtime { return cached.status }
        let status = try? JsonlParser.latestGoalStatus(from: path)
        goalStatuses[sessionId] = (mtime, status)
        return status
    }

    /// Whether a quiet transcript is waiting on a tool call that is still
    /// running, within `toolCallTimeout`.
    private func isRunningToolCall(path: String, fileAge: TimeInterval) -> Bool {
        fileAge < toolCallTimeout && Self.lastEntryIsPendingToolUse(path)
    }

    /// Whether the transcript's last conversation entry is an assistant
    /// message calling a tool, i.e. no tool result has come back yet.
    /// Bookkeeping lines (attachments, mode, titles) are skipped; a user
    /// entry, whether a tool result, a prompt or an interrupt, means no.
    static func lastEntryIsPendingToolUse(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }

        // A tool call carries its input (a whole file for Write), so read
        // more than one short line's worth.
        let tail = handle.tailText(maxBytes: 256 * 1024)

        for line in tail.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard line.contains("\"type\":\"assistant\"") || line.contains("\"type\":\"user\""),
                  let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "user" { return false }
            guard type == "assistant" else { continue }
            let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.contains { $0["type"] as? String == "tool_use" }
        }
        return false
    }

    /// Whether the session's last event is a permission prompt nobody has answered yet.
    ///
    /// Answering it, either way, writes the tool result to the transcript, so a
    /// transcript untouched since the prompt means the prompt is still up. The
    /// hook timestamp has whole-second resolution and the tool call is written
    /// just before the prompt shows, hence the tolerance.
    private func isAwaitingPermission(_ sessionId: String) -> Bool {
        guard let event = lastEvents[sessionId],
              event.eventName == "Notification",
              event.notificationType == "permission_prompt" else { return false }
        guard let path = sessionPaths[sessionId] ?? event.transcriptPath,
              let fileAge = Self.fileAge(path) else { return true }
        let fileMtime = Date.now.addingTimeInterval(-fileAge)
        return fileMtime.timeIntervalSince(event.timestamp) < 2.0
            || !Self.hasEntry(after: event.timestamp.addingTimeInterval(2.0), path: path)
    }

    /// Whether the transcript has a conversation entry (user or assistant)
    /// written after `date`.
    ///
    /// A newer mtime alone is not a write: an idle Claude process refreshes
    /// its transcript's mtime about once an hour without adding anything,
    /// which read as a turn running after the last Stop and pulled
    /// long-finished cards into In Progress. A transcript with no
    /// timestamped entry to go by counts as written.
    static func hasEntry(after date: Date, path: String) -> Bool {
        guard let last = lastEntryDate(path) else { return true }
        return last > date
    }

    /// Timestamp of the transcript's last user or assistant entry.
    /// Bookkeeping and system lines (hook summaries, away summaries) are
    /// skipped: they are not work.
    ///
    /// So is a compaction's summary. It is a user entry, but Claude Code
    /// writes it once the compaction is over, and an idle session compacts
    /// on its own before its prompt cache expires. Counted, it read as a
    /// turn running after the last Stop or Notification, and pulled a
    /// finished card back into In Progress for five minutes.
    static func lastEntryDate(_ path: String) -> Date? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        // An entry carries its tool input or output, so read well past one
        // short line.
        let tail = handle.tailText(maxBytes: 1024 * 1024)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in tail.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard line.contains("\"type\":\"assistant\"") || line.contains("\"type\":\"user\""),
                  let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String, type == "user" || type == "assistant",
                  obj["isCompactSummary"] as? Bool != true,
                  let stamp = obj["timestamp"] as? String,
                  let date = formatter.date(from: stamp) else { continue }
            return date
        }
        return nil
    }

    /// Quick mtime check — returns seconds since file was last modified, or nil on error.
    private static func fileAge(_ path: String) -> TimeInterval? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        return Date.now.timeIntervalSince(mtime)
    }

    /// Check if the last line of a .jsonl file contains "[Request interrupted by user]".
    /// Claude Code writes this synthetic user message on Ctrl+C.
    /// Reads from the end of the file for efficiency (avoids reading entire file).
    private static func lastLineContainsInterrupt(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }

        // Read the last 4KB — enough for the last jsonl line
        let tail = handle.tailText(maxBytes: 4096)

        // Find the last non-empty line
        let lines = tail.split(separator: "\n", omittingEmptySubsequences: true)
        guard let lastLine = lines.last else { return false }

        return lastLine.contains("Request interrupted by user")
    }

    /// Resolve all pending stops (call periodically from background orchestrator).
    public func resolvePendingStops() -> [String] {
        let now = Date.now
        var resolved: [String] = []
        for (sessionId, stopTime) in pendingStops {
            if now.timeIntervalSince(stopTime) >= stopDelay {
                resolved.append(sessionId)
            }
        }
        for id in resolved {
            pendingStops.removeValue(forKey: id)
        }
        return resolved
    }
}
