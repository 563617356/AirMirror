import Foundation

/// Minimal AirPlay HTTP/RTSP probe server.
///
/// It answers the discovery and negotiation requests with well-formed responses
/// so a mirroring client stays connected long enough for us to observe the
/// handshake. It never decodes or renders the stream - that is the next stage.
final class AirPlayProbeServer {

    private let port: UInt16
    private let onLog: (String) -> Void
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "airmirror.probe.server", qos: .userInitiated)

    init(port: UInt16, onLog: @escaping (String) -> Void) {
        self.port = port
        self.onLog = onLog
    }

    func start() {
        queue.async { [weak self] in self?.startOnQueue() }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.acceptSource?.cancel()
            self.acceptSource = nil
            if self.listenFD >= 0 { close(self.listenFD); self.listenFD = -1 }
        }
    }

    private func startOnQueue() {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { log("socket 失败 errno \(errno)"); return }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("0.0.0.0")
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { log("绑定 \(port) 失败 errno \(errno)"); close(fd); return }
        guard listen(fd, 16) == 0 else { log("listen 失败 errno \(errno)"); close(fd); return }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptOnQueue() }
        source.setCancelHandler { close(fd) }
        acceptSource = source
        source.resume()
        log("监听 \(port) 已就绪")
    }

    private func acceptOnQueue() {
        while true {
            var client = sockaddr_in()
            client.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &client) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(listenFD, sa, &len)
                }
            }
            if cfd < 0 { return }
            var noSigPipe: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let peer = String(cString: inet_ntoa(client.sin_addr))
            log("客户端接入 \(peer)")
            handle(clientFD: cfd, peer: peer)
        }
    }

    private func handle(clientFD: Int32, peer: String) {
        defer { close(clientFD) }
        var received = Data()
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 8192, alignment: 1)
        defer { chunk.deallocate() }

        // Read one request (with body if present), bounded to avoid blocking forever.
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let n = read(clientFD, chunk.baseAddress, chunk.count)
            if n <= 0 { break }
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
        guard !received.isEmpty else { return }

        let requestLine = String(data: received, encoding: .utf8)?.split(separator: "\r\n").first.map(String.init) ?? "(binary)"
        log("收到：\(requestLine)")

        let response = buildResponse(for: received)
        _ = response.withUnsafeBytes { raw in
            send(clientFD, raw.baseAddress, raw.count, 0)
        }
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

        if method == "GET" && path.contains("/info") {
            // Return a binary plist. A qualifier of txtAirPlay asks for the
            // service TXT record; other info requests ask for device metadata.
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
            // Accept the negotiation so the client proceeds; no payload is decoded.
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
