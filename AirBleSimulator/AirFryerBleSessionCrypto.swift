import CommonCrypto
import CryptoKit
import Foundation

/// Keep in sync with `air-ios` / `AirApp/Services/AirFryerBleSessionCrypto.swift`.
enum AirFryerBleSessionCrypto {
    enum CryptoError: Error {
        case commonCrypto(Int32)
        case badKeyLength
        case badIVLength
        case badPublicKey
        case badBase64
    }

    static func deriveSessionKey(nonceDevice: String, nonceApp: String, sharedSecret: SharedSecret) -> Data {
        let prefix = Data(nonceDevice.utf8) + Data(nonceApp.utf8)
        let secretBytes = sharedSecret.withUnsafeBytes { Data($0) }
        let material = prefix + secretBytes
        return Data(SHA256.hash(data: material))
    }

    static func encodePublicKeyBase64(_ pub: P256.KeyAgreement.PublicKey) -> String {
        Data(pub.x963Representation).base64EncodedString()
    }

    static func decodePublicKeyBase64(_ b64: String) throws -> P256.KeyAgreement.PublicKey {
        guard let d = Data(base64Encoded: b64) else { throw CryptoError.badBase64 }
        return try P256.KeyAgreement.PublicKey(x963Representation: d)
    }

    static func aesCTREncrypt(key: Data, iv: Data, plaintext: Data) throws -> Data {
        try aesCTR(key: key, iv: iv, input: plaintext, encrypt: true)
    }

    static func aesCTRDecrypt(key: Data, iv: Data, ciphertext: Data) throws -> Data {
        try aesCTR(key: key, iv: iv, input: ciphertext, encrypt: false)
    }

    private static func aesCTR(key: Data, iv: Data, input: Data, encrypt: Bool) throws -> Data {
        guard key.count == kCCKeySizeAES256 else { throw CryptoError.badKeyLength }
        guard iv.count == kCCBlockSizeAES128 else { throw CryptoError.badIVLength }

        var cryptor: CCCryptorRef?
        let st: CCCryptorStatus = iv.withUnsafeBytes { ivBuf in
            guard let ivBase = ivBuf.baseAddress else { return CCCryptorStatus(kCCParamError) }
            return key.withUnsafeBytes { keyBuf in
                guard let keyBase = keyBuf.baseAddress else { return CCCryptorStatus(kCCParamError) }
                return CCCryptorCreateWithMode(
                    encrypt ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivBase,
                    keyBase,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard st == kCCSuccess, let cryptor else { throw CryptoError.commonCrypto(st) }
        defer { CCCryptorRelease(cryptor) }

        let outLength = CCCryptorGetOutputLength(cryptor, input.count, true)
        var out = Data(count: outLength)
        var dataOutMoved = 0
        let st2: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
            guard let outBase = outBuf.baseAddress else { return CCCryptorStatus(kCCParamError) }
            return input.withUnsafeBytes { inBuf in
                guard let inBase = inBuf.baseAddress else { return CCCryptorStatus(kCCParamError) }
                return CCCryptorUpdate(cryptor, inBase, input.count, outBase, outLength, &dataOutMoved)
            }
        }
        guard st2 == kCCSuccess else { throw CryptoError.commonCrypto(Int32(st2)) }
        out.count = dataOutMoved
        return out
    }
}
