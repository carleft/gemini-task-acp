import Foundation

final class DeleteControlFlowTests {
    func runAll() throws {
        testDeleteRereviewRegression()
    }

    func testDeleteRereviewRegression() {
        let label = "Delete"
        for risk in ["ok", "menuRole", "confirmRole", "titleRace", "groupChanged", "changedItem", "changedConfirm", "moveMenu", "duplicateReadFailure", "lostID", "lostTitle", "orphanMenu"] {
            let scenario = risk
            var presses = 0
            var polls = 0
            var snapCalls = 0
            var registryChecks = 0
            var menuLabel = label
            var confirmLabel = label
            var menuParent = 10
            var changedRole = -1
            var groupChanged = false
            let tree = DeleteTree<Int>(window: 20, role: { $0 == changedRole ? "AXLink" : [0:"AXApplication",20:"AXWindow",99:"AXButton",10:"AXButton",1:"AXMenu",2:"AXMenuItem",3:"AXSheet",4:"AXButton"][$0] ?? "" },
                parent: { [99:20,2:1,1:menuParent,3:20,4:3,10:20][$0] }, windowConsistent: { _ in true },
                identifier: { [10:"sidebar.conversation.A",2:"performAction",4:"action-button-1",99:"sidebar.conversation.B"][$0] ?? "" },
                title: { n in n == 4 ? confirmLabel : n == 2 ? menuLabel : "" }, description: { n in n == 4 && scenario == "lostTitle" ? label : "" },
                identifierRead: {
                    if scenario == "duplicateReadFailure" && $0 == 99 { return .fault }
                    if scenario == "lostID" && $0 == 4 { return .fault }
                    return .ok([10:"sidebar.conversation.A",2:"performAction",4:"action-button-1",99:"sidebar.conversation.B"][$0] ?? "")
                },
                titleRead: {
                    if scenario == "lostTitle" && $0 == 4 { return .fault }
                    return .ok($0 == 4 ? confirmLabel : $0 == 2 ? menuLabel : "")
                },
                descriptionRead: { $0 == 4 && scenario == "lostTitle" ? .ok(label) : .missing },
                children: { node in
                    switch node {
                    case 0: return [20]
                    case 20: return scenario == "duplicateReadFailure" ? [10,99] : [10]
                    case 10: return polls > 0 && presses == 0 ? [1] : []
                    case 1: return [2]
                    case 3: return [4]
                    default: return []
                    }
                },
                sheets: { $0 == 20 && presses > 0 ? [3] : [] },
                enabled: { $0 != 2 || scenario != "orphanMenu" },
                titleMatches: { _ in
                    if snapCalls == 6 && scenario == "titleRace" { groupChanged = true }
                    return true
                })
            let outcome = DeleteControlFlow<Int>.run(snapshot: {
                snapCalls += 1
                if snapCalls > 1 { polls += 1 }
                return tree.snapshot(root: 0, row: 10, uuid: "A", aliases: ["A","B","c_A"],
                    preflight: { true },
                    registry: {
                        registryChecks += 1
                        if groupChanged { return false }
                        if snapCalls == 4 && scenario == "menuRole" { changedRole = 2 }
                        if snapCalls == 6 && scenario == "confirmRole" { changedRole = 4 }
                        if snapCalls == 4 {
                            if scenario == "changedItem" { menuLabel = "Archive" }
                            if scenario == "moveMenu" { menuParent = 30 }
                            if scenario == "groupChanged" { return false }
                        }
                        if snapCalls == 6 && scenario == "changedConfirm" { confirmLabel = "Archive" }
                        return true
                    }, pin: { true })
            }, show: {}, wait: { _, check in for _ in 0..<8 { if check() { break } } }, valid: { true }, begin: { true },
            press: { _ in presses += 1; return true }, cancel: { _ in }, menuTimeout: 1)
            let afterMenu = ["titleRace", "confirmRole", "changedConfirm", "lostID", "lostTitle"].contains(scenario)
            XCTAssertEqual(presses, scenario == "ok" ? 2 : (afterMenu ? 1 : 0), scenario)
            XCTAssertEqual(outcome == .confirmClicked, scenario == "ok", scenario)
            if scenario == "ok" { XCTAssertEqual(registryChecks, 6) }
        }
        XCTAssertFalse(DeleteControlFlow<Int>.clearOrphan(read: { [3] }, owned: { _ in true }, cancel: { _ in }, wait: { $0() }))
        var snapCalls = 0
        var cancels = 0
        let stalled = DeleteControlFlow<Int>.run(snapshot: {
            snapCalls += 1
            return snapCalls == 1 ? .empty : .loadingMenu(1)
        }, show: {}, wait: { _, check in _ = check() }, valid: { true }, begin: { true }, press: { _ in true },
        cancel: { _ in cancels += 1 }, menuTimeout: 0.01)
        XCTAssertEqual(stalled, DeleteMenuAttemptCoordinator.AttemptOutcome.failed("unsafe_menu"))
        XCTAssertEqual(cancels, 1)
    }
}
