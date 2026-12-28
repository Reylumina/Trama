import Foundation

public typealias OSStatus = Int32
public typealias CFDictionary = NSDictionary
public typealias CFTypeRef = AnyObject

public let errSecSuccess: OSStatus = 0
public let errSecItemNotFound: OSStatus = -25300
public let errSecInteractionNotAllowed: OSStatus = -25308
public let errSecAuthFailed: OSStatus = -25293
public let errSecDuplicateItem: OSStatus = -25299
public let errSecDecode: OSStatus = -26275

public let kSecClass: String = "class"
public let kSecClassGenericPassword: String = "genp"
public let kSecAttrService: String = "svce"
public let kSecAttrAccount: String = "acct"
public let kSecValueData: String = "v_Data"
public let kSecAttrAccessible: String = "pdmn"
public let kSecAttrAccessibleAfterFirstUnlock: String = "ck"
public let kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: String = "dku"
public let kSecReturnData: String = "r_Data"
public let kSecMatchLimit: String = "m_Limit"
public let kSecMatchLimitOne: String = "m_LimitOne"

public func SecItemUpdate(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus { 0 }
public func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { 0 }
public func SecItemDelete(_ query: CFDictionary) -> OSStatus { 0 }
public func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { 0 }
