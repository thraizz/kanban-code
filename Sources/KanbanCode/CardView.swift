import SwiftUI
import AppKit
import KanbanCodeCore

struct CardView: View {
    let card: KanbanCodeCard
    let isSelected: Bool
    let onCopyConversationMarkdown: () -> Void
    let subagentCount: Int
    let activeDirectSubagentCount: Int
    let onShowSubagents: () -> Void
    var subagentsExpanded = true
    var onToggleSubagents: () -> Void = {}
    let onSetPinned: (_ isPinned: Bool) -> Void
    let onSetSelfCompactContextThreshold: (_ thresholdTokens: Int?) -> Void
    var onSelect: () -> Void = {}
    var onStart: () -> Void = {}
    var onResume: () -> Void = {}
    var onFork: (_ keepWorktree: Bool) -> Void = { _ in }
    var onRenameRequest: () -> Void = {}
    var onCopyResumeCmd: () -> Void = {}
    var onTrimSession: () -> Void = {}
    var onDiscover: () -> Void = {}
    var onCleanupWorktree: () -> Void = {}
    var canCleanupWorktree: Bool = true
    var onArchive: () -> Void = {}
    var onDelete: () -> Void = {}
    var availableProjects: [(name: String, path: String)] = []
    var onMoveToProject: (String) -> Void = { _ in }
    var onMoveToFolder: () -> Void = {}
    var enabledAssistants: [CodingAssistant] = []
    var onMigrateAssistant: (CodingAssistant) -> Void = { _ in }
    @Environment(\.configuredProjects) private var configuredProjects

    private var projectTint: Color? {
        guard let path = card.link.projectPath ?? card.session?.projectPath else { return nil }
        return ProjectColor.resolve(path: path, in: configuredProjects).color
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Title
            HStack(spacing: 5) {
                Text(card.displayTitle)
                    .font(.app(.body, weight: .medium))
                    .lineLimit(2)
                    .foregroundStyle(.primary)
            }

            // Project + branch + link icons
            HStack(spacing: 4) {
                if let projectName = card.projectName {
                    Label {
                        Text(projectName)
                    } icon: {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(projectTint ?? .secondary)
                    }
                    .font(.app(.caption))
                    .foregroundStyle(.secondary)
                }
                if let branch = card.link.worktreeLink?.branch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .font(.app(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)

            // Bottom row: badge + time + link indicators
            HStack(spacing: 6) {
                if card.link.cardLabel == .session {
                    AssistantIcon(assistant: card.link.effectiveAssistant)
                        .frame(width: CGFloat(14).scaled, height: CGFloat(14).scaled)
                        .foregroundStyle(Color.primary.opacity(0.4))
                } else {
                    CardLabelBadge(label: card.link.cardLabel)
                }

                Text(card.relativeTime)
                    .font(.app(.caption2))
                    .foregroundStyle(.tertiary)

                Spacer()

                CardBadgesRow(card: card)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 4) {
                if card.showSpinner {
                    CardActivitySpinner()
                } else if card.showsStartButton {
                    Button(action: onStart) {
                        Image(systemName: "play.fill")
                            .font(.app(size: 10))
                            .foregroundStyle(Color.green.opacity(0.8))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Color.green.opacity(0.08), in: Capsule())
                            .background(.ultraThinMaterial, in: Capsule())
                            .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                    }
                    .buttonStyle(.borderless)
                    .help("Start task")
                }

                if activeDirectSubagentCount > 0 {
                    SubagentDisclosureCaret(
                        isExpanded: subagentsExpanded,
                        childCount: activeDirectSubagentCount,
                        action: onToggleSubagents
                    )
                }
            }
            .padding(6)
        }
        // Selection sits on top of the project tint instead of replacing it,
        // so a selected card stays visible whatever its project color.
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(projectTint?.opacity(0.07) ?? Color.primary.opacity(0.04))
                if isSelected {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.accentColor.opacity(0.14))
                }
            }
        }
        .overlay(alignment: .leading) {
            if let projectTint {
                UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8)
                    .fill(projectTint.opacity(0.75))
                    .frame(width: 3)
            }
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1)
            }
        }
        .background {
            if card.activityState == .awaitingPermission {
                PermissionPromptPulse()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .contextMenu {
            CardActionsMenu(
                card: card,
                actions: CardActionsMenuActions(
                    onStart: onStart,
                    onResume: onResume,
                    onFork: onFork,
                    onRenameRequest: onRenameRequest,
                    onSetPinned: onSetPinned,
                    onSetSelfCompactContextThreshold: onSetSelfCompactContextThreshold,
                    onCopyResumeCmd: onCopyResumeCmd,
                    onCopyConversationMarkdown: onCopyConversationMarkdown,
                    subagentCount: subagentCount,
                    onShowSubagents: onShowSubagents,
                    onTrimSession: onTrimSession,
                    onCheckpoint: nil,
                    onAddLink: nil,
                    onUnlink: nil,
                    onDiscover: onDiscover,
                    onCleanupWorktree: onCleanupWorktree,
                    canCleanupWorktree: canCleanupWorktree,
                    onArchive: onArchive,
                    onDelete: onDelete,
                    onMoveToProject: onMoveToProject,
                    onMoveToFolder: onMoveToFolder,
                    onMigrateAssistant: onMigrateAssistant
                ),
                availableProjects: availableProjects,
                enabledAssistants: enabledAssistants
            )
        }
    }
}

