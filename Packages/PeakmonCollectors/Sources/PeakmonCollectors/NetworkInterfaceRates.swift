// Sampling and selection are kept independent of Darwin interface discovery.
struct NetworkInterfaceCounters: Sendable {
    let index: Int
    let name: String
    let isUp: Bool
    let isPhysical: Bool
    let rx: UInt64
    let tx: UInt64
}

enum NetworkRateReading: Equatable, Sendable {
    case warmingUp
    case unavailable
    case rate(rx: Double, tx: Double)
}

struct NetworkInterfaceRates {
    private struct Identity: Hashable {
        let index: Int
        let name: String

        init(_ counters: NetworkInterfaceCounters) {
            index = counters.index
            name = counters.name
        }
    }

    private var previous: [Identity: NetworkInterfaceCounters] = [:]
    private var timestamp: ContinuousClock.Instant?

    mutating func observe(
        _ snapshot: [NetworkInterfaceCounters],
        at now: ContinuousClock.Instant,
        manual: String?,
        automaticIndices: Set<Int>
    ) -> NetworkRateReading {
        let current = snapshot.filter(\.isUp)
        let baseline = previous
        let lastTimestamp = timestamp
        guard lastTimestamp.map({ $0 < now }) ?? true else { return .unavailable }
        previous = Dictionary(current.map { (Identity($0), $0) }, uniquingKeysWith: { _, latest in latest })
        timestamp = now

        let selected: [NetworkInterfaceCounters]
        if let manual {
            selected = current.filter { $0.name == manual }
            // Never silently fall back to the physical path in manual mode.
            guard selected.count == 1 else { return .unavailable }
        } else {
            selected = current.filter { $0.isPhysical && automaticIndices.contains($0.index) }
        }

        guard let lastTimestamp else { return .warmingUp }
        guard !selected.isEmpty else { return .unavailable }
        let duration = lastTimestamp.duration(to: now).components
        let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18

        var rx = 0.0
        var tx = 0.0
        for counters in selected {
            guard let old = baseline[Identity(counters)],
                  counters.rx >= old.rx, counters.tx >= old.tx
            else {
                // This scope does not have a valid rate yet. Other interfaces
                // keep their own baselines, including those not selected.
                return .unavailable
            }
            rx += Double(counters.rx - old.rx)
            tx += Double(counters.tx - old.tx)
        }
        return .rate(rx: rx / seconds, tx: tx / seconds)
    }
}
