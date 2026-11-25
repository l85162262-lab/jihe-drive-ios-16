import Foundation
import CryptoKit
import Security

/// AirPlay 接收端身份：Ed25519 签名密钥 + UUID 标识（Bonjour 里的 pi/pk）。
/// iPhone 用 TXT 里的 pi/pk 解析 AirPlay，iOS 16 的 CarPlayStartSession 也要求同一把公钥。
enum CPAirPlayIdentity {

    struct Identity {
        let signingKey: Curve25519.Signing.PrivateKey
        let identifier: String

        var publicKeyHex: String {
            signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static let service = "com.liruixin.jihedrive.airplay"
    private static let account = "identity"

    private static func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() throws -> Identity {
        var lookup = baseQuery()
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let keyData = plist["key"] as? Data,
                  let identifier = plist["id"] as? String,
                  keyData.count == 32 else {
                throw CPError.malformed("AirPlay 身份数据损坏")
            }
            return Identity(signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: keyData),
                            identifier: identifier)
        }
        guard status == errSecItemNotFound else {
            throw CPError.malformed("AirPlay 身份读取失败（\(status)）")
        }
        let key = Curve25519.Signing.PrivateKey()
        let identifier = UUID().uuidString
        let payload = try PropertyListSerialization.data(
            fromPropertyList: ["key": key.rawRepresentation, "id": identifier],
            format: .binary, options: 0)
        var add = baseQuery()
        add[kSecValueData as String] = payload
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let saved = SecItemAdd(add as CFDictionary, nil)
        // 扩展与主 App 同时首启会撞车，撞车方读已存身份
        if saved == errSecDuplicateItem { return try load() }
        guard saved == errSecSuccess else {
            throw CPError.malformed("AirPlay 身份保存失败（\(saved)）")
        }
        return Identity(signingKey: key, identifier: identifier)
    }
}