// MARK: - Session Icon

/// Loads the session mascot PNG from the SPM bundle resource.
struct SessionIcon: View {
    /// When set, pre-sizes the NSImage so Menu Label icon slots respect the dimensions.
    var size: CGFloat?

    private static let sourceImage: NSImage? = {
        guard let url = Bundle.appResources.url(forResource: "clawd@2x", withExtension: "png", subdirectory: "Resources")
                ?? Bundle.appResources.url(forResource: "clawd", withExtension: "png", subdirectory: "Resources") else {
            return nil
        }
        let img = NSImage(contentsOf: url)
        img?.isTemplate = true
        return img
    }()

    /// NSImage suitable for use in NSMenuItem (template for dark mode support).
    static var menuImage: NSImage? { sourceImage }

    var body: some View {
        if let src = Self.sourceImage {
            if let size {
                // Pre-sized image for contexts like Menu Labels that ignore .frame()
                Image(nsImage: Self.resizedForMenu(src, to: size))
            } else {
                Image(nsImage: src)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            }
        }
    }

    /// Resize the source image for use in NSMenuItems. Internal so AssistantIcon can use it.
    static func resizedForMenu(_ img: NSImage, to size: CGFloat) -> NSImage {
        let result = NSImage(size: NSSize(width: size, height: size))
        result.lockFocus()
        img.draw(in: NSRect(x: 0, y: 0, width: size, height: size),
                 from: .zero, operation: .sourceOver, fraction: 1.0)
        result.unlockFocus()
        return result
    }
}

// MARK: - Assistant Icon

/// Displays the icon for a coding assistant.
struct AssistantIcon: View {
    let assistant: CodingAssistant

    var body: some View {
        switch assistant {
        case .claude:
            SessionIcon()
        case .gemini:
            GeminiSparkle()
        case .codex:
            CodexIcon()
        case .opencode:
            OpenCodeGlyph().fill(style: FillStyle(eoFill: true))
        case .pi:
            PiGlyph()
        }
    }

    /// NSImage for use in NSMenuItems — template mode for dark mode support.
    /// NOTE: The `size` parameter must be applied for Claude too (clawd PNG is high-res).
    /// Do not remove the resize call — without it the menu icon renders at full PNG resolution.
    static func menuImage(for assistant: CodingAssistant, size: CGFloat = 16) -> NSImage? {
        switch assistant {
        case .claude:
            guard let src = SessionIcon.menuImage else { return nil }
            return SessionIcon.resizedForMenu(src, to: size)
        case .gemini:
            return geminiMenuImage(size: size)
        case .codex:
            guard let src = CodexIcon.menuImage else { return nil }
            return SessionIcon.resizedForMenu(src, to: size)
        case .opencode:
            return shapeMenuImage(OpenCodeGlyph(), size: size)
        case .pi:
            // The menu image is drawn bottom-up.
            return shapeMenuImage(PiGlyph(upsideDown: true), size: size)
        }
    }

