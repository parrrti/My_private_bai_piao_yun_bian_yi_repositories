import Foundation
import Darwin

/// 极简 UDP 客户端：发送 + 后台收 ACK
final class UDPClient {
    private var fd: Int32 = -1
    private var lastHost: String = ""
    private var lastPort: UInt16 = 0
    private var addr = sockaddr_in()
    private let recvQueue = DispatchQueue(label: "screentouch.udp.recv")
    private var started = false

    var onReceive: ((Data) -> Void)?

    private func prepare(host: String, port: UInt16) {
        if fd < 0 {
            fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 0, tv_usec: 300_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        if !started, fd >= 0 {
            started = true
            recvQueue.async { [weak self] in self?.recvLoop() }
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

    private func recvLoop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        let s = fd
        while s >= 0 {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                recv(s, raw.baseAddress, raw.count, 0)
            }
            if n > 0 {
                let data = Data(buf[0..<n])
                onReceive?(data)
            } else if n < 0 {
                let e = errno
                if e == EAGAIN || e == EWOULDBLOCK || e == EINTR { continue }
                usleep(50_000)
            }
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
