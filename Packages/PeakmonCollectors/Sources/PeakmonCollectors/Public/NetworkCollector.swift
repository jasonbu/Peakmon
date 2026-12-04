//
//  NetworkCollector.swift
//  PeakmonCollectors
//
//  Samples per-interface byte counters. The default retains the physical
//  external path; an explicitly selected interface can also be a tunnel.
//

import Darwin
import Foundation
import Network
import PeakmonCore

public final class NetworkCollector: ResettableMetricCollector {
    public static let manualInterfaceDefaultsKey = "networkManualInterfaceName"
    public let identifier = "net.host"

    private let state = ThroughputState()
    private let interfaceScope = ExternalInterfaceScope()
    private let manualInterfaceName: @Sendable () -> String?

    public init(manualInterfaceName: @escaping @Sendable () -> String? = { nil }) {
        self.manualInterfaceName = manualInterfaceName
    }

    /// Lists active, non-loopback interfaces, including tunnels, for Settings.
    public static func availableInterfaceNames() -> [String] {
        guard let counters = try? readInterfaces() else { return [] }
        return Set(counters.filter(\.isUp).map(\.name)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    public func collect() async throws -> [MetricSample] {
        let manual = manualInterfaceName().flatMap { $0.isEmpty ? nil : $0 }
        let automaticIndices: Set<Int>
        if manual == nil {
            automaticIndices = await interfaceScope.currentInterfaceIndices()
        } else {
            automaticIndices = []
        }
        let reading = try await state.read(
            manual: manual,
            automaticIndices: automaticIndices,
            snapshot: Self.readInterfaces
        )
        let now = Date.now
        switch reading {
        case .warmingUp:
            return []
        case .unavailable:
            return [
                .unavailable(kind: .netInRate, unit: .bytesPerSecond, timestamp: now),
                .unavailable(kind: .netOutRate, unit: .bytesPerSecond, timestamp: now),
            ]
        case let .rate(rx, tx):
            return [
                MetricSample(kind: .netInRate, unit: .bytesPerSecond, value: rx, timestamp: now),
                MetricSample(kind: .netOutRate, unit: .bytesPerSecond, value: tx, timestamp: now),
            ]
        }
    }

    public func reset() async {
        await state.reset()
    }

    // MARK: - sysctl walk

    private static func readInterfaces() throws -> [NetworkInterfaceCounters] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else {
            throw CollectorError.sysctlFailed(errno)
        }
        guard size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        let rc = buffer.withUnsafeMutableBufferPointer { ptr in
            sysctl(&mib, u_int(mib.count), ptr.baseAddress, &size, nil, 0)
        }
        guard rc == 0 else { throw CollectorError.sysctlFailed(errno) }

        return buffer.withUnsafeBytes { raw in
            var entries: [NetworkInterfaceCounters] = []
            var cursor = 0
            let end = min(size, raw.count)
            // Darwin routing messages share a 4-byte length/version/type prefix.
            while end - cursor >= 4 {
                let length = Int(raw.loadUnaligned(fromByteOffset: cursor, as: UInt16.self))
                guard length >= 4, length <= end - cursor else { break }
                defer { cursor += length }
                guard raw[cursor + 3] == UInt8(RTM_IFINFO2),
                      length >= MemoryLayout<if_msghdr2>.size
                else { continue }
                let info = raw.loadUnaligned(fromByteOffset: cursor, as: if_msghdr2.self)
                let flags = Int32(info.ifm_flags)
                guard (flags & IFF_LOOPBACK) == 0 else { continue }

                let index = Int(info.ifm_index)
                var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                let interface = name.withUnsafeMutableBufferPointer { storage -> String? in
                    guard let address = storage.baseAddress,
                          if_indextoname(UInt32(index), address) != nil
                    else { return nil }
                    return String(validatingCString: address)
                }
                guard let interface else { continue }
                let type = info.ifm_data.ifi_type
                entries.append(NetworkInterfaceCounters(
                    index: index,
                    name: interface,
                    isUp: (flags & IFF_UP) != 0,
                    isPhysical: type == UInt8(IFT_ETHER) || type == UInt8(IFT_CELLULAR),
                    rx: info.ifm_data.ifi_ibytes,
                    tx: info.ifm_data.ifi_obytes
                ))
            }
            return entries
        }
    }
}

/// Resolves the physical interface(s) used by the current external path.
///
/// `NET_RT_IFLIST2` exposes counters for every interface, including bridge,
/// AWDL, LLW, and tunnel devices. `NWPathMonitor` hides a VPN/TUN hop and
/// reports the underlying Wi-Fi/Ethernet/cellular interface instead.
/// This is the legacy physical scope used by the default selection.
private final class ExternalInterfaceScope: @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.crafcat7.Peakmon.network-path")
    private let lock = NSLock()
    private var latestIndices: Set<Int> = []
    private var lastGoodIndices: Set<Int> = []

