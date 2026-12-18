import Foundation
import CryptoKit

/// Legacy AirPlay pairing (the "pair-setup" / "pair-verify" flow used by screen
/// mirroring). Mirrors UxPlay's lib/pairing.c:
///
///   pair-setup  -> return our 32-byte Ed25519 public key, content-type octet-stream
///   pair-verify step 1 (byte 0x01): [1][32B client X25519 pk][32B client Ed25519 pk]
///                    -> reply [32B our X25519 pk][64B AES-CTR-encrypted signature]
///   pair-verify step 2 (byte 0x00): [0][64B encrypted signature]
///                    -> verify; empty 200 on success
///
/// The Ed25519 identity is generated once and persisted so the advertised `pk`
/// always matches the key used to sign. A fake/mismatched `pk` makes iOS reject
/// the connection before any handshake data arrives.
final class AirPlayPairing {

    enum PairingError: Error, LocalizedError {
        case malformed(String)
        case crypto(String)
        var errorDescription: String? {
            switch self {
            case .malformed(let s): return "配对请求格式错误：\(s)"
            case .crypto(let s): return "配对加密失败：\(s)"
            }
        }
    }

    static let shared = AirPlayPairing()

    private let edPrivate: Curve25519.Signing.PrivateKey
    /// 32-byte Ed25519 public key raw bytes (advertised as hex in TXT pk).
    let publicKeyData: Data
    let publicKeyHex: String

    private let seedKey = "airmirror.ed25519.seed.v1"

    private init() {
        let defaults = UserDefaults.standard
        let key: Curve25519.Signing.PrivateKey
        if let seed = defaults.data(forKey: seedKey),
           let restored = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) {
            key = restored
        } else {
            key = Curve25519.Signing.PrivateKey()
            defaults.set(key.rawRepresentation, forKey: seedKey)
        }
        self.edPrivate = key
        let pub = key.publicKey.rawRepresentation
        self.publicKeyData = pub
        self.publicKeyHex = pub.map { String(format: "%02X", $0) }.joined()
    }

    func newSession() -> Session { Session(edPrivate: edPrivate) }

    // MARK: - Session

    final class Session {
        private let edPrivate: Curve25519.Signing.PrivateKey
        private var xPrivate: Curve25519.KeyAgreement.PrivateKey?
        private var theirXRaw = Data()
        private var theirEdPub: Curve25519.Signing.PublicKey?
        private var sharedSecret = Data()

        private(set) var isVerified = false

        init(edPrivate: Curve25519.Signing.PrivateKey) {
            self.edPrivate = edPrivate
        }

        /// pair-verify step 1. Returns 96 bytes: our X25519 pk (32) + encrypted signature (64).
        func beginVerify(_ body: Data) throws -> Data {
            guard body.count >= 1, body[0] == 1 else {
                throw PairingError.malformed("pair-verify step1 首字节 \(body.first ?? 0) ≠ 1")
            }
            guard body.count == 4 + 32 + 32 else {
                throw PairingError.malformed("pair-verify step1 长度 \(body.count) ≠ 68")
            }
            let clientXRaw = body.subdata(in: 4..<36)
            let clientEdRaw = body.subdata(in: 36..<68)

            let clientX: Curve25519.KeyAgreement.PublicKey
            do {
                clientX = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientXRaw)
                theirEdPub = try Curve25519.Signing.PublicKey(rawRepresentation: clientEdRaw)
            } catch {
                throw PairingError.crypto("无法解析客户端公钥：\(error)")
            }

            let ours = Curve25519.KeyAgreement.PrivateKey()
            xPrivate = ours
            do {
                let shared = try ours.sharedSecretFromKeyAgreement(with: clientX)
                sharedSecret = shared.withUnsafeBytes { Data($0) }
            } catch {
                throw PairingError.crypto("X25519 密钥协商失败：\(error)")
            }
            theirXRaw = clientXRaw
            let ourXRaw = ours.publicKey.rawRepresentation

            // sig_msg = ourX25519 || theirX25519  (64 bytes) signed with our Ed25519 key
            var sigMessage = ourXRaw
            sigMessage.append(clientXRaw)
            let signature = edPrivate.signature(for: sigMessage)

            // Encrypt signature with AES-CTR using keys derived from the shared secret.
            let key = Self.derive(salt: "Pair-Verify-AES-Key", secret: sharedSecret)
            let iv = Self.derive(salt: "Pair-Verify-AES-IV", secret: sharedSecret)
            let encrypted = Self.aesCTR(key: key, iv: iv, input: signature, skipBlocks: 0)

            var reply = ourXRaw
            reply.append(encrypted)
            return reply
        }

        /// pair-verify step 2. Verifies the client's encrypted signature.
        func finishVerify(_ body: Data) throws {
            guard body.count >= 1, body[0] == 0 else {
                throw PairingError.malformed("pair-verify step2 首字节 \(body.first ?? 0) ≠ 0")
            }
            guard body.count == 4 + 64 else {
                throw PairingError.malformed("pair-verify step2 长度 \(body.count) ≠ 68")
            }
            guard let ours = xPrivate, let pub = theirEdPub else {
                throw PairingError.crypto("尚未完成 step1")
            }
            let encryptedSig = body.subdata(in: 4..<68)
            let key = Self.derive(salt: "Pair-Verify-AES-Key", secret: sharedSecret)
            let iv = Self.derive(salt: "Pair-Verify-AES-IV", secret: sharedSecret)
            // UxPlay does one "fake round" (advance keystream by a full 64-byte
            // signature) before decrypting step 2 => skip 4 AES blocks.
            let signature = Self.aesCTR(key: key, iv: iv, input: encryptedSig, skipBlocks: 4)

            // sig_msg = theirX25519 || ourX25519 (reversed order vs step 1)
            var sigMessage = theirXRaw
            sigMessage.append(ours.publicKey.rawRepresentation)
            guard pub.isValidSignature(signature, for: sigMessage) else {
                throw PairingError.crypto("客户端签名校验失败")
            }
            isVerified = true
        }

        // MARK: - crypto

        private static func derive(salt: String, secret: Data, length: Int = 16) -> Data {
            var material = Data(salt.utf8)
            material.append(contentsOf: secret)
            let digest = SHA512.hash(data: material)
            return Data(digest.prefix(length))
        }

        /// AES-128-CTR via CryptoKit AES.ECB so we can skip blocks explicitly.
        private static func aesCTR(key: Data, iv: Data, input: Data, skipBlocks: Int) -> Data {
            guard let cipher = try? AES.ECB(key: SymmetricKey(data: key)) else { return Data() }
            var counter = [UInt8](iv)
            func advance() {
                for i in (0..<16).reversed() {
                    if counter[i] < 255 { counter[i] += 1; return }
                    counter[i] = 0
                }
            }
            for _ in 0..<skipBlocks { advance() }
            var out = Data()
            var offset = 0
            while offset < input.count {
                let stream = (try? cipher.encrypt(Data(counter))) ?? Data(repeating: 0, count: 16)
                let n = min(16, input.count - offset)
                for j in 0..<n {
                    out.append(input[offset + j] ^ stream[j])
                }
                offset += n
                advance()
            }
            return out
        }
    }
}
