import Foundation
import Security

// CocoNotch's own items go through the Security framework: no line limit, and no process to see the value.
nonisolated private func makeKeychainQuery(service: String) -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: NSUserName(),
    ]
}

/// The item's data; `.success(nil)` when there's none, a failure when the Keychain can't be read, such as when locked.
nonisolated func readKeychainItem(service: String) -> Result<Data?, KeychainError> {
    var query = makeKeychainQuery(service: service)
    query[kSecReturnData as String] = true
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return .success(nil) }
    guard status == errSecSuccess, let data = result as? Data else { return .failure(KeychainError(status: status)) }
    return .success(data)
}

nonisolated func writeKeychainItem(_ data: Data, service: String) -> Bool {
    let query = makeKeychainQuery(service: service)
    let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    guard status == errSecItemNotFound else { return status == errSecSuccess }
    var item = query
    item[kSecValueData as String] = data
    return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
}

/// True once the item is gone, including when there was none.
nonisolated func deleteKeychainItem(service: String) -> Bool {
    let status = SecItemDelete(makeKeychainQuery(service: service) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
}

struct KeychainError: Error {
    let status: OSStatus
}