    private static func geminiMenuImage(size: CGFloat) -> NSImage {
        shapeMenuImage(GeminiSparkle(), size: size)
    }

    private static func shapeMenuImage(_ shape: some Shape, size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size))
        img.lockFocus()
        let path = shape.path(in: CGRect(origin: .zero, size: CGSize(width: size, height: size)))
        let bezier = NSBezierPath(cgPath: path.cgPath)
        bezier.windingRule = .evenOdd
        NSColor.black.setFill()
        bezier.fill()
        img.unlockFocus()
        img.isTemplate = true
        return img
    }
}

/// A plain block glyph for OpenCode: a square frame with its lower half
/// filled, drawn as a shape rather than a copy of the brand mark.
struct OpenCodeGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height) * 0.84
        let outer = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let stroke = side * 0.2
        let inner = outer.insetBy(dx: stroke, dy: stroke)
        var path = Path()
        path.addRect(outer)
        // Even-odd: the upper part of the inner square is the hole.
        path.addRect(CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: inner.height * 0.5))
        return path
    }
}

/// A plain π for Pi: a bar over two legs, drawn as a shape rather than a
/// copy of the brand mark.
struct PiGlyph: Shape {
    /// For a context whose y axis points up.
    var upsideDown = false

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
            let top = upsideDown ? 1 - y - height : y
            return CGRect(x: origin.x + x * side, y: origin.y + top * side, width: width * side, height: height * side)
        }
        var path = Path()
        path.addRect(box(0.1, 0.16, 0.8, 0.16))
        path.addRect(box(0.26, 0.32, 0.16, 0.54))
        path.addRect(box(0.58, 0.32, 0.16, 0.54))
        return path
    }
}

/// Loads the Codex SVG from the SPM bundle resource.
struct CodexIcon: View {
    private static let sourceImage: NSImage? = {
        guard let url = Bundle.appResources.url(
            forResource: "codex",
            withExtension: "svg",
            subdirectory: "Resources"
        ) else {
            return nil
        }
        let img = NSImage(contentsOf: url)
        img?.size = NSSize(width: 24, height: 24)
        img?.isTemplate = true
        return img
    }()

    /// NSImage suitable for use in NSMenuItem (template for dark mode support).
    static var menuImage: NSImage? { sourceImage }

    var body: some View {
        if let src = Self.sourceImage {
            Image(nsImage: src)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "curlybraces")
                .font(.system(size: 13, weight: .semibold))
        }
    }
}

/// The Gemini 4-pointed sparkle/star logo drawn as a SwiftUI Shape.
struct GeminiSparkle: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let cx = rect.midX
        let cy = rect.midY

        // 4-pointed star with curved concave sides
        let waist: CGFloat = 0.07

        return Path { p in
            // Start at top point
            p.move(to: CGPoint(x: cx, y: 0))

            // Top-right curve to right point
            p.addQuadCurve(
                to: CGPoint(x: w, y: cy),
                control: CGPoint(x: cx + w * waist, y: cy - h * waist)
            )

            // Right curve to bottom point
            p.addQuadCurve(
                to: CGPoint(x: cx, y: h),
                control: CGPoint(x: cx + w * waist, y: cy + h * waist)
            )

            // Bottom-left curve to left point
            p.addQuadCurve(
                to: CGPoint(x: 0, y: cy),
                control: CGPoint(x: cx - w * waist, y: cy + h * waist)
            )

            // Left curve back to top
            p.addQuadCurve(
                to: CGPoint(x: cx, y: 0),
                control: CGPoint(x: cx - w * waist, y: cy - h * waist)
            )

            p.closeSubpath()
        }
    }
}

// MARK: - Card Label Badge

struct CardLabelBadge: View {
    let label: CardLabel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(label.rawValue)
            .font(.app(size: 8, weight: .bold, design: .rounded))
            .foregroundStyle(colorScheme == .dark ? .black : .white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color, in: Capsule())
    }

    private var color: Color {
        switch label {
        case .session: .orange
        case .worktree: .green
        case .issue: .blue
        case .pr: .purple
        case .task: .gray
        }
    }
}

