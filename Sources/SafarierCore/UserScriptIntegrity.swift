import CryptoKit
import Foundation

/// 解析并校验 `@require` / `@resource` URL 片段中的子资源完整性（SRI）校验和：
/// 支持 `#sha256=...`、`#sha384=...`、`#sha512=...`、`#sha1=...`、`#md5=...`（兼容 `=` 与 `-` 分隔，
/// 兼容 `,` 与 `;` 多算法声明，支持十六进制与标准/URL-safe Base64）。
public enum UserScriptIntegrity {
    /// 受支持算法及其密码学强度优先级（数值越大越强）：`sha512 > sha384 > sha256 > sha1 > md5`。
    private static let algorithmStrength: [String: Int] = [
        "md5": 1,
        "sha1": 2,
        "sha256": 3,
        "sha384": 4,
        "sha512": 5,
    ]

    /// 判断地址的 `#fragment` 中是否声明了至少一个受支持的 SRI 校验算法。
    public static func hasSupportedChecksum(in address: String) -> Bool {
        !supportedChecksums(in: address).isEmpty
    }

    /// 当地址未声明受支持的校验和时返回 `true`；若声明了一个或多个受支持的校验和，
    /// 按密码学强度降序逐一核验且要求全部受支持摘要均匹配（AND 全量匹配），严禁尾随弱算法覆盖强算法。
    public static func accepts(_ data: Data, for address: String) -> Bool {
        let checksums = supportedChecksums(in: address)
        guard !checksums.isEmpty else { return true }
        let ordered = checksums.sorted {
            (algorithmStrength[$0.algorithm] ?? 0) > (algorithmStrength[$1.algorithm] ?? 0)
        }
        var computedByAlgorithm: [String: Data] = [:]
        for stated in ordered {
            guard !stated.value.isEmpty else { return false }
            let computed: Data
            if let cached = computedByAlgorithm[stated.algorithm] {
                computed = cached
            } else {
                let value = digest(data, stated.algorithm)
                computedByAlgorithm[stated.algorithm] = value
                computed = value
            }
            guard matchesDigest(stated.value, computed: computed) else {
                return false
            }
        }
        return true
    }

    public static func accepts(_ text: String, for address: String) -> Bool {
        accepts(Data(text.utf8), for: address)
    }

    private static func matchesDigest(_ statedValue: String, computed: Data) -> Bool {
        let hex = computed.map { String(format: "%02x", $0) }.joined()
        if statedValue.lowercased() == hex { return true }
        let base64 = statedValue
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let paddedLength = (base64.count + 3) / 4 * 4
        let padded = base64.padding(toLength: paddedLength, withPad: "=", startingAt: 0)
        return Data(base64Encoded: padded) == computed
    }

    private static func supportedChecksums(in address: String) -> [(algorithm: String, value: String)] {
        guard let hash = address.firstIndex(of: "#") else { return [] }
        var results: [(algorithm: String, value: String)] = []
        let fragment = address[address.index(after: hash)...]
        for entry in fragment.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            guard let separator = entry.firstIndex(where: { $0 == "=" || $0 == "-" }) else { continue }
            let algorithm = entry[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            guard algorithmStrength[algorithm] != nil else { continue }
            let value = entry[entry.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            results.append((algorithm, value))
        }
        return results
    }

    private static func digest(_ data: Data, _ algorithm: String) -> Data {
        switch algorithm {
        case "md5": return Data(Insecure.MD5.hash(data: data))
        case "sha1": return Data(Insecure.SHA1.hash(data: data))
        case "sha384": return Data(SHA384.hash(data: data))
        case "sha512": return Data(SHA512.hash(data: data))
        default: return Data(SHA256.hash(data: data))
        }
    }
}
