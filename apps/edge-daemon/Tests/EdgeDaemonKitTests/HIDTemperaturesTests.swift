import Testing
@testable import EdgeDaemonKit

struct HIDTemperaturesTests {
    @Test func readAllNeverCrashesAndValuesArePlausible() {
        for (_, value) in HIDTemperatures.readAll() {
            #expect(value > -40 && value < 130)
        }
    }

    // `arch(arm64)` alone does not mean the host exposes HID temperature
    // sensors: a CI VM reports arm64 and publishes none, which made this fail
    // for a property of the host rather than of the code. Gate on a sensor
    // actually being present, so a real Mac still catches cpuTemperature()
    // regressing to nil.
    @Test(.enabled(if: !HIDTemperatures.readAll().isEmpty))
    func cpuTemperatureIsPlausibleOnAppleSilicon() throws {
        #if arch(arm64)
        let temperature = try #require(HIDTemperatures.cpuTemperature())
        #expect(temperature > 10 && temperature < 120)
        #else
        #expect(HIDTemperatures.cpuTemperature() == nil)
        #endif
    }
}
