import Foundation

/// Broadcasts an AirPlay receiver on the local network so an iPhone can
/// discover this iPad in its Screen Mirroring list.
///
/// This is a discovery/handshake probe only: it intentionally has no video
/// decoder. The goal of this build is to confirm that the iPad shows up and
/// that a mirroring client connects and completes the initial negotiation.
final class AirPlayAdvertiser: NSObject, NetServiceDelegate {

    static let airPlayPort: Int = 7000
    static let raopPort: Int = 7001

    /// Fixed Ed25519-style 32-byte public key encoded as 64 hex characters.
    /// A production receiver generates this once per install and persists it;
    /// a stable value is fine for a discovery probe because pairing is not completed.
    static let publicKeyHex = "3B6F5A1C9D2E4807B5A6C3D1E0F98274A1C3B5D7E9F20486D0B1E3A5C7F9021D"

    private let name: String
    private var airPlayService: NetService?
    private var raopService: NetService?
    private let onLog: (String) -> Void

    init(name: String, onLog: @escaping (String) -> Void) {
        self.name = name
        self.onLog = onLog
        super.init()
    }

    func start() {
        stop()
        let airPlayTXT = airPlayTXTRecord()
        let raopTXT = raopTXTRecord()

        let airPlay = NetService(domain: "local.", type: "_airplay._tcp.", name: name, port: Int32(Self.airPlayPort))
        airPlay.delegate = self
        airPlay.setTXTRecord(airPlayTXT)
        self.airPlayService = airPlay
        airPlay.publish()

        let raop = NetService(domain: "local.", type: "_raop._tcp.", name: name, port: Int32(Self.raopPort))
        raop.delegate = self
        raop.setTXTRecord(raopTXT)
        self.raopService = raop
        raop.publish()

        onLog("广播已发出：_airplay._tcp 与 _raop._tcp，名称「\(name)」")
    }

    func stop() {
        airPlayService?.delegate = nil
        airPlayService?.stop()
        airPlayService = nil
        raopService?.delegate = nil
        raopService?.stop()
        raopService = nil
    }

    // MARK: - TXT records

    /// Mirrors UxPlay's lib/dns_sd/dns_sd.c airplay_record.
    /// features 0x5A7FFEE6 keeps legacy pairing ON (matches UxPlay default),
    /// model AppleTV3,2 makes iOS treat us as a known receiver class.
    private func airPlayTXTRecord() -> Data {
        let fields: [(String, String)] = [
            ("deviceid", "AA:BB:CC:DD:EE:FF"),
            ("features", "0x5A7FFEE6"),
            ("pw", "false"),
            ("flags", "0x4"),
            ("model", "AppleTV3,2"),
            ("pk", Self.publicKeyHex),
            ("pi", "2e388006-13ba-4041-9a67-25dd4a43d536"),
            ("srcvers", "220.68"),
            ("vv", "2")
        ]
        return NetService.data(fromTXTRecord: Dictionary(uniqueKeysWithValues: fields.map { ($0.0, Data($0.1.utf8)) }))
    }

    /// Mirrors UxPlay's raop_record - needed for audio-only discovery.
    private func raopTXTRecord() -> Data {
        let fields: [(String, String)] = [
            ("ch", "2"),
            ("cn", "0,1,2,3"),
            ("da", "true"),
            ("et", "0,3,5"),
            ("vv", "2"),
            ("ft", "0x5A7FFEE6"),
            ("am", "AppleTV3,2"),
            ("md", "0,1,2"),
            ("rhd", "5.6.0.0"),
            ("sf", "0x4"),
            ("sr", "44100"),
            ("ss", "16"),
            ("sv", "false"),
            ("tp", "UDP"),
            ("txtvers", "1"),
            ("vn", "65537"),
            ("vs", "220.68"),
            ("pw", "false"),
            ("pk", Self.publicKeyHex)
        ]
        return NetService.data(fromTXTRecord: Dictionary(uniqueKeysWithValues: fields.map { ($0.0, Data($0.1.utf8)) }))
    }

    // MARK: - NetServiceDelegate

    func netServiceDidPublish(_ sender: NetService) {
        onLog("已上线：\(sender.type) 端口 \(sender.port)")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        onLog("广播失败 \(sender.type)：\(errorDict)")
    }

    func netServiceDidResolveAddress(_ sender: NetService) {}
}
