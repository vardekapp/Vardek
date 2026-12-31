import Foundation
import Darwin

public final class AppleSiliconBackend: SensorBackend, @unchecked Sendable {
    private var previousTicks: [(used: UInt64, total: UInt64)] = []
    private var previousNetwork: (rx: UInt64, tx: UInt64, at: Date)?
    private let lock = NSLock()
    // Cached once: mach_host_self() adds a user ref to the host port on every
    // call, and snapshot() runs it twice a second forever.
    private let host = mach_host_self()

    public init() {}

    public func snapshot() -> SensorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let temps = HIDTemperatures.readAll()
        return SensorSnapshot(
            cpu: .init(loadPercent: cpuLoadPercent(), tempC: HIDTemperatures.cpuTemperature(from: temps)),
            gpu: .init(loadPercent: nil, tempC: HIDTemperatures.gpuTemperature(from: temps)),
            memory: memoryReading(),
            network: networkReading(),
            readings: temps
        )
    }

    // MARK: CPU

    private func cpuLoadPercent() -> Double? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(
            host, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount) == KERN_SUCCESS,
            let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        var current: [(used: UInt64, total: UInt64)] = []
        for cpu in 0..<Int(cpuCount) {
            let base = cpu * Int(CPU_STATE_MAX)
            let user = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            let system = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            let idle = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            current.append((used: user + system + nice, total: user + system + nice + idle))
        }
        defer { previousTicks = current }
        guard previousTicks.count == current.count else { return nil }
        var usedDelta: UInt64 = 0, totalDelta: UInt64 = 0
        for (previous, now) in zip(previousTicks, current) {
            usedDelta &+= now.used &- previous.used
            totalDelta &+= now.total &- previous.total
        }
        guard totalDelta > 0 else { return nil }
        return (Double(usedDelta) / Double(totalDelta) * 100).rounded(toPlaces: 1)
    }

    // MARK: Memory

    private func memoryReading() -> SensorSnapshot.Memory {
        var total: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &total, &size, nil, 0)

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, total > 0 else {
            return .init(usedBytes: 0, totalBytes: max(total, 1), usedPercent: 0)
        }
        // The unit of host_statistics64's page counts, asked of the host rather than read from the
        // mutable `vm_kernel_page_size` global, which Swift 6 will not let concurrent code touch.
        var pageSizeBytes: vm_size_t = 0
        host_page_size(host, &pageSizeBytes)
        let pageSize = UInt64(pageSizeBytes)
        let used = (UInt64(stats.active_count) + UInt64(stats.wire_count)
            + UInt64(stats.compressor_page_count)) * pageSize
        return .init(
            usedBytes: used,
            totalBytes: total,
            usedPercent: (Double(used) / Double(total) * 100).rounded(toPlaces: 1)
        )
    }

    // MARK: Network

    private func networkReading() -> SensorSnapshot.Network {
        var totalRx: UInt64 = 0, totalTx: UInt64 = 0
        var busiest = (name: "none", bytes: UInt64(0))
        var addresses: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&addresses) == 0, let first = addresses {
            defer { freeifaddrs(addresses) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let current = cursor {
                defer { cursor = current.pointee.ifa_next }
                guard let addr = current.pointee.ifa_addr,
                      addr.pointee.sa_family == UInt8(AF_LINK),
                      let dataPointer = current.pointee.ifa_data else { continue }
                guard let name = String(validatingCString: current.pointee.ifa_name),
                      !name.hasPrefix("lo") else { continue }
                let data = dataPointer.assumingMemoryBound(to: if_data.self).pointee
                let rx = UInt64(data.ifi_ibytes), tx = UInt64(data.ifi_obytes)
                totalRx &+= rx
                totalTx &+= tx
                if rx &+ tx > busiest.bytes { busiest = (name, rx &+ tx) }
            }
        }
        let now = Date()
        defer { previousNetwork = (totalRx, totalTx, now) }
        guard let previous = previousNetwork else {
            return .init(interface: busiest.name, rxBytesPerSec: 0, txBytesPerSec: 0)
        }
        let elapsed = max(now.timeIntervalSince(previous.at), 0.001)
        let rxDelta = totalRx >= previous.rx ? totalRx - previous.rx : 0
        let txDelta = totalTx >= previous.tx ? totalTx - previous.tx : 0
        return .init(
            interface: busiest.name,
            rxBytesPerSec: Double(rxDelta) / elapsed,
            txBytesPerSec: Double(txDelta) / elapsed
        )
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}
