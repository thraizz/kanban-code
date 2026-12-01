import Foundation
import Testing
@testable import KanbanCodeCore

@Suite("Cards pursuing a /goal")
struct GoalColumnTests {

    private static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func goalLine(met: Bool, at date: Date, sentinel: Bool = false) -> String {
        let extra = sentinel ? #","sentinel":true"# : ""
        return #"{"type":"attachment","timestamp":"\#(stamp(date))","attachment":{"type":"goal_status","met":\#(met)\#(extra),"condition":"You merged the PR"}}"#
    }

    private static func entryLine(type: String, at date: Date) -> String {
        #"{"type":"\#(type)","timestamp":"\#(stamp(date))","message":{"content":[{"type":"text","text":"done"}]}}"#
    }

    private static func transcript(_ lines: [String]) -> (dir: String, path: String) {
        let dir = NSTemporaryDirectory() + "kanban-code-goal-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = (dir as NSString).appendingPathComponent("test.jsonl")
        try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return (dir, path)
    }

    // MARK: - Reading the goal

    @Test("The newest goal record says where the goal stands, and a cleared goal reads as met")
    func latestGoalRecord() throws {
        let start = Date.now.addingTimeInterval(-600)
        let open = Self.transcript([
            Self.goalLine(met: false, at: start, sentinel: true),
            Self.entryLine(type: "assistant", at: start.addingTimeInterval(10)),
            Self.goalLine(met: false, at: start.addingTimeInterval(20)),
        ])
        defer { try? FileManager.default.removeItem(atPath: open.dir) }
        let status = try #require(try JsonlParser.latestGoalStatus(from: open.path))
        #expect(!status.met)
        #expect(abs((status.at ?? .distantPast).timeIntervalSince(start.addingTimeInterval(20))) < 0.01)

        let cleared = Self.transcript([
            Self.goalLine(met: false, at: start, sentinel: true),
            Self.goalLine(met: true, at: start.addingTimeInterval(30), sentinel: true),
        ])
        defer { try? FileManager.default.removeItem(atPath: cleared.dir) }
        #expect(try JsonlParser.latestGoalStatus(from: cleared.path)?.met == true)

        let none = Self.transcript([Self.entryLine(type: "assistant", at: start)])
        defer { try? FileManager.default.removeItem(atPath: none.dir) }
        #expect(try JsonlParser.latestGoalStatus(from: none.path) == nil)
    }

    // MARK: - Activity

    @Test("A stop whose goal check has not reported yet is still work")
    func stopDuringGoalCheck() async {
        let stopTime = Date.now.addingTimeInterval(-30)
        let detector = ClaudeCodeActivityDetector(stopDelay: 1)
        await detector.handleHookEvent(HookEvent(sessionId: "s1", eventName: "Stop", timestamp: stopTime))
        let t = Self.transcript([
            Self.goalLine(met: false, at: stopTime.addingTimeInterval(-300), sentinel: true),
            Self.entryLine(type: "assistant", at: stopTime.addingTimeInterval(-1)),
        ])
        defer { try? FileManager.default.removeItem(atPath: t.dir) }
        _ = await detector.pollActivity(sessionPaths: ["s1": t.path])

        #expect(await detector.activityState(for: "s1") == .activelyWorking)
        #expect(await detector.openGoal(for: "s1"))
    }

    @Test("A goal check that found the goal unmet and went quiet stops the work")
    func goalCheckReportedUnmet() async {
        let stopTime = Date.now.addingTimeInterval(-30)
        let detector = ClaudeCodeActivityDetector(stopDelay: 1)
        await detector.handleHookEvent(HookEvent(sessionId: "s1", eventName: "Stop", timestamp: stopTime))
        let t = Self.transcript([
            Self.entryLine(type: "assistant", at: stopTime.addingTimeInterval(-1)),
            Self.goalLine(met: false, at: stopTime.addingTimeInterval(8)),
        ])
        defer { try? FileManager.default.removeItem(atPath: t.dir) }
        _ = await detector.pollActivity(sessionPaths: ["s1": t.path])

        #expect(await detector.activityState(for: "s1") == .needsAttention)
        #expect(await detector.openGoal(for: "s1"))
    }

    @Test("A reached goal leaves nothing open")
    func goalReached() async {
        let stopTime = Date.now.addingTimeInterval(-30)
        let detector = ClaudeCodeActivityDetector(stopDelay: 1)
        await detector.handleHookEvent(HookEvent(sessionId: "s1", eventName: "Stop", timestamp: stopTime))
        let t = Self.transcript([
            Self.goalLine(met: false, at: stopTime.addingTimeInterval(-300), sentinel: true),
            Self.entryLine(type: "assistant", at: stopTime.addingTimeInterval(-1)),
            Self.goalLine(met: true, at: stopTime.addingTimeInterval(8)),
        ])
        defer { try? FileManager.default.removeItem(atPath: t.dir) }
        _ = await detector.pollActivity(sessionPaths: ["s1": t.path])

        #expect(await detector.activityState(for: "s1") == .needsAttention)
        #expect(!(await detector.openGoal(for: "s1")))
    }

    // MARK: - Column

    private let merged = Link(
        sessionLink: SessionLink(sessionId: "s1"), prLinks: [PRLink(number: 1, status: .merged)])

    @Test("A merged pull request does not finish a card whose goal is still open")
    func mergedWithOpenGoal() {
        #expect(AssignColumn.assign(
            link: merged, activityState: .activelyWorking, hasPR: true, allPRsDone: true,
            hasLiveSession: true, hasOpenGoal: true) == .inProgress)
        #expect(AssignColumn.assign(
            link: merged, activityState: .needsAttention, hasPR: true, allPRsDone: true,
            hasLiveSession: true, hasOpenGoal: true) == .waiting)
    }

    @Test("A card is done once its goal is reached, or its session is gone")
    func mergedWithGoalSettled() {
        #expect(AssignColumn.assign(
            link: merged, activityState: .needsAttention, hasPR: true, allPRsDone: true,
            hasLiveSession: true, hasOpenGoal: false) == .done)
        #expect(AssignColumn.assign(
            link: merged, activityState: .needsAttention, hasPR: true, allPRsDone: true,
            hasLiveSession: false, hasOpenGoal: true) == .done)
    }

    @Test("A goal that stops short with its pull request open waits on the human, not on review")
    func openPRWithOpenGoal() {
        let link = Link(sessionLink: SessionLink(sessionId: "s1"), prLinks: [PRLink(number: 1, status: .reviewNeeded)])
        #expect(AssignColumn.assign(
            link: link, activityState: .needsAttention, hasPR: true,
            hasLiveSession: true, hasOpenGoal: true) == .waiting)
        #expect(AssignColumn.assign(
            link: link, activityState: .needsAttention, hasPR: true,
            hasLiveSession: true, hasOpenGoal: false) == .inReview)
    }
}
