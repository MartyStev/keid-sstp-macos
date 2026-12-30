import Darwin
import SSTPCore

/// Read a single interface's 64-bit counters without launching a process.
enum InterfaceStats {
    static func read(_ interface: String) -> TrafficCounters? {
        guard !interface.isEmpty, interface.utf8.count < IFNAMSIZ, !interface.utf8.contains(0),
              let index = Int32(exactly: if_nametoindex(interface)), index > 0 else { return nil }
        var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, index, IFDATA_GENERAL]
        var data = ifmibdata()
        var size = MemoryLayout.size(ofValue: data)
        let count = UInt32(mib.count)
        guard sysctl(&mib, count, &data, &size, nil, 0) == 0,
              size == MemoryLayout.size(ofValue: data) else { return nil }
        return counters(from: data, for: interface)
    }

    static func counters(from data: ifmibdata, for interface: String) -> TrafficCounters? {
        // The interface may have vanished and its index been reused since lookup.
        let matches = withUnsafeBytes(of: data.ifmd_name) { name in
            name.prefix(while: { $0 != 0 }).elementsEqual(interface.utf8)
        }
        guard matches else { return nil }
        return TrafficCounters(
            received: Int64(clamping: data.ifmd_data.ifi_ibytes),
            sent: Int64(clamping: data.ifmd_data.ifi_obytes)
        )
    }
}
