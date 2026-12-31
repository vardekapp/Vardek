import Foundation

public struct SensorSnapshot: Codable, Equatable {
    public struct CPU: Codable, Equatable {
        public var loadPercent: Double?
        public var tempC: Double?
        public init(loadPercent: Double?, tempC: Double?) {
            self.loadPercent = loadPercent; self.tempC = tempC
        }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(loadPercent, forKey: .loadPercent)
            try container.encode(tempC, forKey: .tempC)
        }
    }

    // GPU is structurally identical to CPU (load + temp, explicit-null encoding).
    public typealias GPU = CPU

    public struct Memory: Codable, Equatable {
        public var usedBytes: UInt64
        public var totalBytes: UInt64
        public var usedPercent: Double
        public init(usedBytes: UInt64, totalBytes: UInt64, usedPercent: Double) {
            self.usedBytes = usedBytes; self.totalBytes = totalBytes; self.usedPercent = usedPercent
        }
    }

    public struct Network: Codable, Equatable {
        public var interface: String
        public var rxBytesPerSec: Double
        public var txBytesPerSec: Double
        public init(interface: String, rxBytesPerSec: Double, txBytesPerSec: Double) {
            self.interface = interface
            self.rxBytesPerSec = rxBytesPerSec; self.txBytesPerSec = txBytesPerSec
        }
    }

    public var cpu: CPU
    public var gpu: GPU
    public var memory: Memory
    public var network: Network
    /// Raw named readings (Phase 11) — every HID sensor the backend saw,
    /// for the sensor-picker gauge widget. Additive: existing keys unchanged.
    public var readings: [String: Double]

    public init(cpu: CPU, gpu: GPU, memory: Memory, network: Network,
                readings: [String: Double] = [:]) {
        self.cpu = cpu; self.gpu = gpu; self.memory = memory; self.network = network
        self.readings = readings
    }

    enum CodingKeys: String, CodingKey { case cpu, gpu, memory, network, readings }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cpu = try c.decode(CPU.self, forKey: .cpu)
        gpu = try c.decode(GPU.self, forKey: .gpu)
        memory = try c.decode(Memory.self, forKey: .memory)
        network = try c.decode(Network.self, forKey: .network)
        readings = try c.decodeIfPresent([String: Double].self, forKey: .readings) ?? [:]
    }

    public func json() throws -> String {
        String(data: try JSONEncoder().encode(self), encoding: .utf8)!
    }
}

public protocol SensorBackend: Sendable {
    func snapshot() -> SensorSnapshot
}

public struct MockSensorBackend: SensorBackend {
    public init() {}
    public func snapshot() -> SensorSnapshot {
        SensorSnapshot(
            cpu: .init(loadPercent: 23.4, tempC: 54.2),
            gpu: .init(loadPercent: nil, tempC: 48.9),
            memory: .init(usedBytes: 17_179_869_184, totalBytes: 34_359_738_368, usedPercent: 50.0),
            network: .init(interface: "en0", rxBytesPerSec: 125_000, txBytesPerSec: 42_000),
            readings: ["PMU tdie1": 54.2, "PMU tdev1": 48.9]
        )
    }
}
