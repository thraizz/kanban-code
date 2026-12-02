import Foundation
import Testing
@testable import KanbanCodeCore

@Suite("Parent cards and cards dragged out of Done")
struct ParentColumnTests {

    private static func merged(id: String = "parent") -> Link {
        Link(id: id, sessionLink: SessionLink(sessionId: "s-\(id)"), prLinks: [PRLink(number: 1, status: .merged)])
    }

    @Test("A parent resting between check-ins stays In Progress while a child works")
    func parentWithWorkingChild() {
        let parent = Self.merged()
        #expect(AssignColumn.assign(
            link: parent, activityState: .needsAttention, hasPR: true, allPRsDone: true,
            hasLiveSession: true, hasWorkingChild: true) == .inProgress)
        #expect(AssignColumn.assign(
            link: parent, activityState: .needsAttention, hasPR: true, allPRsDone: true,
            hasLiveSession: true, hasWorkingChild: false) == .done)
    }

    @Test("Only children In Progress and on the board count as working")
    func workingParents() {
        var working = Link(id: "a", column: .inProgress)
        working.parentCardId = "p1"
        var waiting = Link(id: "b", column: .waiting)
        waiting.parentCardId = "p2"
        var archived = Link(id: "c", column: .inProgress)
        archived.parentCardId = "p3"
        archived.manuallyArchived = true
        let topLevel = Link(id: "d", column: .inProgress)
        #expect(SubagentHierarchy.parentsWithWorkingChildren(in: [working, waiting, archived, topLevel]) == ["p1"])
    }

    @Test("A card dragged out of Done stays where it was put while its session lives")
    func draggedOutOfDone() {
        var link = Self.merged()
        link.column = .inProgress
        link.manualOverrides.column = true
        #expect(AssignColumn.assign(
            link: link, activityState: .needsAttention, hasPR: true, allPRsDone: true,
            hasLiveSession: true) == .inProgress)
        #expect(AssignColumn.assign(
            link: link, activityState: .ended, hasPR: true, allPRsDone: true,
            hasLiveSession: false) == .done)
    }
}
