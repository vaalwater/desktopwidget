import Foundation
import Security

/// 设备口令存 Keychain：添加过一次后，发送时直接取，不再每次输入。
enum PeerCodeStore {
    private static let service = "com.vaalwater.desktopassistant.peer-code"

    private static func query(_ peerID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: peerID,
        ]
    }

    static func code(for peerID: String) -> String? {
        var q = query(peerID)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        return text
    }

    static func set(_ code: String, for peerID: String) {
        let data = Data(code.utf8)
        let status = SecItemUpdate(
            query(peerID) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if status == errSecItemNotFound {
            var q = query(peerID)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            _ = SecItemAdd(q as CFDictionary, nil)
        }
    }

    static func remove(for peerID: String) {
        _ = SecItemDelete(query(peerID) as CFDictionary)
    }
}