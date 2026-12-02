// 贴吧私信 WebSocket 二进制帧封装与加解密：
// - 9 字节帧头：[flag: 1B] [cmd: 4B BE] [reqId: 4B BE] + payload
// - flag: 0x08 基础标记 | 0x40 GZip 压缩 | 0x80 AES-256-ECB + PKCS7 加密
// - 会话密钥：31 字节随机 wsSecKey，握手 CMD 1001 用百度 IM 2048-bit RSA 公钥（PKCS#1 v1.5）加密上传；
// - 对称密钥：PBKDF2-HMAC-SHA1(password=wsSecKey, salt=0xa40bc834d695f313, rounds=5, dklen=32)。
import CommonCrypto
import Foundation
import Security

enum TiebaIMCryptoError: LocalizedError, Sendable {
  case keyGenerationFailed
  case invalidPublicKey
  case rsaEncryptFailed(String)
  case keyDerivationFailed
  case missingAESKey
  case aesFailed(Int32)
  case gzipFailed
  case invalidFrame

  var errorDescription: String? {
    switch self {
    case .keyGenerationFailed: return "私信会话密钥生成失败"
    case .invalidPublicKey: return "私信服务端公钥初始化失败"
    case .rsaEncryptFailed(let detail): return "私信握手加密失败：\(detail)"
    case .keyDerivationFailed: return "私信对称密钥派生失败"
    case .missingAESKey: return "私信通道尚未完成密钥交换"
    case .aesFailed(let status): return "私信报文加解密失败（\(status)）"
    case .gzipFailed: return "私信报文压缩/解压失败"
    case .invalidFrame: return "私信二进制帧格式无效"
    }
  }
}

