import Darwin
import Foundation

/// This device's IPv4 address on its Wi-Fi or Ethernet: where another device of the home network (an Apple TV through AirPlay) reaches it.
enum LocalNetworkAddress {
    /// The address of the first such interface that is up (`en0` first: Wi-Fi on an iPhone or iPad, the built-in port of a Mac); `nil`
    /// without one.
    static func current() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = host.withUnsafeBufferPointer { buffer in buffer.baseAddress.map { String(cString: $0) } ?? "" }
            if !text.isEmpty { found.append((name, text)) }
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.first?.address
    }
}
