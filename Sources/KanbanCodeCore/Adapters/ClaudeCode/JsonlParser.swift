import Foundation

/// Parses Claude Code .jsonl files line-by-line using streaming.
/// Handles arbitrarily large lines (57KB+).
public enum JsonlParser {

    /// Metadata extracted from a session .jsonl file.
    public struct SessionMetadata: Sendable {
        public let sessionId: String
        public var firstPrompt: String?
        public var projectPath: String?
        public var gitBranch: String?
        public var messageCount: Int
        /// The `entrypoint` Claude Code stamps on its records ("cli", "sdk-cli").
        public var entrypoint: String?

        public init(
            sessionId: String,
            firstPrompt: String? = nil,
            projectPath: String? = nil,
            gitBranch: String? = nil,
            messageCount: Int = 0,
            entrypoint: String? = nil
        ) {
            self.sessionId = sessionId
            self.firstPrompt = firstPrompt
            self.projectPath = projectPath
            self.gitBranch = gitBranch
            self.messageCount = messageCount
            self.entrypoint = entrypoint
        }
    }

    /// Extract session metadata by streaming through the .jsonl file.
    /// Stops early once the first user message is found (for efficiency).
    /// The first prompt is cut to a `PromptPreview` of `firstPromptLimit`
    /// characters; nil keeps it whole.
    public static func extractMetadata(
        from filePath: String,
        firstPromptLimit: Int? = PromptPreview.discoveredLimit
    ) async throws -> SessionMetadata? {
        let sessionId = (filePath as NSString).lastPathComponent.replacingOccurrences(of: ".jsonl", with: "")

        guard FileManager.default.fileExists(atPath: filePath) else { return nil }

        let url = URL(fileURLWithPath: filePath)
        var metadata = SessionMetadata(sessionId: sessionId)
        var foundFirstUserMessage = false

        // Stream line-by-line using FileHandle + AsyncBytes
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        for try await line in handle.blockLines {
            guard !line.isEmpty else { continue }

            // Quick pre-filter before JSON parsing
            guard line.contains("\"type\"") else { continue }

            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            guard let type = obj["type"] as? String else { continue }

            // Extract project path from cwd
            if metadata.projectPath == nil, let cwd = obj["cwd"] as? String {
                metadata.projectPath = cwd
            }

            // Extract git branch
            if metadata.gitBranch == nil, let branch = obj["gitBranch"] as? String {
                metadata.gitBranch = branch
            }

            if metadata.entrypoint == nil, let entrypoint = obj["entrypoint"] as? String {
                metadata.entrypoint = entrypoint
            }

            if type == "user" || type == "assistant" {
                metadata.messageCount += 1
            }

            // Extract first user message (skip metadata injected by Claude Code)
            if type == "user" && !foundFirstUserMessage {
                if isMetadataMessage(obj) { continue }
                let text = extractTextContent(from: obj).map { InjectedPromptText.strip(stripMetadataTags($0)) }
                if let text, text.isEmpty { continue }
                foundFirstUserMessage = true
                if let text {
                    metadata.firstPrompt = firstPromptLimit.map { PromptPreview.make(text, limit: $0) } ?? text
                }
            }

            // Stop early — we only need first prompt + enough messages to confirm non-empty
            if metadata.messageCount >= 5 && foundFirstUserMessage {
                break
            }
        }

        guard metadata.messageCount > 0 else { return nil }
        return metadata
    }