nonisolated enum TiebaIMCrypto {
  /// 百度贴吧 IM 服务端 2048-bit RSA 公钥（SPKI DER Base64，与官方客户端一致）。
  private static let spkiPublicKeyBase64 =
    "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAwQpwBZxXJV/JVRF/uNfyMSdu7YWwRNLM8+2xbniGp2iIQHOikPpTYQjlQgMi1uvq1kZpJ32rHo3hkwjy2l0lFwr3u4Hk2Wk7vnsqYQjAlYlK0TCzjpmiI+OiPOUNVtbWHQiLiVqFtzvpvi4AU7C1iKGvc/4IS45WjHxeScHhnZZ7njS4S1UgNP/GflRIbzgbBhyZ9kEW5/OO5YfG1fy6r4KSlDJw4o/mw5XhftyIpL+5ZBVBC6E1EIiP/dd9AbK62VV1PByfPMHMixpxI3GM2qwcmFsXcCcgvUXJBa9k6zP8dDQ3csCM2QNT+CQAOxthjtp/TFWaD7MzOdsIYb3THwIDAQAB"

  private static let pbkdf2Salt: [UInt8] = [0xa4, 0x0b, 0xc8, 0x34, 0xd6, 0x95, 0xf3, 0x13]
  private static let pbkdf2Rounds: UInt32 = 5

  /// 生成 31 字节随机会话密钥（与贴吧客户端 / aiotieba 长度一致）。
  static func generateSecretKey() throws -> Data {
    var bytes = [UInt8](repeating: 0, count: 31)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else {
      throw TiebaIMCryptoError.keyGenerationFailed
    }
    return Data(bytes)
  }

  /// 使用百度 IM RSA 公钥（PKCS#1 v1.5）加密 31 字节 wsSecKey，用于 CMD 1001 握手。
  static func encryptRSAKey(_ wsSecKey: Data) throws -> Data {
    guard let spki = Data(base64Encoded: spkiPublicKeyBase64), spki.count > 24 else {
      throw TiebaIMCryptoError.invalidPublicKey
    }
    // iOS SecKeyCreateWithData 要求剥离 24 字节 SPKI 头后的 PKCS#1 RSAPublicKey DER。
    let pkcs1 = spki.subdata(in: (spki.startIndex + 24)..<spki.endIndex)
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeRSA,
      kSecAttrKeyClass: kSecAttrKeyClassPublic,
      kSecAttrKeySizeInBits: 2048,
    ]
    var error: Unmanaged<CFError>?
    guard let secKey = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) else {
      throw TiebaIMCryptoError.invalidPublicKey
    }
    guard let encrypted = SecKeyCreateEncryptedData(
      secKey,
      .rsaEncryptionPKCS1,
      wsSecKey as CFData,
      &error
    ) as Data? else {
      let detail = error?.takeRetainedValue().localizedDescription ?? "unknown"
      throw TiebaIMCryptoError.rsaEncryptFailed(detail)
    }
    return encrypted
  }

  /// 通过 PBKDF2-HMAC-SHA1（5 轮，32 字节）从 wsSecKey 派生 AES-256 密钥。
  static func deriveAESKey(from wsSecKey: Data) throws -> Data {
    var derived = [UInt8](repeating: 0, count: 32)
    let status: Int32 = wsSecKey.withUnsafeBytes { passwordPtr in
      pbkdf2Salt.withUnsafeBufferPointer { saltPtr in
        CCKeyDerivationPBKDF(
          CCPBKDFAlgorithm(kCCPBKDF2),
          passwordPtr.baseAddress?.assumingMemoryBound(to: Int8.self),
          wsSecKey.count,
          saltPtr.baseAddress,
          saltPtr.count,
          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
          pbkdf2Rounds,
          &derived,
          derived.count
        )
      }
    }
    guard status == kCCSuccess else {
      throw TiebaIMCryptoError.keyDerivationFailed
    }
    return Data(derived)
  }

  /// 打包 9 字节头 + 载荷（顺序：先 gzip 压缩，再 AES-256-ECB PKCS7 加密）。
  static func packFrame(
    payload: Data,
    cmd: UInt32,
    reqId: UInt32,
    aesKey: Data?,
    compress: Bool = false,
    encrypt: Bool = true
  ) throws -> Data {
    var flag: UInt8 = 0x08
    var body = payload

    if compress {
      guard let compressed = TiebaGZip.compress(body) else {
        throw TiebaIMCryptoError.gzipFailed
      }
      body = compressed
      flag |= 0x40
    }
    if encrypt {
      guard let aesKey else { throw TiebaIMCryptoError.missingAESKey }
      body = try aesECB(data: body, key: aesKey, operation: CCOperation(kCCEncrypt))
      flag |= 0x80
    }

    var frame = Data(capacity: 9 + body.count)
    frame.append(flag)
    var cmdBE = cmd.bigEndian
    var reqBE = reqId.bigEndian
    withUnsafeBytes(of: &cmdBE) { frame.append(contentsOf: $0) }
    withUnsafeBytes(of: &reqBE) { frame.append(contentsOf: $0) }
    frame.append(body)
    return frame
  }

  /// 解包 9 字节头 + 载荷（顺序：先 AES-256-ECB PKCS7 解密，再 gzip 解压）。
  static func unpackFrame(
    _ frame: Data,
    aesKey: Data?
  ) throws -> (payload: Data, cmd: UInt32, reqId: UInt32) {
    guard frame.count >= 9 else {
      throw TiebaIMCryptoError.invalidFrame
    }
    let flag = frame[frame.startIndex]
    let cmd = readUInt32BE(frame, offset: 1)
    let reqId = readUInt32BE(frame, offset: 5)
    var body = frame.subdata(in: (frame.startIndex + 9)..<frame.endIndex)

    if (flag & 0x80) != 0 {
      guard let aesKey else { throw TiebaIMCryptoError.missingAESKey }
      body = try aesECB(data: body, key: aesKey, operation: CCOperation(kCCDecrypt))
    }
    if (flag & 0x40) != 0, !body.isEmpty {
      guard let decompressed = TiebaGZip.decompress(body, sizeLimit: 16 * 1024 * 1024) else {
        throw TiebaIMCryptoError.gzipFailed
      }
      body = decompressed
    }

    return (body, cmd, reqId)
  }

  private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
    let base = data.startIndex + offset
    let b0 = UInt32(data[base]) << 24
    let b1 = UInt32(data[base + 1]) << 16
    let b2 = UInt32(data[base + 2]) << 8
    let b3 = UInt32(data[base + 3])
    return b0 | b1 | b2 | b3
  }

  private static func aesECB(data: Data, key: Data, operation: CCOperation) throws -> Data {
    let outCapacity = data.count + kCCBlockSizeAES128
    var outBytes = [UInt8](repeating: 0, count: outCapacity)
    var outMoved = 0

    let status = key.withUnsafeBytes { keyPtr in
      data.withUnsafeBytes { inPtr in
        CCCrypt(
          operation,
          CCAlgorithm(kCCAlgorithmAES),
          CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
          keyPtr.baseAddress,
          key.count,
          nil,
          inPtr.baseAddress,
          data.count,
          &outBytes,
          outCapacity,
          &outMoved
        )
      }
    }
    guard status == kCCSuccess else {
      throw TiebaIMCryptoError.aesFailed(status)
    }
    return Data(outBytes.prefix(outMoved))
  }
}
