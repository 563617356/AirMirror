import Foundation

/// Minimal AirPlay HTTP/RTSP probe server.
///
/// Diagnostic build: listens on both IPv4 and IPv6 and on both AirPlay ports
/// (7000 / 7001), and logs local addresses so a failed client connection can
/// be attributed to the network layer instead of the handshake.
final class AirPlayProbeServer {

    private let ports: [UInt16]
    private let onLog: (String) -> Void
    private var listenFDs: [Int32] = []
    private var acceptSources: [DispatchSourceRead] = []
    private let queue = DispatchQueue(label: "airmirror.probe.server", qos: .userInitiated)

    init(ports: [UInt16], onLog: @escaping (String) -> Void) {
        self.ports = ports
        self.onLog = onLog
    }

    func start() {
        queue.async { [weak self] in self?.startOnQueue() }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.acceptSources.forEach { $0.cancel() }
            self.acceptSources.removeAll()
            self.listenFDs.removeAll()
        }
    }

    private func startOnQueue() {
        log("=== 网络自检 ===")
        for line in Self.localAddresses() { log("本机地址 \(line)") }

        for port in ports {
            guard let fd = openListener(port: port) else { continue }
            listenFDs.append(fd)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptOnQueue(fd: fd) }
            source.setCancelHandler { close(fd) }
            acceptSources.append(source)
            source.resume()
            log("监听就绪 [::]:\(port)（IPv4/IPv6 双栈）")
        }
        if listenFDs.isEmpty { log("警告：没有任何端口监听成功") }
    }

    /// One dual-stack socket per port. IPV6_V6ONLY=0 makes it accept both
    /// native IPv6 and IPv4-mapped connections, which is how modern iOS
    /// devices usually reach a Bonjour service.
    private func openListener(port: UInt16) -> Int32? {
        let fd = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { log("socket(AF_INET6) 失败 errno \(errno)"); return nil }

        var v6only: Int32 = 0
        if setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only,
                      socklen_t(MemoryLayout<Int32>.size)) != 0 {
            log("setsockopt IPV6_V6ONLY 失败 errno \(errno)，退回 IPv4")
            close(fd)
            return openIPv4Listener(port: port)
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(port).bigEndian
        addr.sin6_addr = in6addr_any

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound == 0 else { log("绑定 [::]:\(port) 失败 errno \(errno)"); close(fd); return nil }
        guard listen(fd, 16) == 0 else { log("listen \(port) 失败 errno \(errno)"); close(fd); return nil }
        return fd
    }

    private func openIPv4Listener(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { log("socket(AF_INET) 失败 errno \(errno)"); return nil }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("0.0.0.0")
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { log("绑定 0.0.0.0:\(port) 失败 errno \(errno)"); close(fd); return nil }
        guard listen(fd, 16) == 0 else { log("listen \(port) 失败 errno \(errno)"); close(fd); return nil }
        return fd
    }

    private func acceptOnQueue(fd: Int32) {
        while true {
            var client = sockaddr_in6()
            client.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let cfd = withUnsafeMutablePointer(to: &client) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &len)
                }
            }
            if cfd < 0 { return }
            var noSigPipe: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let peer = Self.describe(client, len: len)
            log("客户端接入 \(peer)（fd \(cfd)）")
            handle(clientFD: cfd, peer: peer)
        }
    }

    private func handle(clientFD: Int32, peer: String) {
        defer { close(clientFD) }
        var received = Data()
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 8192, alignment: 1)
        defer { chunk.deallocate() }

        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let n = read(clientFD, chunk.baseAddress, chunk.count)
            if n <= 0 {
                if n < 0 { log("读取失败 \(peer) errno \(errno)") }
                break
            }
            received.append(Data(bytes: chunk.baseAddress!, count: n))
            if let text = String(data: received, encoding: .utf8),
               text.contains("\r\n\r\n") || text.contains("\n\n") {
                let headerPart = text.components(separatedBy: "\r\n\r\n").first ?? text
                if let lengthLine = headerPart.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("content-length:") }),
                   let expected = Int(lengthLine.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? ""),
                   let separatorRange = text.range(of: "\r\n\r\n") {
                    let bodyStart = text.index(separatorRange.upperBound, offsetBy: 0)
                    let bodyBytes = text[bodyStart...].utf8.count
                    if bodyBytes < expected { continue }
                }
                break
            }
        }
        guard !received.isEmpty else {
            log("连接关闭但无数据 \(peer)")
            return
        }

        let requestLine = String(data: received, encoding: .utf8)?.split(separator: "\r\n").first.map(String.init) ?? "(binary)"
        log("收到：\(requestLine)")
        log("来自：\(peer)，共 \(received.count) 字节")

        let response = buildResponse(for: received)
        let sent = response.withUnsafeBytes { raw in
            send(clientFD, raw.baseAddress, raw.count, 0)
        }
        if sent < 0 { log("发送失败 \(peer) errno \(errno)") }
    }

    private func buildResponse(for request: Data) -> Data {
        let text = String(data: request, encoding: .utf8) ?? ""
        let firstLine = text.split(separator: "\r\n").first.map(String.init) ?? ""
        let isRTSP = firstLine.hasPrefix("RTSP/")
        let version = isRTSP ? "RTSP/1.0" : "HTTP/1.1"
        let method = firstLine.split(separator: " ").first.map(String.init) ?? ""
        let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let cseq = headerValue("CSeq", in: text) ?? "1"

        var status = "200 OK"
        var contentType: String?
        var body = Data()
        var extraHeaders: [(String, String)] = []

        if method == "GET" && (path == "/" || path.isEmpty) {
            // Human-readable reachability page for the browser self-test.
            let html = """
            <html><head><meta name="viewport" content="width=device-width"></head>
            <body style="font:16px -apple-system;padding:24px">
            <h2>AirMirror 探测服务可达 ✓</h2>
            <p>网络层正常，iPhone 能连到这台设备的 7000 端口。</p>
            <p>如果这个页面能打开，但屏幕镜像连不上，问题在 AirPlay 握手协议层。</p>
            </body></html>
            """
            body = Data(html.utf8)
            contentType = "text/html; charset=utf-8"
        } else if method == "GET" && path.contains("/info") {
            let wantsTxt = text.contains("txtAirPlay") || text.contains("application/x-apple-binary-plist")
            if wantsTxt {
                let txt = airPlayTXTDictionary()
                let plist = ["txtAirPlay": txt]
                body = (try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)) ?? Data()
                contentType = "application/x-apple-binary-plist"
            } else {
                let pk = Data(hex: AirPlayAdvertiser.publicKeyHex) ?? Data()
                let info: [String: Any] = [
                    "deviceID": "AA:BB:CC:DD:EE:FF",
                    "macAddress": "AA:BB:CC:DD:EE:FF",
                    "pk": pk,
                    "features": Int64(0x5A7FFEE6),
                    "name": "iPad AirMirror",
                    "pi": "2e388006-13ba-4041-9a67-25dd4a43d536",
                    "vv": 2,
                    "statusFlags": 68,
                    "keepAliveLowPower": true,
                    "sourceVersion": "220.68",
                    "keepAliveSendStatsAsBody": true,
                    "model": "AppleTV3,2"
                ]
                body = (try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)) ?? Data()
                contentType = "application/x-apple-binary-plist"
            }
        } else if method == "OPTIONS" {
            extraHeaders.append(("Public", "SETUP, RECORD, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER"))
        } else if method == "GET" && path.contains("server-info") {
            let info: [String: Any] = ["deviceid": "AA:BB:CC:DD:EE:FF", "features": Int64(0x5A7FFEE6), "model": "AppleTV3,2", "protovers": "1.0", "srcvers": "220.68"]
            body = (try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)) ?? Data()
            contentType = "application/x-apple-binary-plist"
        } else if path.contains("/pair-setup") || path.contains("/pair-verify") ||
                  path.contains("/fp-setup") || method == "SETUP" || method == "ANNOUNCE" ||
                  method == "RECORD" || method == "FLUSH" || method == "TEARDOWN" ||
                  method == "POST" || method == "GET_PARAMETER" || method == "SET_PARAMETER" {
            if isRTSP { extraHeaders.append(("Public", "SETUP, RECORD, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER")) }
        } else if method == "GET" {
            status = "404 Not Found"
        }

        var header = "\(version) \(status)\r\n"
        if isRTSP { header += "CSeq: \(cseq)\r\n" }
        if let contentType { header += "Content-Type: \(contentType)\r\n" }
        for (key, value) in extraHeaders { header += "\(key): \(value)\r\n" }
        header += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    private func airPlayTXTDictionary() -> [String: Data] {
        let fields: [(String, String)] = [
            ("deviceid", "AA:BB:CC:DD:EE:FF"),
            ("features", "0x5A7FFEE6"),
            ("pw", "false"),
            ("flags", "0x4"),
            ("model", "AppleTV3,2"),
            ("pk", AirPlayAdvertiser.publicKeyHex),
            ("pi", "2e388006-13ba-4041-9a67-25dd4a43d536"),
            ("srcvers", "220.68"),
            ("vv", "2")
        ]
        return Dictionary(uniqueKeysWithValues: fields.map { ($0.0, Data($0.1.utf8)) })
    }

    private func headerValue(_ name: String, in text: String) -> String? {
        for line in text.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].caseInsensitiveCompare(Substring(name)) == .orderedSame {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: - Diagnostics

    private static func describe(_ addr: sockaddr_in6, len: socklen_t) -> String {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let port = UInt16(bigEndian: addr.sin6_port)
        if addr.sin6_family == sa_family_t(AF_INET6) {
            let host = withUnsafePointer(to: addr.sin6_addr) { p in
                inet_ntop(AF_INET6, p, &buf, socklen_t(INET6_ADDRSTRLEN)).map { String(cString: $0) }
            }
            if let host { return "[\(host)]:\(port)" }
        }
        return "未知地址族 \(addr.sin6_family):\(port)"
    }

    static func primaryIPv4() -> String? {
        localAddresses().compactMap { line -> String? in
            guard line.contains("IPv4") else { return nil }
            return line.split(separator: " ").last.map(String.init)
        }.first { !$0.hasPrefix("127.") }
    }

    static func localAddresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let head = ifaddr else { return [] }
        defer { freeifaddrs(head) }

        var result: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let sa = current.pointee.ifa_addr else { continue }
            let name = String(cString: current.pointee.ifa_name)
            if sa.pointee.sa_family == sa_family_t(AF_INET) {
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    result.append("\(name) IPv4 \(String(cString: buf))")
                }
            } else if sa.pointee.sa_family == sa_family_t(AF_INET6) {
                var sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    result.append("\(name) IPv6 \(String(cString: buf))")
                }
            }
        }
        return result
    }

    private func log(_ message: String) { onLog(message) }
}

extension Data {
    init?(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard next <= hex.endIndex, let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
