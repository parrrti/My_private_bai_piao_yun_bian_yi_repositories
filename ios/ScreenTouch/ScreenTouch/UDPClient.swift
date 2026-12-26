import Foundation
import Darwin

/// 极简 UDP 发送器
final class UDPClient {
    private var fd: Int32 = -1
    private var lastHost: String = ""
    private var lastPort: UInt16 = 0
    private var addr = sockaddr_in()

    private func prepare(host: String, port: UInt16) {
        if fd < 0 {
            fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        if host != lastHost || port != lastPort {
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            inet_pton(AF_INET, host, &a.sin_addr)
            addr = a
            lastHost = host
            lastPort = port
        }
    }

    func send(_ data: Data, host: String, port: UInt16) {
        prepare(host: host, port: port)
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let p = raw.baseAddress else { return }
            var a = addr
            withUnsafePointer(to: &a) { ap -> Void in
                ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sap in
                    _ = sendto(fd, p, data.count, 0, sap, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    deinit {
        if fd >= 0 { close(fd) }
    }
}
