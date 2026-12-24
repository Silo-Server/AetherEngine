import Testing
@testable import AetherEngine

@Suite("Starting while the display switches")
struct StartDuringDisplaySwitchTests {
    private typealias Controller = DisplayCriteriaController

    @Test("A stuck in-progress flag no longer holds a start once the panel runs at the requested rate")
    func arrivedPanelEndsTheFlagWatch() {
        #expect(Controller.endedSwitchFlagWatch(
            elapsedMs: 0, newStart: false, switchInProgress: true, panelAtRequestedRate: true) == .panelArrived)
        #expect(Controller.endedSwitchFlagWatch(elapsedMs: 0, newStart: false, switchInProgress: true) == nil)
        #expect(Controller.endedSwitchFlagWatch(
            elapsedMs: Controller.endedSwitchFlagGraceMs, newStart: false, switchInProgress: true) == .graceSpent)
    }

    @Test("A second switch that starts is still waited out, whatever the panel reads")
    func followOnSwitchWins() {
        #expect(Controller.endedSwitchFlagWatch(
            elapsedMs: 0, newStart: true, switchInProgress: true, panelAtRequestedRate: true) == .followOnStart)
    }

    @Test("Only the requested rate or a multiple of it counts as arrived")
    func requestedRate() {
        #expect(Controller.PanelRateRelation.exact(panelRate: 23.976).reachesRequestedRate)
        #expect(Controller.PanelRateRelation.multiple(panelRate: 50, factor: 2).reachesRequestedRate)
        #expect(!Controller.PanelRateRelation.different(panelRate: 59.94).reachesRequestedRate)
        #expect(!Controller.PanelRateRelation.unmeasured.reachesRequestedRate)
    }

    @Test("The panel has arrived once its refresh rate moved to the requested one and stayed there")
    func panelArrival() {
        let old = Controller.PanelRateRelation.different(panelRate: 59.94), new = Controller.PanelRateRelation.exact(panelRate: 23.976)
        let hold = Controller.PanelArrival.holdMs
        func arrives(_ samples: [(Controller.PanelRateRelation, Int)]) -> Bool {
            var arrival = Controller.PanelArrival()
            return samples.map { arrival.observe($0.0, atMs: $0.1) }.last ?? false
        }
        #expect(!arrives([(old, 0), (new, 440), (.unmeasured, 460), (new, 440 + hold - 1)]))
        #expect(arrives([(old, 0), (new, 440), (.unmeasured, 460), (new, 440 + hold)]))
        #expect(!arrives([(old, 0), (new, 100), (old, 140), (new, 100 + hold)]))
        // Already at the requested rate, so the rate cannot tell when the output changed to HDR.
        #expect(!arrives([(new, 0), (new, 2000)]))
    }

    @Test("An unproven HDR start stops waiting for the switch to end once the panel has arrived")
    func arrivedPanelReleasesTheMaster() {
        #expect(AetherEngine.unprovenMasterAwaitsSwitchEnd(
            servesHDR: true, routesAsHDR: true, panelPresentsHDR: false, switchRunning: true, panelArrived: false))
        #expect(!AetherEngine.unprovenMasterAwaitsSwitchEnd(
            servesHDR: true, routesAsHDR: true, panelPresentsHDR: false, switchRunning: true, panelArrived: true))
    }

    @Test("A master refused during the switch is offered once more, and only then")
    func reoffer() {
        func reoffers(
            code: Int = -11868, hdr: Bool = true, loading: Bool = true, switching: Bool = true, _ state: MasterReoffer = .unused
        ) -> Bool {
            MasterFallbackDecision.reoffersMasterAfterSwitch(
                code: code, servedMasterIsHDR: hdr, loadInFlight: loading, switchRunning: switching, reoffer: state)
        }
        #expect(reoffers())
        #expect(reoffers(code: -11848))
        #expect(!reoffers(code: -1002))
        #expect(!reoffers(hdr: false))
        #expect(!reoffers(loading: false))
        #expect(!reoffers(switching: false))
        #expect(!reoffers(.due))
        #expect(!reoffers(.spent))
    }

    @Test("A refusal while the play gate waits still belongs to the running switch")
    func spentRecordCountsDuringItsGate() {
        func current(_ record: Int, spent: Int, gate: Int?) -> Bool {
            Controller.recordIsCurrentEvidence(recordGeneration: record, lastSpentGeneration: spent, gateGeneration: gate)
        }
        #expect(current(4, spent: 4, gate: 4))
        #expect(!current(4, spent: 4, gate: nil))
        #expect(!current(5, spent: 5, gate: 4))
        #expect(current(5, spent: 4, gate: nil))
    }

    @Test("A fast source jumps to a skip's target instead of reading up to it")
    func restartCost() {
        let fast = VideoSegmentProvider.expectedRestartCost(firstDataSeconds: 0.1, rate: 3.5)
        #expect(fast < 0.6)
        #expect(VideoSegmentProvider.marchRateRestarts(distance: 3, rate: 3.5, secondsSinceLastStore: 0, budgetSeconds: fast).restart)
        #expect(!VideoSegmentProvider.marchRateRestarts(distance: 1, rate: 3.5, secondsSinceLastStore: 0, budgetSeconds: fast).restart)
        #expect(VideoSegmentProvider.expectedRestartCost(firstDataSeconds: nil, rate: 3.5) == 3)
        #expect(VideoSegmentProvider.expectedRestartCost(firstDataSeconds: 2, rate: 0.5) == 3)
    }
}