// MARK: - Rate Limit Badge

struct RateLimitBadge: View {
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.app(size: 8))
            Text("Rate Limited")
                .font(.app(size: 9, weight: .medium))
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.orange.opacity(0.15)))
        .foregroundStyle(.orange)
        .onHover { isHovering = $0 }
        .popover(isPresented: $isHovering, arrowEdge: .top) {
            Text("GitHub API rate limit exceeded.\nPR status updates paused for 5 minutes.")
                .font(.app(.caption))
                .padding(8)
                .fixedSize()
        }
    }
}

/// The card's agent stopped on its plan's usage limit; `text` says until when.
struct UsageLimitBadge: View {
    let text: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "pause.circle.fill")
                .font(.app(size: 8))
            Text("Usage limit")
                .font(.app(size: 9, weight: .medium))
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.orange.opacity(0.15)))
        .foregroundStyle(.orange)
        .help(text)
        .accessibilityLabel(text)
    }
}

// MARK: - Card Badges Row (reused by CardView + SearchCardRow)

/// Displays tmux, PR, rate limit, issue, image, and remote indicators for a card.
struct CardBadgesRow: View {
    let card: KanbanCodeCard

    var body: some View {
        // Session indicator. A lone assistant session is the normal case, so it
        // shows the assistant's own icon; the green terminal is reserved for
        // extra terminals the user opened alongside it.
        if let tmux = card.link.tmuxLink {
            if tmux.terminalCount > 1 {
                HStack(spacing: 2) {
                    Image(systemName: "terminal")
                        .font(.app(.caption2))
                        .foregroundStyle(.green)
                    Text(verbatim: "\(tmux.terminalCount)")
                        .font(.app(size: 9, weight: .bold))
                        .foregroundStyle(.green)
                }
                .help("\(tmux.terminalCount) terminals open")
            } else {
                HStack(spacing: 3) {
                    AssistantIcon(assistant: card.link.effectiveAssistant)
                        .frame(width: CGFloat(11).scaled, height: CGFloat(11).scaled)
                    if let model = card.liveModel {
                        Text(model)
                            .font(.app(size: 9, weight: .medium))
                    }
                }
                .foregroundStyle(Color.primary.opacity(0.45))
                .help(card.liveModel.map { "\(card.link.effectiveAssistant.displayName) session on \($0)" }
                    ?? "\(card.link.effectiveAssistant.displayName) session")
            }
        }

        // Memory under the card's terminals: quiet below half a gigabyte,
        // orange over the warning limit of Settings > Resources.
        if let memory = card.memory, memory.exceedsWarning || memory.totalBytes >= 512 * 1024 * 1024 {
            HStack(spacing: 2) {
                Image(systemName: "memorychip")
                Text(CardMemory.format(memory.totalBytes))
            }
            .font(.app(size: 9, weight: memory.exceedsWarning ? .bold : .medium))
            .foregroundStyle(memory.exceedsWarning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(Color.primary.opacity(0.45)))
            .help(memoryHelp(memory))
        }

        if let hibernation = card.link.hibernation, card.link.tmuxLink == nil {
            Image(systemName: "moon.zzz")
                .font(.app(.caption2))
                .foregroundStyle(.secondary)
                .help("Session stopped to free memory (\(hibernation.reason.label)). Resume brings it back.")
        }

        // PR badge(s) — worst status across all PRs
        if let primary = card.link.prLinks.sortedByPRDisplayPriority.first {
            let totalThreads = card.link.prLinks.compactMap(\.unresolvedThreads).reduce(0, +)
            PRBadge(status: card.link.worstPRStatus, prNumber: primary.number, unresolvedThreads: totalThreads)
            if card.link.prLinks.count > 1 {
                Text(verbatim: "+\(card.link.prLinks.count - 1)")
                    .font(.app(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }

        // Its agent stopped on the plan's usage limit
        if let limit = card.activeUsageLimit() {
            UsageLimitBadge(text: limit.pausedLine(assistant: card.link.effectiveAssistant.displayName))
        }

        // Rate limit badge
        if card.isRateLimited {
            RateLimitBadge()
        }

        // Issue indicator
        if let issue = card.link.issueLink {
            HStack(spacing: 2) {
                Image(systemName: "circle.circle")
                    .font(.app(.caption2))
                Text(verbatim: "\(issue.number)")
                    .font(.app(.caption2))
            }
            .foregroundStyle(.secondary)
        }

        // Image attachment indicator
        if let imgs = card.link.promptImagePaths, !imgs.isEmpty {
            Image(systemName: "photo")
                .font(.app(.caption2))
                .foregroundStyle(.secondary)
        }

        // Another master runs the card
        if let owner = card.owner {
            HStack(spacing: 2) {
                Image(systemName: owner.online ? "server.rack" : "wifi.slash")
                Text(owner.name)
                    .lineLimit(1)
            }
            .font(.app(.caption2))
            .foregroundStyle(owner.online ? Color.indigo : Color.secondary)
            .help(owner.online ? "Runs on \(owner.name)" : owner.outage.map { "Runs on \(owner.name). \($0.line)" } ?? "Runs on \(owner.name), which is offline")
        }

        // Remote execution indicator
        if let remote = card.link.remote, remote.mode == .boxd {
            // The filled cloud means the session runs on the machine right
            // now. A card that owns a machine but runs locally shows it as
            // parked, whatever the machine happens to be doing.
            let runningThere = card.link.isRemote && remote.pausedReason == nil
            Image(systemName: runningThere ? "cloud.fill" : "stop.circle")
                .font(.app(.caption2))
                .foregroundStyle(runningThere ? Color.teal : Color.secondary)
                .help(
                    runningThere
                        ? "Machine \(remote.machineName)"
                        : card.link.isRemote
                            ? "Machine \(remote.machineName): stopped (\(remote.pausedReason?.label ?? ""))"
                            : "Machine \(remote.machineName) is kept. The session runs on this Mac."
                )
        } else if card.link.isRemote {
            Image(systemName: "cloud")
                .font(.app(.caption2))
                .foregroundStyle(.teal)
        }
    }
}

extension CardBadgesRow {
    func memoryHelp(_ memory: CardMemory) -> String {
        var lines = ["\(CardMemory.format(memory.totalBytes)) under this card's terminals"]
        if memory.browserBytes > 0 {
            lines.append("Playwright browser: \(CardMemory.format(memory.browserBytes))")
        }
        if !memory.topCommand.isEmpty {
            lines.append("Biggest: \(memory.topCommand) (\(CardMemory.format(memory.topBytes)))")
        }
        return lines.joined(separator: "\n")
    }
}

/// Trailing disclosure control for a card's nested subagents. Points down when
/// collapsed to promise more rows below, and up when expanded to close them.
struct SubagentDisclosureCaret: View {
    let isExpanded: Bool
    let childCount: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                .font(.app(.caption2, weight: .semibold))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded
            ? "Hide \(childCount) subagent\(childCount == 1 ? "" : "s")"
            : "Show \(childCount) subagent\(childCount == 1 ? "" : "s")")
    }
}

/// Flashing red fill and border for a card whose session is blocked on a
/// permission prompt, so it stands out among cards that are merely waiting.
/// Pulses only while the window appears active: an endless animation keeps
/// the app and WindowServer redrawing at frame rate, which drains the battery
/// when the board sits in the background.
private struct PermissionPromptPulse: View {
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
            .fill(Color.red)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red, lineWidth: 1.5))
        if appearsActive {
            shape.phaseAnimator([0.12, 0.35]) { shape, opacity in
                shape.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.8)
            }
        } else {
            shape.opacity(0.35)
        }
    }
}

/// The working indicator of a card: a spinner while the window appears
/// active, a still icon otherwise, so busy cards in a background window do
/// not keep redrawing.
struct CardActivitySpinner: View {
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        if appearsActive {
            ProgressView()
                .controlSize(.small)
        } else {
            Image(systemName: "circle.dotted")
                .font(.app(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
        }
    }
}
