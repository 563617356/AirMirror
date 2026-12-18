import Foundation

/// Minimal AirPlay HTTP/RTSP probe server.
///
/// Diagnostic build: listens on both IPv4 and IPv6 and on both AirPlay ports
/// (7000 / 7001), logs local addresses, and now answers the legacy pairing
/// handshake (pair-setup / pair-verify) so a mirroring client can get past
/// authentication. It still never decodes or renders the stream.
final class AirPlayProbeServer {

    private let ports: [UInt16]
    private let onLog: (String) -> Void
    private var listenFDs: [Int32] = []
    private var acceptSources: [DispatchSourceRead] = []
    private let queue = DispatchQueue(label: "airmirror.probe.server", qos: .userInitiated)

    /// One pairing session for the (single) probe client; survives across the
    /// multiple pair-setup / pair-verify requests iOS sends, which may arrive
    /// on different TCP connections.
    private var pairingSession = AirPlayPairing.shared.newSession()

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
            self.pairingSession = AirPlayPairing.shared.newSession()
        }
    }

    private func startOnQueue() {
        log("=== 网络自检 ===")
        for line in Self.localAddresses() { log("本机地址 \(line)") }
        log("本机 Ed25519 公钥 pk=\(AirPlayPairing.shared.publicKeyHex)")

        // Separate IPv4 and IPv6 sockets. iOS frequently refuses to map
        // IPv4 onto an AF_INET6 socket even when IPV6_V6ONLY=0 is set,
        // which silently breaks 192.168.x.x connections. Listen on both
        // families explicitly instead.
        for port in ports {
            for fd in openListeners(port: port) {
                listenFDs.append(fd)
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.acceptOnQueue(fd: fd) }
                source.setCancelHandler { close(fd) }
                acceptSources.append(source)
                source.resume()
            }
        }
        log("监听就绪：端口 \(ports.map(String.init).joined(separator: ", "))（IPv4/IPv6 分族独立监听，成败见上）")
    }

    /// Returns one socket per address family that successfully bound+listened.
    private func openListeners(port: UInt16) -> [Int32] {
        var result: [Int32] = []
        var reuse: Int32 = 1

        // ---- IPv4: 0.0.0.0:port ----
        let fd4 = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        if fd4 >= 0 {
            setsockopt(fd4, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd4, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port).bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let ok = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd4, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 && listen(fd4, 16) == 0
                }
            }
            if ok {
                result.append(fd4)
                log("✓ IPv4 监听 0.0.0.0:\(port) 成功")
            } else {
                log("✗ IPv4 监听 0.0.0.0:\(port) 失败 errno \(errno)")
                close(fd4)
            }
        } else {
            log("✗ socket(AF_INET) 失败 errno \(errno)")
        }

        // ---- IPv6: [::]:port, IPv6-only (v4 handled above) ----
        let fd6 = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        if fd6 >= 0 {
            var v6only: Int32 = 1
            setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd6, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd6, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(port).bigEndian
            addr.sin6_addr = in6addr_any
            let ok = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd6, sa, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 && listen(fd6, 16) == 0
                }
            }
            if ok {
                result.append(fd6)
                log("✓ IPv6 监听 [::]:\(port) 成功")
            } else {
                log("✗ IPv6 监听 [::]:\(port) 失败 errno \(errno)")
                close(fd6)
            }
        } else {
            log("✗ socket(AF_INET6) 失败 errno \(errno)")
        }
        return result
    }

    private func acceptOnQueue(fd: Int32) {
        while true {
            // sockaddr_storage covers both families since each listener is bound
            // to exactly one family.
            var client = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let cfd = withUnsafeMutablePointer(to: &client) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &len)
                }
            }
            if cfd < 0 { return }
            var noSigPipe: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let peer = Self.describeStorage(client)
            log("客户端接入 \(peer)（fd \(cfd)）")
            handle(clientFD: cfd, peer: peer)
        }
    }

    // MARK: - Request parsing

    private struct Request {
        var method = ""
        var path = ""
        var version = ""
        var cseq = "1"
        var contentType = ""
        var headerText = ""
        var body = Data()
        var isRTSP: Bool { version.hasPrefix("RTSP/") }
    }

    /// Read one full request (headers + Content-Length body) from the socket,
    /// using Data-level parsing so binary bodies survive intact.
    private func readRequest(_ fd: Int32, peer: String) -> Request? {
        var received = Data()
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 8192, alignment: 1)
        defer { chunk.deallocate() }
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        let deadline = Date().addingTimeInterval(10)

        var headerEnd: Int?
        var expectedBody = 0
        while Date() < deadline {
            let n = read(fd, chunk.baseAddress, chunk.count)
            if n <= 0 {
                if n < 0 { log("读取失败 \(peer) errno \(errno)") }
                break
            }
            received.append(Data(bytes: chunk.baseAddress!, count: n))
            if headerEnd == nil, let range = received.firstRange(of: separator) {
                headerEnd = range.upperBound
                let headerData = received.subdata(in: 0..<range.lowerBound)
                let text = String(data: headerData, encoding: .utf8) ?? ""
                for line in text.split(separator: "\r\n") {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2,
                       parts[0].caseInsensitiveCompare("Content-Length") == .orderedSame {
                        expectedBody = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
            }
            if let end = headerEnd, received.count - end >= expectedBody { break }
        }
        guard let end = headerEnd, !received.isEmpty else {
            log("连接关闭但无完整请求 \(peer)")
            return nil
        }

        let headerData = received.subdata(in: 0..<end)
        let text = String(data: headerData, encoding: .utf8) ?? ""
        var req = Request()
        req.headerText = text
        let lines = text.split(separator: "\r\n")
        if let first = lines.first {
            let comps = first.split(separator: " ")
            if comps.count >= 3 {
                req.method = String(comps[0])
                req.path = String(comps[1])
                req.version = String(comps[2])
            }
        }
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count != 2 { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if name == "cseq" { req.cseq = value }
            if name == "content-type" { req.contentType = value }
        }
        let bodyCount = min(expectedBody, received.count - end)
        req.body = received.subdata(in: end..<(end + bodyCount))
        return req
    }

    private func handle(clientFD: Int32, peer: String) {
        defer { close(clientFD) }
        guard let req = readRequest(clientFD, peer: peer) else { return }
        log("收到：\(req.method) \(req.path) \(req.version)（body \(req.body.count) 字节）")

        let response = buildResponse(for: req, peer: peer)
        let sent = response.withUnsafeBytes { raw in
            send(clientFD, raw.baseAddress, raw.count, 0)
        }
        if sent < 0 { log("发送失败 \(peer) errno \(errno)") }
    }

    // MARK: - Response building

    private func buildResponse(for req: Request, peer: String) -> Data {
        let version = req.isRTSP ? "RTSP/1.0" : "HTTP/1.1"
        var status = "200 OK"
        var contentType: String?
        var body = Data()
        var extraHeaders: [(String, String)] = []

        if req.method == "GET" && (req.path == "/" || req.path.isEmpty) {
            let html = """
            <html><head><meta name="viewport" content="width=device-width"></head>
            <body style="font:16px -apple-system;padding:24px">
            <h2>AirMirror 探测服务可达 ✓</h2>
            <p>网络层正常，iPhone 能连到这台设备的端口。</p>
            <p>如果这个页面能打开，但屏幕镜像连不上，问题在 AirPlay 握手协议层。</p>
            </body></html>
            """
            body = Data(html.utf8)
            contentType = "text/html; charset=utf-8"
        } else if req.path.contains("/pair-setup") {
            // Legacy pair-setup: reply with our raw 32-byte Ed25519 public key.
            pairingSession = AirPlayPairing.shared.newSession()
            body = AirPlayPairing.shared.publicKeyData
            contentType = "application/octet-stream"
            log("pair-setup：返回 Ed25519 公钥 \(body.count) 字节")
        } else if req.path.contains("/pair-verify") {
            do {
                if let first = req.body.first, first == 1 {
                    body = try pairingSession.beginVerify(req.body)
                    contentType = "application/octet-stream"
                    log("pair-verify step1：返回 X25519 公钥 + 签名 \(body.count) 字节")
                } else {
                    try pairingSession.finishVerify(req.body)
                    log("pair-verify step2：客户端签名校验通过 ✓")
                }
            } catch {
                status = "470 Pairing Failed"
                log("pair-verify 失败：\(error.localizedDescription)")
            }
        } else if req.method == "GET" && req.path.contains("/info") {
            let wantsTxt = req.headerText.contains("txtAirPlay") ||
                           req.contentType.contains("apple-binary-plist")
            if wantsTxt {
                let plist = ["txtAirPlay": airPlayTXTDictionary()]
                body = (try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)) ?? Data()
                contentType = "application/x-apple-binary-plist"
            } else {
                let pk = AirPlayPairing.shared.publicKeyData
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
        } else if req.method == "OPTIONS" {
            extraHeaders.append(("Public", "SETUP, RECORD, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER"))
        } else if req.method == "GET" && req.path.contains("server-info") {
            let info: [String: Any] = ["deviceid": "AA:BB:CC:DD:EE:FF", "features": Int64(0x5A7FFEE6), "model": "AppleTV3,2", "protovers": "1.0", "srcvers": "220.68"]
            body = (try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)) ?? Data()
            contentType = "application/x-apple-binary-plist"
        } else if req.path.contains("/fp-setup") ||
                  req.method == "SETUP" || req.method == "ANNOUNCE" ||
                  req.method == "RECORD" || req.method == "FLUSH" || req.method == "TEARDOWN" ||
                  req.method == "SET_PARAMETER" || req.method == "GET_PARAMETER" {
            log("收到握手后请求 \(req.method) \(req.path)（此版不解码流）")
            if req.isRTSP {
                extraHeaders.append(("Public", "SETUP, RECORD, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER"))
            }
        } else if req.method == "GET" {
            status = "404 Not Found"
        }

        var header = "\(version) \(status)\r\n"
        if req.isRTSP { header += "CSeq: \(req.cseq)\r\n" }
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
            ("pk", AirPlayPairing.shared.publicKeyHex),
            ("pi", "2e388006-13ba-4041-9a67-25dd4a43d536"),
            ("srcvers", "220.68"),
            ("vv", "2")
        ]
        return Dictionary(uniqueKeysWithValues: fields.map { ($0.0, Data($0.1.utf8)) })
    }

    // MARK: - Diagnostics

    private static func describeStorage(_ storage: sockaddr_storage) -> String {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        switch Int32(storage.ss_family) {
        case AF_INET:
            var sin = withUnsafePointer(to: storage) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee } }
            let port = UInt16(bigEndian: sin.sin_port)
            let host = withUnsafePointer(to: &sin.sin_addr) { p in
                inet_ntop(AF_INET, p, &buf, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) }
            }
            return "\(host ?? "?") :\(port) [IPv4]"
        case AF_INET6:
            var sin6 = withUnsafePointer(to: storage) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee } }
            let port = UInt16(bigEndian: sin6.sin6_port)
            let host = withUnsafePointer(to: &sin6.sin6_addr) { p in
                inet_ntop(AF_INET6, p, &buf, socklen_t(INET6_ADDRSTRLEN)).map { String(cString: $0) }
            }
            return "[\(host ?? "?")]:\(port) [IPv6]"
        default:
            return "未知地址族 \(storage.ss_family)"
        }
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
