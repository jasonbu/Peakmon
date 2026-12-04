import Testing
@testable import PeakmonCollectors

@Suite("Per-interface network rates")
struct NetworkInterfaceRatesTests {
    private func physical(rx: UInt64, tx: UInt64) -> NetworkInterfaceCounters {
        .init(index: 4, name: "en0", isUp: true, isPhysical: true, rx: rx, tx: tx)
    }

    private func tunnel(rx: UInt64, tx: UInt64, index: Int = 8) -> NetworkInterfaceCounters {
        .init(index: index, name: "utun1024", isUp: true, isPhysical: false, rx: rx, tx: tx)
    }

    @Test func physicalDefaultDoesNotCountTunnelAndManualSwitchUsesWarmBaseline() {
        var rates = NetworkInterfaceRates()
        let t = ContinuousClock().now
        let first = rates.observe([physical(rx: 10, tx: 20), tunnel(rx: 1_000, tx: 2_000)],
                                  at: t, manual: nil, automaticIndices: [4, 8])
        #expect(first == .warmingUp)
        let automatic = rates.observe([physical(rx: 18, tx: 26), tunnel(rx: 1_080, tx: 2_060)],
                                      at: t + .seconds(2), manual: nil, automaticIndices: [4, 8])
        #expect(automatic == .rate(rx: 4, tx: 3))
        let manual = rates.observe([physical(rx: 40, tx: 56), tunnel(rx: 1_100, tx: 2_090)],
                                   at: t + .seconds(3), manual: "utun1024", automaticIndices: [4])
        #expect(manual == .rate(rx: 20, tx: 30))
    }

    @Test func missingManualInterfaceDoesNotFallBackAndReappearanceRebaselines() {
        var rates = NetworkInterfaceRates()
        let t = ContinuousClock().now
        let first = rates.observe([tunnel(rx: 100, tx: 100)], at: t, manual: "utun1024", automaticIndices: [4])
        #expect(first == .warmingUp)
        let gone = rates.observe([physical(rx: 125, tx: 200)], at: t + .seconds(1),
                                 manual: "utun1024", automaticIndices: [4])
        #expect(gone == .unavailable)
        let returned = rates.observe([tunnel(rx: 10_000, tx: 1_000, index: 9)], at: t + .seconds(2),
                                     manual: "utun1024", automaticIndices: [4])
        #expect(returned == .unavailable)
        let next = rates.observe([tunnel(rx: 10_010, tx: 1_020, index: 9)], at: t + .seconds(3),
                                 manual: "utun1024", automaticIndices: [4])
        #expect(next == .rate(rx: 10, tx: 20))
    }

    @Test func counterResetRebaselinesWithoutPublishingZeroOrSpike() {
        var rates = NetworkInterfaceRates()
        let t = ContinuousClock().now
        _ = rates.observe([tunnel(rx: 100, tx: 100)], at: t, manual: "utun1024", automaticIndices: [])
        let reset = rates.observe([tunnel(rx: 1, tx: 2)], at: t + .seconds(1),
                                  manual: "utun1024", automaticIndices: [])
        #expect(reset == .unavailable)
        let next = rates.observe([tunnel(rx: 5, tx: 10)], at: t + .seconds(2),
                                 manual: "utun1024", automaticIndices: [])
        #expect(next == .rate(rx: 4, tx: 8))
    }
}