    init() {
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            self?.record(path: path)
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    /// The first path callback is asynchronous. Wait briefly so the first
    /// collector sample normally starts with the real path scope, while still
    /// retaining a conservative physical-interface fallback for offline
    /// startup and tests.
    func currentInterfaceIndices() async -> Set<Int> {
        for _ in 0..<10 {
            let snapshot = self.snapshot()
            if !snapshot.latest.isEmpty {
                return snapshot.latest
            }
            if !snapshot.lastGood.isEmpty {
                return snapshot.lastGood
            }
            try? await Task.sleep(for: .milliseconds(10))
        }

        let fallback = Self.fallbackInterfaceIndices()
        if !fallback.isEmpty {
            remember(fallback)
        }
        return fallback
    }

    private func remember(_ indices: Set<Int>) {
        lock.lock()
        latestIndices = indices
        lastGoodIndices = indices
        lock.unlock()
    }

    private func record(path: NWPath) {
        let indices = Self.externalInterfaceIndices(from: path)
        lock.lock()
        latestIndices = indices
        if !indices.isEmpty {
            lastGoodIndices = indices
        }
        lock.unlock()
    }

    private func snapshot() -> (latest: Set<Int>, lastGood: Set<Int>) {
        lock.lock()
        defer { lock.unlock() }
        return (latestIndices, lastGoodIndices)
    }

    private static func externalInterfaceIndices(from path: NWPath) -> Set<Int> {
        guard path.status == .satisfied else { return [] }
        return Set(path.availableInterfaces.compactMap { interface in
            guard isExternalInterface(interface),
                  path.usesInterfaceType(interface.type)
            else { return nil }
            return interface.index
        })
    }

    private static func isExternalInterface(_ interface: NWInterface) -> Bool {
        let isExternalType: Bool
        switch interface.type {
        case .wifi, .wiredEthernet, .cellular:
            isExternalType = true
        default:
            isExternalType = false
        }
        return isExternalType && !isVirtualInterfaceName(interface.name)
    }

    private static func fallbackInterfaceIndices() -> Set<Int> {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0 else { return [] }
        defer { freeifaddrs(addresses) }

        var indices: Set<Int> = []
        var cursor = addresses
        while let address = cursor {
            let entry = address.pointee
            guard let rawName = entry.ifa_name else {
                cursor = entry.ifa_next
                continue
            }
            let name = String(cString: rawName)
            let flags = entry.ifa_flags
            let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
            let isUpAndRunning = (flags & requiredFlags) == requiredFlags
            let isPhysicalName = name.hasPrefix("en") || name.hasPrefix("pdp_ip")
            guard isUpAndRunning, isPhysicalName, !isVirtualInterfaceName(name) else {
                cursor = entry.ifa_next
                continue
            }
            let index = if_nametoindex(rawName)
            if index != 0 {
                indices.insert(Int(index))
            }
            cursor = entry.ifa_next
        }
        return indices
    }

    private static func isVirtualInterfaceName(_ name: String) -> Bool {
        ["awdl", "llw", "anpi", "bridge", "utun", "lo"].contains {
            name.hasPrefix($0)
        }
    }
}

private actor ThroughputState {
    private var rates = NetworkInterfaceRates()
    private let clock = ContinuousClock()

    func read(
        manual: String?,
        automaticIndices: Set<Int>,
        snapshot: @Sendable () throws -> [NetworkInterfaceCounters]
    ) throws -> NetworkRateReading {
        let interfaces = try snapshot()
        return rates.observe(
            interfaces,
            at: clock.now,
            manual: manual,
            automaticIndices: automaticIndices
        )
    }

    func reset() {
        rates = NetworkInterfaceRates()
    }
}
