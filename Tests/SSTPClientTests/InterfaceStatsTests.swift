import Darwin
import SSTPCore
import Testing
@testable import SSTPClient

@Suite("InterfaceStats")
struct InterfaceStatsTests {
    @Test("read the loopback interface without a VPN or administrator privileges")
    func loopback() throws {
        let counters = try #require(InterfaceStats.read("lo0"))
        #expect(counters.received >= 0 && counters.sent >= 0)
    }

    @Test("invalid or vanished interfaces are never interpreted as an existing interface")
    func invalidName() {
        for name in ["", "lo0\0suffix", String(repeating: "a", count: Int(IFNAMSIZ)), "no-such-nic"] {
            #expect(InterfaceStats.read(name) == nil)
        }
    }

    @Test("preserves 64-bit totals, detects a reused index and clamps conversion overflow")
    func counters() {
        var data = ifmibdata()
        withUnsafeMutableBytes(of: &data.ifmd_name) { $0.copyBytes(from: "ppp9".utf8) }
        data.ifmd_data.ifi_ibytes = 97_177_721_294
        data.ifmd_data.ifi_obytes = 21_193_582_889
        let totals = InterfaceStats.counters(from: data, for: "ppp9")
        #expect(totals == TrafficCounters(received: 97_177_721_294, sent: 21_193_582_889))
        #expect(InterfaceStats.counters(from: data, for: "ppp0") == nil)
        data.ifmd_data.ifi_obytes = .max
        #expect(InterfaceStats.counters(from: data, for: "ppp9")?.sent == .max)
    }
}
