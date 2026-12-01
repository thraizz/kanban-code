import Foundation
import Testing
@testable import KanbanCodeCore

struct SubagentPlacementTests {
    private let osaka = MachineIdentity(id: "machine_osaka", name: "osaka")

    private func placement(
        _ machine: String?,
        parent: Link = Link(name: "parent", projectPath: "/repo"),
        remoteChoice: (runRemotely: Bool, machine: BoxdMachineChoice?) = (true, .existing("beijing"))
    ) throws -> SubagentPlacement {
        try MasterEngine.subagentPlacement(
            machine: machine,
            parent: parent,
            isLocal: { $0 == "mac" },
            peer: { $0 == "osaka" ? osaka : nil },
            remoteChoice: { _ in remoteChoice }
        )
    }

    @Test("Without a machine the child runs where its parent runs")
    func followsParent() throws {
        #expect(try placement(nil) == .master(runRemotely: false, machine: nil))
        #expect(try placement("  ") == .master(runRemotely: false, machine: nil))
        var parent = Link(name: "parent", projectPath: "/repo")
        parent.isRemote = true
        parent.remote = RemoteLink(mode: .boxd, machineName: "beijing")
        #expect(try placement(nil, parent: parent) == .master(runRemotely: true, machine: .existing("beijing")))
    }

    @Test("A named machine goes to its master, over ssh, or to this Mac")
    func namedMachine() throws {
        #expect(try placement("osaka") == .peer(osaka))
        #expect(try placement("beijing") == .master(runRemotely: true, machine: .existing("beijing")))
        #expect(try placement("mac") == .master(runRemotely: false, machine: nil))
    }

    @Test("A machine the project cannot run on is refused, never run here")
    func unusableMachine() {
        #expect(throws: SubagentCommandExecutionError.machineUnavailable("nagoya")) {
            try placement("nagoya", remoteChoice: (false, nil))
        }
    }

    @Test("A goal that opens with a slash command is recognized")
    func slashCommandGoal() {
        #expect(MasterEngine.startsWithSlashCommand("/goal You read the ticket 3703.\nThen you cleaned up."))
        #expect(MasterEngine.startsWithSlashCommand("  /plugin:skill args"))
        #expect(MasterEngine.startsWithSlashCommand("/compact"))
        #expect(!MasterEngine.startsWithSlashCommand("/Users/me/notes.md says what to do"))
        #expect(!MasterEngine.startsWithSlashCommand("Run /goal later"))
    }

    @Test("A spawn request carries its machine and decodes without one")
    func requestMachineRoundTrip() throws {
        let request = SubagentCommandRequest(
            id: "request-machine",
            operation: .spawn,
            createdAt: "2026-12-01T10:00:00.000Z",
            parentCardId: "parent-1",
            prompt: "/goal ship it",
            machine: "osaka"
        )
        let decoded = try JSONDecoder().decode(SubagentCommandRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
        let legacy = #"{"id":"r","operation":"spawn","createdAt":"2026-12-01T10:00:00.000Z","parentCardId":"p","prompt":"x"}"#
        #expect(try JSONDecoder().decode(SubagentCommandRequest.self, from: Data(legacy.utf8)).machine == nil)
    }
}