    /// When the transcript was last written to: the newest `timestamp` among
    /// its last lines.
    ///
    /// The file's mtime is not that. An interactive Claude process refreshes
    /// its own transcript's mtime every hour (so the retention sweep never
    /// deletes a live session) without writing anything, which made cards
    /// idle for days read as active an hour ago. Nil when the tail holds no
    /// timestamped line.
    public static func lastWrittenAt(_ filePath: String, tailBytes: UInt64 = 64 * 1024) -> Date? {
        guard let handle = FileHandle(forReadingAtPath: filePath) else { return nil }
        defer { try? handle.close() }
        let tail = handle.tailText(maxBytes: tailBytes)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in tail.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard line.contains("\"timestamp\""),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stamp = obj["timestamp"] as? String,
                  let date = formatter.date(from: stamp) else { continue }
            return date
        }
        return nil
    }

    /// The time a transcript last changed: its newest timestamped line,
    /// falling back to the mtime when it has none. Never later than the mtime.
    public static func writeTime(of filePath: String, mtime: Date) -> Date {
        guard let written = lastWrittenAt(filePath) else { return mtime }
        return min(written, mtime)
    }

    /// Where and how a session was started: the first `cwd` and
    /// `entrypoint` its transcript records. Reads only the first lines that
    /// carry them, so it costs far less than `extractMetadata`.
    public static func extractLaunchContext(
        from filePath: String,
        maxLines: Int = 20
    ) async throws -> (cwd: String?, entrypoint: String?) {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
        defer { try? handle.close() }
        var cwd: String?
        var entrypoint: String?
        var read = 0
        for try await line in handle.blockLines {
            read += 1
            if read > maxLines { break }
            guard line.contains("\"cwd\"") || line.contains("\"entrypoint\""),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if cwd == nil { cwd = obj["cwd"] as? String }
            if entrypoint == nil { entrypoint = obj["entrypoint"] as? String }
            if cwd != nil, entrypoint != nil { break }
        }
        return (cwd, entrypoint)
    }

    /// Extract text content from a message object.
    static func extractTextContent(from obj: [String: Any]) -> String? {
        guard let message = obj["message"] as? [String: Any],
              let content = message["content"] else {
            return nil
        }

        // Content can be a string or an array of content blocks
        if let text = content as? String {
            return text
        }

        if let blocks = content as? [[String: Any]] {
            let texts = blocks.compactMap { block -> String? in
                guard block["type"] as? String == "text" else { return nil }
                return block["text"] as? String
            }
            let joined = texts.joined(separator: "\n")
            return joined.isEmpty ? nil : joined
        }

        return nil
    }

    /// A branch discovered from scanning a conversation, with the repo it was pushed from.
    public struct DiscoveredBranch: Sendable, Equatable, Hashable {
        public let branch: String
        /// Git repo root where the push happened. nil = same as session's projectPath.
        public let repoPath: String?
    }

    /// A pull request the session recorded itself working on.
    public struct DiscoveredPR: Sendable, Equatable, Hashable {
        public let number: Int
        /// The repository as `owner/name`, which is how the record names it.
        public let repository: String?
        public let url: String?

        public init(number: Int, repository: String?, url: String?) {
            self.number = number
            self.repository = repository
            self.url = url
        }
    }

    /// Pull requests the session recorded working on.
    ///
    /// A `pr-link` record is written whenever a session takes up a pull
    /// request. It is the only trace of one whose branch the session never
    /// pushed, which covers every pull request reviewed on someone else's
    /// branch and every one driven from another worktree. Branch scanning
    /// cannot see those at all.
    public static func extractLinkedPRs(from filePath: String, startOffset: Int? = nil) async throws
        -> [DiscoveredPR]
    {
        guard FileManager.default.fileExists(atPath: filePath) else { return [] }

        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
        defer { try? handle.close() }
        if let offset = startOffset, offset > 0 {
            handle.seek(toFileOffset: UInt64(offset))
        }

        var found: [DiscoveredPR] = []
        var seen = Set<Int>()
        for try await line in handle.blockLines {
            guard line.contains("\"pr-link\"") else { continue }
            guard let data = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let pr = self.linkedPR(from: obj), seen.insert(pr.number).inserted
            else { continue }
            found.append(pr)
        }
        return found
    }

    /// The newest pull request the session recorded working on.
    ///
    /// Read backwards and bounded, because this runs on a timer against files
    /// that reach a hundred megabytes. A session at work on a pull request
    /// writes a record every few turns, so the newest one sits near the end;
    /// anything older than the window is left to explicit discovery.
    public static func extractLatestLinkedPR(
        from filePath: String,
        within maxBytes: Int = 2 * 1024 * 1024
    ) async throws -> DiscoveredPR? {
        var latest: DiscoveredPR?
        try self.scanLinesBackwards(filePath: filePath, stopAtOffset: 0, maxBytes: maxBytes) {
            line in
            guard line.contains("\"pr-link\""),
                let data = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let pr = self.linkedPR(from: obj)
            else { return false }
            latest = pr
            return true
        }
        return latest
    }

    /// Where the session's `/goal` stands, by the newest `goal_status` record.
    public struct GoalStatus: Sendable, Equatable {
        /// False while the goal waits to be reached. Reaching it and
        /// `/goal clear` both write a record with `met` true.
        public let met: Bool
        /// When the record was written: setting the goal, each check of it
        /// at the end of a turn, and its clearing.
        public let at: Date?

        public init(met: Bool, at: Date?) {
            self.met = met
            self.at = at
        }
    }

    /// The newest `goal_status` record, or nil when the window holds none.
    ///
    /// Bounded like `extractLatestLinkedPR`: an open goal is checked at the
    /// end of every turn, so its newest record sits near the end.
    public static func latestGoalStatus(
        from filePath: String,
        within maxBytes: Int = 4 * 1024 * 1024
    ) throws -> GoalStatus? {
        var latest: GoalStatus?
        try self.scanLinesBackwards(filePath: filePath, stopAtOffset: 0, maxBytes: maxBytes) {
            line in
            guard line.contains("\"goal_status\""),
                let data = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let attachment = obj["attachment"] as? [String: Any],
                attachment["type"] as? String == "goal_status",
                let met = attachment["met"] as? Bool
            else { return false }
            latest = GoalStatus(met: met, at: (obj["timestamp"] as? String).flatMap(parseTimestamp))
            return true
        }
        return latest
    }

    private static func parseTimestamp(_ stamp: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: stamp)
    }

    private static func linkedPR(from obj: [String: Any]) -> DiscoveredPR? {
        guard obj["type"] as? String == "pr-link" else { return nil }
        let number: Int?
        switch obj["prNumber"] {
        case let value as Int: number = value
        case let value as String: number = Int(value)
        default: number = nil
        }
        guard let number, number > 0 else { return nil }
        return DiscoveredPR(
            number: number,
            repository: obj["prRepository"] as? String,
            url: obj["prUrl"] as? String
        )
    }

    /// Walk a file's lines newest first, in reverse chunks, stopping when
    /// `handler` returns true or the scan runs out of range.
    private static func scanLinesBackwards(
        filePath: String,
        stopAtOffset: Int,
        maxBytes: Int? = nil,
        handler: (String) -> Bool
    ) throws {
        guard FileManager.default.fileExists(atPath: filePath) else { return }

        let attrs = try FileManager.default.attributesOfItem(atPath: filePath)
        let fileSize = (attrs[.size] as? Int) ?? 0
        let floor = maxBytes.map { max(stopAtOffset, fileSize - $0) } ?? stopAtOffset
        guard fileSize > floor else { return }

        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
        defer { try? handle.close() }

        let chunkSize = 256 * 1024
        var trailingPartial = ""  // start of a line split by the chunk boundary
        var currentEnd = fileSize

        while currentEnd > floor {
            let readStart = max(currentEnd - chunkSize, floor)
            let readCount = currentEnd - readStart

            handle.seek(toFileOffset: UInt64(readStart))
            guard let chunkData = try? handle.read(upToCount: readCount),
                var chunkStr = String(data: chunkData, encoding: .utf8)
            else {
                currentEnd = readStart
                continue
            }

            // The trailing partial is the start of a line whose end was in the
            // next chunk. Appending reconstructs the full line at the boundary.
            chunkStr += trailingPartial

            var lines = chunkStr.split(separator: "\n", omittingEmptySubsequences: false).map(
                String.init)

            // First element may be a partial line, unless the scan is at the
            // start of its range.
            if readStart > floor {
                trailingPartial = lines.removeFirst()
            } else {
                trailingPartial = ""
            }

            for line in lines.reversed() where !line.isEmpty {
                if handler(line) { return }
            }

            currentEnd = readStart
        }
    }

    /// Scan a session JSONL for branches that were pushed to a remote.
    /// Looks for git branch activity in Bash tool_use blocks:
    /// `git push`, `git checkout -b`, `git switch -c`, `git worktree add -b`, `git branch <name>`.
    /// Returns deduplicated branches with their repo paths (excluding main/master).
    public static func extractPushedBranches(from filePath: String, startOffset: Int? = nil) async throws -> [DiscoveredBranch] {
        guard FileManager.default.fileExists(atPath: filePath) else { return [] }

        let url = URL(fileURLWithPath: filePath)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        // Seek past already-scanned bytes (incremental scanning).
        // The first partial line after seeking will fail JSON parse and be skipped.
        if let offset = startOffset, offset > 0 {
            handle.seek(toFileOffset: UInt64(offset))
        }

        var branches = Set<DiscoveredBranch>()
        for try await line in handle.blockLines {
            collectBranches(inLine: line, into: &branches)
        }
        return Array(branches).sorted { $0.branch < $1.branch }
    }

    /// `extractPushedBranches` reading the file in one go, with no suspension
    /// per line. For many small files at once (a session's agent
    /// transcripts), where a suspension per line left the scan queued
    /// behind other work for seconds.
    public static func extractPushedBranchesSync(from filePath: String, startOffset: Int = 0) -> [DiscoveredBranch] {
        guard let handle = FileHandle(forReadingAtPath: filePath) else { return [] }
        defer { try? handle.close() }
        if startOffset > 0 { handle.seek(toFileOffset: UInt64(startOffset)) }
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return [] }

        // Check the bytes of each line before decoding and parsing it: only
        // a Bash call that runs git can name a branch, and parsing every tool
        // call (file writes carry whole files) is what made a first read of
        // an agent-heavy session take seconds.
        let needles: [[UInt8]] = [Array("\"tool_use\"".utf8), Array("\"Bash\"".utf8), Array("git".utf8)]
        var lines: [String] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var start = 0
            let end = raw.count
            while start < end {
                let rest = end - start
                let nl = memchr(base + start, Int32(UInt8(ascii: "\n")), rest)
                let lineEnd = nl.map { base.distance(to: UnsafeRawPointer($0)) } ?? end
                let length = lineEnd - start
                let matches = needles.allSatisfy { needle in
                    needle.withUnsafeBytes { memmem(base + start, length, $0.baseAddress!, needle.count) != nil }
                }
                if matches {
                    lines.append(String(decoding: UnsafeRawBufferPointer(rebasing: raw[start..<lineEnd]), as: UTF8.self))
                }
                start = lineEnd + 1
            }
        }

        var branches = Set<DiscoveredBranch>()
        for line in lines {
            collectBranches(inLine: line, into: &branches)
        }
        return Array(branches).sorted { $0.branch < $1.branch }
    }

    // Branch patterns, compiled once: a regex literal is built anew each
    // time its declaration runs.
    // Every pattern allows global options before the subcommand
    // (`git -C <dir> push`, `git -c k=v checkout`), the way agents write it.
    // Regex: git push [flags...] <remote> <branch>
    nonisolated(unsafe) private static let pushRegex = /git(?:\s+-[Cc]\s+\S+)*\s+push\s+(?:-[^\s]+\s+)*[A-Za-z0-9_][A-Za-z0-9_.\-]*\s+([^\s;&|]+)/
    // Regex: git checkout -b <branch> or git checkout -B <branch>
    nonisolated(unsafe) private static let checkoutBranchRegex = /git(?:\s+-[Cc]\s+\S+)*\s+checkout\s+-[bB]\s+(\S+)/
    // Regex: git switch -c <branch> or git switch --create <branch>
    nonisolated(unsafe) private static let switchCreateRegex = /git(?:\s+-[Cc]\s+\S+)*\s+switch\s+(?:-c|--create)\s+(\S+)/
    // Regex: git worktree add ... -b <branch>, with -b before or after the
    // path and other flags anywhere (`add -q -b br path`, `add path -b br`)
    nonisolated(unsafe) private static let worktreeAddRegex = /git(?:\s+-[Cc]\s+\S+)*\s+worktree\s+add\s+(?:[^\s;|&]+\s+)*?-[bB]\s+([^\s;|&]+)/
    // Regex: cd <path> && ... (extract the directory before && chains)
    nonisolated(unsafe) private static let cdRegex = /cd\s+([^\s;&]+)\s*&&/

    /// The branches one transcript line's Bash commands create or push.
    private static func collectBranches(inLine line: String, into branches: inout Set<DiscoveredBranch>) {
        guard !line.isEmpty else { return }

        // Only parse lines that might contain tool_use (Bash commands)
        guard line.contains("\"tool_use\"") else { return }

        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else {
            return
        }


        for block in content {
            guard block["type"] as? String == "tool_use",
                  block["name"] as? String == "Bash",
                  let input = block["input"] as? [String: Any],
                  let command = input["command"] as? String,
                  command.contains("git") else { continue }

            // Extract cd path if present (e.g. "cd /path/to/repo && git push ...")
            var repoPath: String?
            if command.contains("cd "), let cdMatch = command.firstMatch(of: cdRegex) {
                let path = String(cdMatch.output.1)
                // Resolve to git root: strip .claude/worktrees/<name> suffix
                repoPath = resolveGitRoot(path)
            } else if command.contains("-C"), let dir = gitDirOption(in: command) {
                // `git -C /repo …` names the repository outright.
                repoPath = resolveGitRoot(dir)
            } else if let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                // A command with no `cd` runs where the session runs, and
                // the record says where that is. Without it the branch
                // carries no repository, and the lookup falls back to the
                // card's project, which is a different repository whenever
                // the session works outside it.
                repoPath = resolveGitRoot(cwd)
            }

            func addBranch(_ ref: String) {
                if let branch = pushedBranchName(ref) {
                    branches.insert(DiscoveredBranch(branch: branch, repoPath: repoPath))
                }
            }

            // Swift regexes backtrack slowly through long commands (scripts,
            // heredocs): run each only on a command that names its subcommand.
            if command.contains("push") {
                for match in command.matches(of: pushRegex) { addBranch(String(match.output.1)) }
            }
            if command.contains("checkout") {
                for match in command.matches(of: checkoutBranchRegex) { addBranch(String(match.output.1)) }
            }
            if command.contains("switch") {
                for match in command.matches(of: switchCreateRegex) { addBranch(String(match.output.1)) }
            }
            if command.contains("worktree") {
                for match in command.matches(of: worktreeAddRegex) { addBranch(String(match.output.1)) }
            }
        }
    }

    /// The branch a pushed ref names on the remote, nil for the default
    /// branches and flags. `HEAD:main` pushes to main, `+a:refs/heads/b` to b.
    static func pushedBranchName(_ ref: String) -> String? {
        var branch = Substring(ref)
        if branch.hasPrefix("+") { branch = branch.dropFirst() }
        if let colon = branch.lastIndex(of: ":") { branch = branch[branch.index(after: colon)...] }
        if branch.hasPrefix("refs/heads/") { branch = branch.dropFirst("refs/heads/".count) }
        guard !branch.isEmpty, branch != "main", branch != "master", branch != "HEAD", !branch.hasPrefix("-") else {
            return nil
        }
        return String(branch)
    }

    /// Scan a session JSONL bottom-up for the most recently pushed branch.
    /// Reads in reverse chunks and stops at the first match.
    /// `stopAtOffset` is the lower bound (e.g. a watermark); bytes before it are not scanned.
    /// `maxBytes` caps how far back from the end it reads: a long session can
    /// be hundreds of megabytes with its last feature push far behind.
    public static func extractLatestPushedBranch(
        from filePath: String,
        stopAtOffset: Int = 0,
        maxBytes: Int? = nil
    ) async throws -> DiscoveredBranch? {
        guard FileManager.default.fileExists(atPath: filePath) else { return nil }

        let attrs = try FileManager.default.attributesOfItem(atPath: filePath)
        let fileSize = (attrs[.size] as? Int) ?? 0
        let stopAtOffset = maxBytes.map { max(stopAtOffset, fileSize - $0) } ?? stopAtOffset
        guard fileSize > stopAtOffset else { return nil }

        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
        defer { try? handle.close() }

        let pushRegex = /git(?:\s+-[Cc]\s+\S+)*\s+push\s+(?:-[^\s]+\s+)*[A-Za-z0-9_][A-Za-z0-9_.\-]*\s+([^\s;&|]+)/
        let cdRegex = /cd\s+([^\s;&]+)\s*&&/

        let chunkSize = 256 * 1024
        var trailingPartial = "" // start of a line split by the chunk boundary
        var currentEnd = fileSize

        while currentEnd > stopAtOffset {
            let readStart = max(currentEnd - chunkSize, stopAtOffset)
            let readCount = currentEnd - readStart

            handle.seek(toFileOffset: UInt64(readStart))
            guard let chunkData = try? handle.read(upToCount: readCount),
                  var chunkStr = String(data: chunkData, encoding: .utf8) else {
                currentEnd = readStart
                continue
            }

            // The trailing partial is the start of a line whose end was in the next chunk.
            // Appending reconstructs the full line at the boundary.
            chunkStr += trailingPartial

            var lines = chunkStr.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

            // First element may be a partial line (unless we're at the start of the scan range)
            if readStart > stopAtOffset {
                trailingPartial = lines.removeFirst()
            } else {
                trailingPartial = ""
            }

            // Process lines newest-first (reverse order)
            for line in lines.reversed() {
                guard !line.isEmpty, line.contains("\"tool_use\"") else { continue }

                guard let lineData = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let message = obj["message"] as? [String: Any],
                      let content = message["content"] as? [[String: Any]] else { continue }

                // Scan blocks in reverse too — last tool_use in the message is most recent
                for block in content.reversed() {
                    guard block["type"] as? String == "tool_use",
                          block["name"] as? String == "Bash",
                          let input = block["input"] as? [String: Any],
                          let command = input["command"] as? String else { continue }

                    var repoPath: String?
                    if let cdMatch = command.firstMatch(of: cdRegex) {
                        repoPath = resolveGitRoot(String(cdMatch.output.1))
                    } else if let dir = gitDirOption(in: command) {
                        repoPath = resolveGitRoot(dir)
                    } else if let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                        repoPath = resolveGitRoot(cwd)
                    }

                    if let match = command.firstMatch(of: pushRegex),
                       let branch = pushedBranchName(String(match.output.1)) {
                        return DiscoveredBranch(branch: branch, repoPath: repoPath)
                    }
                }
            }

            currentEnd = readStart
        }

        return nil
    }

    /// Resolve a path to its likely git root.
    /// Strips `.claude/worktrees/<name>` suffix since worktrees are inside the repo.
    /// The directory of a `git -C <dir>` option, when it is an absolute path.
    /// A shell variable (`git -C $ROOT`) says nothing here.
    static func gitDirOption(in command: String) -> String? {
        guard let match = command.firstMatch(of: /git\s+-C\s+["']?(\/[^\s"';&|]+)/) else { return nil }
        return String(match.output.1)
    }

    /// The transcripts of the background agents a Claude Code session
    /// started: `<session>/subagents/agent-*.jsonl` beside `<session>.jsonl`.
    /// Their commands are not in the session's own file, so a branch an
    /// agent creates or pushes is only found here.
    public static func subagentTranscriptPaths(forSession sessionPath: String) -> [String] {
        guard sessionPath.hasSuffix(".jsonl") else { return [] }
        let dir = String(sessionPath.dropLast(".jsonl".count)) + "/subagents"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        return names.filter { $0.hasSuffix(".jsonl") }.sorted().map { dir + "/" + $0 }
    }

    private static func resolveGitRoot(_ path: String) -> String {
        // Pattern: /repo/.claude/worktrees/<name> → /repo
        if let range = path.range(of: "/.claude/worktrees/") {
            return String(path[path.startIndex..<range.lowerBound])
        }
        return path
    }

    // MARK: - Metadata message detection

    /// Known metadata XML tag names injected by Claude Code.
    private static let metadataTagNames = [
        "local-command-caveat",
        "command-name",
        "command-message",
        "command-args",
        "local-command-stdout",
    ]

    /// Regex matching any known metadata XML tag pair (greedy within each pair).
    private nonisolated(unsafe) static let metadataTagRegex: Regex<(Substring, Substring)> = {
        let tagPattern = metadataTagNames.joined(separator: "|")
        return try! Regex("<(\(tagPattern))>[\\s\\S]*?</\\1>")
    }()

    /// True if this user message is purely internal metadata (skip for prompt extraction).
    /// Matches `isMeta: true` messages and messages whose content is entirely metadata tags.
    public static func isMetadataMessage(_ obj: [String: Any]) -> Bool {
        if obj["isMeta"] as? Bool == true { return true }
        guard let text = extractTextContent(from: obj), !text.isEmpty else { return false }
        let stripped = stripMetadataTags(text)
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True only for `isMeta: true` messages (the `<local-command-caveat>` wrapper).
    /// These are hidden entirely from the History tab.
    public static func isCaveatMessage(_ obj: [String: Any]) -> Bool {
        obj["isMeta"] as? Bool == true
    }

    /// True if this user message contains `<local-command-stdout>` output.
    /// These should be displayed as assistant-style responses.
    public static func isLocalCommandStdout(_ obj: [String: Any]) -> Bool {
        guard let text = extractTextContent(from: obj) else { return false }
        return text.contains("<local-command-stdout>")
    }

    /// Extract command name from `<command-name>/foo</command-name>` → `/foo`.
    public static func parseLocalCommand(_ text: String) -> String? {
        let regex = try! Regex("<command-name>([\\s\\S]*?)</command-name>")
        guard let match = text.firstMatch(of: regex) else { return nil }
        let command = String(match.output[1].substring!)
        return command.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Render Claude local slash-command metadata without dropping the user's
    /// real prompt. Pure commands still show cleanly as `/clear`, while
    /// command-message/command-args or adjacent plain text are preserved.
    public static func parseLocalCommandDisplay(_ text: String) -> String? {
        guard let command = parseLocalCommand(text) else { return nil }

        let message = parseTag("command-message", in: text)
        if !message.isEmpty {
            return "\(command)\n\n\(message)"
        }

        let args = parseTag("command-args", in: text)
        if !args.isEmpty {
            return "\(command) \(args)"
        }

        let cleaned = stripMetadataTags(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            return "\(command)\n\n\(cleaned)"
        }

        return command
    }

    /// Extract output text from `<local-command-stdout>text</local-command-stdout>`.
    /// The output comes from a terminal, so the escape codes it styles itself
    /// with come out: the chat renders plain text, where they read as noise.
    public static func parseLocalCommandStdout(_ text: String) -> String? {
        let regex = try! Regex("<local-command-stdout>([\\s\\S]*?)</local-command-stdout>")
        guard let match = text.firstMatch(of: regex) else { return nil }
        let output = String(match.output[1].substring!)
            .replacing(Self.ansiEscapeRegex, with: "")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated(unsafe) static let ansiEscapeRegex =
        try! Regex("\u{1B}\\[[0-9;?]*[A-Za-z]")

    private static func parseTag(_ tag: String, in text: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: tag)
        let regex = try! Regex("<\(escaped)>([\\s\\S]*?)</\(escaped)>")
        guard let match = text.firstMatch(of: regex) else { return "" }
        return String(match.output[1].substring!)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Remove all known metadata XML tag pairs, returning the remaining text.
    public static func stripMetadataTags(_ text: String) -> String {
        text.replacing(metadataTagRegex, with: "")
    }

    /// Decode a Claude projects directory name to a filesystem path.
    /// e.g., "-Users-rchaves-Projects-remote-langwatch" → "/Users/rchaves/Projects/remote/langwatch"
    public static func decodeDirectoryName(_ name: String) -> String {
        // Replace leading dash with /, then remaining dashes that are path separators
        // The pattern is: dashes are used as path separators
        var result = name
        if result.hasPrefix("-") {
            result = "/" + String(result.dropFirst())
        }
        // Replace dashes that are path separators (between path components)
        // Heuristic: a dash followed by an uppercase letter is a path separator
        // Actually, Claude uses dashes for ALL path separators
        result = result.replacingOccurrences(of: "-", with: "/")
        return result
    }
}
