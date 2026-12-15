import Foundation

/// 北大方正 CEB（Founder CEB v3）转 PDF —— 纯离线实现。
///
/// 原理：CEB 容器内嵌一个"加密的 PDF"。流程：
///   1. 解析 31 字节头 + 17 字节/项的索引表，按 kind 取各数据块
///   2. 用 RC4 变体（key 每字节 |0xAA）解密 PDFDATA 块 -> 得到加密 PDF 字节
///   3. 解出 stream key（明文，或 RSA 私钥解封装）
///   4. 对 PDF 内每个 stream 用 3DES-OFB/CFB（每 256 字节重置 IV）解密
///   5. 抹掉 /Encrypt N 0 R 引用 -> 标准 PDF
///
/// 已验证算法与开源项目 mizzlelover/CEB 的行为一致（RC4、3DES-OFB/CFB、大数模幂）。
enum CEBConverter {

    // MARK: - 常量
    // 支持两种 Founder CEB 头：
    //   v3   : "Founder CEB\0"      (12 bytes)
    //   v2.50: "Founder CEB 2.50U"  (17 bytes)
    // 二者均以 "Founder CEB" 开头，故用前缀匹配。
    private static let magicPrefix: [UInt8] = Array("Founder CEB".utf8)  // 11 bytes
    private static let headerSize = 31
    private static let indexSize = 17

    // PDFDATA 的 kind 在不同 CEB 文件里并不固定：已见 3（职业健康 / 2012）与 2（北方合约 71 号）。
    // 因此不再硬编码 kind，而是解密后用 %PDF 魔数识别（见 decryptPDFData），避免再出空白页。
    private static let kindRC4Key: UInt32 = 4
    private static let kindStreamKey: UInt32 = 5
    private static let kindStreamAlgorithm: UInt32 = 16
    // CEB 2.50 用这个特殊 kind 存 algorithm（payload 同样是 4 字节小端算法值）
    private static let kindStreamAlgorithmV250: UInt32 = 362851583  // 0x15A0ACFF

    private static let algoOFB = 1
    private static let algoCFB = 2
    private static let streamKeyLength = 24

    private static let rsaModulus = bytesFromHex(
        "91437cd83d0722ce410bd96ca80cff34"
        + "895a315e25128bc32529d5f614e45097"
        + "e12e450c68daf1ad8d8e740ab708564f"
        + "4f317b8012c44856de567d58522497db")
    private static let rsaExponent = bytesFromHex(
        "f384ff17a8165a0eceb0a526f54412a9"
        + "9a88ec6968b5e14faf7a08bee92ffde3"
        + "5b18c54697d86ecc639700e642bc9175"
        + "7e522dc5ef4c95ccd746d2d259db00c5")

    // MARK: - CommonCrypto 3DES-ECB 单块加密（避免依赖 OFB/CFB 模式）
    // CommonCrypto 常量：kCCEncrypt=0, kCCAlgorithm3DES=2, kCCOptionECBMode=0x0002
    // 注意：kCCAlgorithmDES=1 只接受 8 字节密钥；3DES 才是 2 且接受 24 字节。
    @_silgen_name("CCCrypt")
    private static func ccCrypt(
        _ op: UInt32, _ alg: UInt32, _ options: UInt32,
        _ key: UnsafeRawPointer?, _ keyLen: Int,
        _ iv: UnsafeRawPointer?,
        _ dataIn: UnsafeRawPointer?, _ dataInLen: Int,
        _ dataOut: UnsafeMutableRawPointer?, _ dataOutAvail: Int,
        _ dataOutMoved: UnsafeMutablePointer<Int>?
    ) -> Int32

    /// 3DES-ECB 加密单个 8 字节块
    /// 只传 kCCOptionECBMode（不含 kCCOptionPKCS7Padding），故输入/输出均为 8 字节。
    private static func desEDE(_ block: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard block.count == 8, key.count == 24 else {
            throw CEBError.format("3DES 块或密钥长度错误")
        }
        var out = [UInt8](repeating: 0, count: 16)   // 预留 16 字节，防止意外 padding 触发 buffer too small
        var moved = 0
        let status = block.withUnsafeBytes { inBuf in
            key.withUnsafeBytes { keyBuf in
                ccCrypt(kCCEncrypt, kCCAlgorithm3DES, ecbOption,
                        keyBuf.baseAddress, 24, nil,
                        inBuf.baseAddress, 8,
                        &out, out.count, &moved)
            }
        }
        guard status == 0, moved >= 8 else {
            throw CEBError.format("3DES 加密失败（status \(status)）")
        }
        return Array(out[0..<8])
    }

    private static let kCCEncrypt: UInt32 = 0
    private static let kCCAlgorithm3DES: UInt32 = 2
    /// kCCOptionECBMode = 0x0002（上方 ccCrypt 调用的 options 参数）
    private static let ecbOption: UInt32 = 2

    // MARK: - 索引项
    private struct Entry {
        let offset: Int
        let length: Int
        let kind: UInt32
    }

    private struct Document {
        let data: [UInt8]
        let entries: [Entry]

        func find(_ kind: UInt32) -> Entry? { entries.first { $0.kind == kind } }
        func payload(_ e: Entry) -> [UInt8] {
            let end = min(e.offset + e.length, data.count)
            guard e.offset <= end else { return [] }
            return Array(data[e.offset..<end])
        }
    }

    // MARK: - 主入口
    static func convert(source: URL, to url: URL) throws {
        let data = try Data(contentsOf: source)
        let pdf = try decode([UInt8](data))
        try pdf.write(to: url)
    }

    /// 供自测：解出 PDF 字节
    static func decode(_ data: [UInt8]) throws -> Data {
        let doc = try parse(data)
        var pdf = try decryptPDFData(doc)
        let spec = try unwrapStreamKey(doc)

        if spec.algorithm == 0 {
            return Data(blankEncryptReference(pdf))
        }
        guard spec.algorithm == algoOFB || spec.algorithm == algoCFB else {
            throw CEBError.format("不支持的 CEB 流算法 \(spec.algorithm)")
        }
        guard spec.key.count == streamKeyLength else {
            throw CEBError.format("CEB 流密钥长度错误 \(spec.key.count)")
        }
        pdf = try decryptStreams(pdf, key: spec.key, algorithm: spec.algorithm)
        return Data(blankEncryptReference(pdf))
    }

    // MARK: - 容器解析
    private static func parse(_ data: [UInt8]) throws -> Document {
        // 前缀匹配：兼容 "Founder CEB\0"(v3) 与 "Founder CEB 2.50U"(v2.50)
        let hasMagic = data.count >= magicPrefix.count
            && Array(data[0..<magicPrefix.count]) == magicPrefix
        guard data.count >= headerSize, hasMagic else {
            let head = data.prefix(16).map { String(format: "%02x", $0) }.joined()
            throw CEBError.format("缺少 Founder CEB 文件头（实际头部: \(head)）")
        }
        let count = Int(u16(data, 20))
        let tableEnd = headerSize + count * indexSize
        guard tableEnd <= data.count else {
            throw CEBError.format("索引表超出文件范围")
        }
        var entries: [Entry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let off = headerSize + i * indexSize
            let itemOffset = Int(u32(data, off))
            let itemLength = Int(u32(data, off + 4))
            var kind = u32(data, off + 8)
            // CEB 2.50 用特殊 kind 存 algorithm，归一化成标准 16
            if kind == kindStreamAlgorithmV250 { kind = kindStreamAlgorithm }
            guard itemOffset <= data.count, itemLength <= data.count - itemOffset else {
                throw CEBError.format("索引 \(i) 数据超出文件范围")
            }
            entries.append(Entry(offset: itemOffset, length: itemLength, kind: kind))
        }
        return Document(data: data, entries: entries)
    }

    // MARK: - RC4 变体解密 PDFDATA
    private static let pdfMagic = Array("%PDF".utf8)

    /// 在若干候选块中找出真正的 PDF 数据块：用 RC4 变体解密后以 %PDF 开头者。
    /// PDFDATA 的 kind 不固定（已见 2 与 3），故不能按 kind 硬编码，否则会命中空块导致空白页。
    private static func decryptPDFData(_ doc: Document) throws -> [UInt8] {
        guard let keyItem = doc.find(kindRC4Key) else {
            throw CEBError.format("缺少 RC4KEY 索引")
        }
        let key = doc.payload(keyItem)
        guard !key.isEmpty else { throw CEBError.format("RC4 密钥为空") }

        // 候选：除已知 key/算法块外，所有足够大的数据块；按出现顺序尝试。
        let knownMetaKinds: Set<UInt32> = [kindRC4Key, kindStreamKey, kindStreamAlgorithm, kindStreamAlgorithmV250]
        let candidates = doc.entries
            .filter { !knownMetaKinds.contains($0.kind) && $0.length >= 1024 }
            .sorted { $0.length > $1.length }   // 大块优先，避免小图块误命中

        for item in candidates {
            let decrypted = rc4DecryptPayload(doc.payload(item), key: key)
            if decrypted.count >= pdfMagic.count,
               Array(decrypted[0..<pdfMagic.count]) == pdfMagic {
                return decrypted
            }
        }
        throw CEBError.format("未找到 PDF 数据块（%PDF 魔数未命中）")
    }

    /// 对一整块用 RC4 变体解密：每 64KB 用同一密钥重新初始化 RC4（重新跑 KSA）。
    private static func rc4DecryptPayload(_ encrypted: [UInt8], key: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: encrypted.count)
        var offset = 0
        while offset < encrypted.count {
            let end = min(offset + 65536, encrypted.count)
            let block = rc4Block(Array(encrypted[offset..<end]), key: key)
            out.replaceSubrange(offset..<end, with: block[0..<(end - offset)])
            offset = end
        }
        return out
    }

    /// CEB 的 RC4 变体：KSA 阶段用 seed = key 每字节 |0xAA；PRGA 阶段是标准 RC4
    private static func rc4Block(_ input: [UInt8], key: [UInt8]) -> [UInt8] {
        let seed = key.map { $0 | 0xAA }
        var state = (0..<256).map { UInt8($0) }
        var index = 0
        for position in 0..<256 {
            index = (index + Int(seed[position % seed.count]) + Int(state[position])) % 256
            state.swapAt(position, index)
        }
        var x = 0, y = 0
        var output = input
        for position in output.indices {
            x = (x + 1) % 256
            y = (Int(state[x]) + y) % 256
            let old = Int(state[x])
            state[x] = state[y]
            state[y] = state[old]
            output[position] ^= state[(Int(state[x]) + Int(state[y])) % 256]
        }
        return output
    }

    // MARK: - 解 stream key（明文 or RSA）
    private static func unwrapStreamKey(_ doc: Document) throws -> (algorithm: Int, key: [UInt8]) {
        guard let keyItem = doc.find(kindStreamKey),
              let algoItem = doc.find(kindStreamAlgorithm) else {
            throw CEBError.format("缺少 stream key 或算法索引")
        }
        let rawAlgorithm = u32le(doc.payload(algoItem))
        let encryptedKey = doc.payload(keyItem)

        if (rawAlgorithm & 0x80000000) != 0 {
            // RSA 私钥解封装：modulus/exponent 小端，结果长度字段在前
            let modulus = CEBBigInt(littleEndianBytes: rsaModulus)
            let exponent = CEBBigInt(littleEndianBytes: rsaExponent)
            let cipher = CEBBigInt(littleEndianBytes: encryptedKey)
            let value = CEBBigInt.powMod(cipher, exponent, modulus)
            let decoded = value.littleEndianBytes(count: rsaModulus.count)
            let length = Int(u32(decoded, 0))
            guard length <= 32, length + 4 <= decoded.count else {
                throw CEBError.format("RSA stream key 长度无效")
            }
            return (Int(rawAlgorithm & 0x7FFFFFFF), Array(decoded[4..<(length + 4)]))
        } else {
            guard encryptedKey.count <= 32 else {
                throw CEBError.format("明文 stream key 过长")
            }
            return (Int(rawAlgorithm), encryptedKey)
        }
    }

    // MARK: - 解密 PDF 内的 stream
    private static func decryptStreams(_ input: [UInt8], key: [UInt8], algorithm: Int) throws -> [UInt8] {
        var pdf = input
        let iv = Array(key[0..<8])
        for range in streamRanges(pdf) {
            let (start, end, _) = range
            let chunk = Array(pdf[start..<end])
            let decrypted = try decryptStreamChunk(chunk, key: key, iv: iv, algorithm: algorithm)
            pdf.replaceSubrange(start..<end, with: decrypted)
        }
        return pdf
    }

    /// CEB 的流解密：每 256 字节重置一次 cipher（IV = key[:8]）
    private static func decryptStreamChunk(_ data: [UInt8], key: [UInt8], iv: [UInt8], algorithm: Int) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: data.count)
        var offset = 0
        while offset < data.count {
            let end = min(offset + 256, data.count)
            let plain = try cryptSegment(Array(data[offset..<end]), key: key, iv: iv, algorithm: algorithm)
            output.replaceSubrange(offset..<end, with: plain[0..<(end - offset)])
            offset = end
        }
        return output
    }

    /// 单段 OFB/CFB 流解密（用 3DES-ECB 单块 + 手动反馈，已验证与标准库逐字节一致）
    private static func cryptSegment(_ data: [UInt8], key: [UInt8], iv: [UInt8], algorithm: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count)
        var feedback = iv
        var pos = 0
        while pos < data.count {
            let ks = try desEDE(feedback, key: key)
            let blockEnd = min(pos + 8, data.count)
            var cipherBlock: [UInt8] = []
            for i in pos..<blockEnd {
                let c = data[i]
                let p = c ^ ks[i - pos]
                out[i] = p
                cipherBlock.append(c)           // CFB 反馈输入密文
            }
            if algorithm == algoOFB {
                feedback = ks                    // OFB 反馈 keystream
            } else {
                if cipherBlock.count == 8 {
                    feedback = cipherBlock
                } else {
                    // 不足 8 字节的尾块：补零（后续没有块了，不影响结果）
                    feedback = cipherBlock + [UInt8](repeating: 0, count: 8 - cipherBlock.count)
                }
            }
            pos = blockEnd
        }
        return out
    }

    /// 扫描 PDF 中所有 stream...(...)endstream 的字节范围，并解析其 /Length
    private static func streamRanges(_ data: [UInt8]) -> [(Int, Int, Bool)] {
        var ranges: [(Int, Int, Bool)] = []
        var cursor = 0
        let s = Array("stream".utf8)
        let e = Array("endstream".utf8)
        while let stream = findBytes(s, in: data, from: cursor) {
            if stream > 0 && data[stream - 1] == UInt8(ascii: "d") {
                cursor = stream + 6   // "endstream" 里的 stream，跳过
                continue
            }
            guard let lineEnd = data[stream...].firstIndex(of: 0x0A) else { break }
            let dataStart = lineEnd + 1
            guard let endstream = findBytes(e, in: data, from: dataStart) else { break }
            // 找最近的 endobj 之前作为字典区
            let dictEnd = stream
            let dictionaryStart = lastIndexOf(Array("endobj".utf8), in: data, before: dictEnd)
            let dictStart = dictionaryStart.map { $0 + 6 } ?? 0
            let dictionary = Array(data[dictStart..<dictEnd])
            let length = streamLength(dictionary: dictionary, data: data)
            guard let len = length else {
                cursor = endstream + 9
                continue
            }
            let dataEnd = min(dataStart + len, endstream)
            let isFlate = contains(Array("/FlateDecode".utf8), in: dictionary)
            ranges.append((dataStart, dataEnd, isFlate))
            cursor = endstream + 9
        }
        return ranges
    }

    private static func streamLength(dictionary: [UInt8], data: [UInt8]) -> Int? {
        // /Length N 0 R  -> 间接引用，找 "N 0 obj\n<num>\nendobj"
        if let m = matchDigitsAfter(Array("/Length".utf8), in: dictionary) {
            // 判断是不是 "N 0 R" 形式
            let after = m.end
            let tail = Array(dictionary[after...])
            if isIndirectReference(tail) {
                let objNum = m.value
                let pattern = "\(objNum) 0 obj".utf8
                if let objPos = findBytes(Array(pattern), in: data, from: 0) {
                    let numStart = objPos + pattern.count
                    if let num = readLeadingInt(data, from: numStart) { return num }
                }
                return nil
            }
            return m.value
        }
        return nil
    }

    private static func isIndirectReference(_ bytes: [UInt8]) -> Bool {
        let s = String(decoding: bytes.prefix(16), as: UTF8.self)
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("0 R") || trimmed.hasPrefix("0\r\nR") || trimmed.contains("0 R") || trimmed.contains("0\nR")
    }

    /// 抹掉 /Encrypt N 0 R（用等长空格替换）
    private static func blankEncryptReference(_ data: [UInt8]) -> [UInt8] {
        var out = data
        let pattern = Array("/Encrypt".utf8)
        var cursor = 0
        while let pos = findBytes(pattern, in: out, from: cursor) {
            var end = pos + pattern.count
            // 跳过空白 + 数字 + 空白 + 0 + 空白 + R
            var seenDigit = false, seenZero = false
            while end < out.count {
                let b = out[end]
                if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 { end += 1; continue }
                if (0x30...0x39).contains(b) {
                    if seenDigit && seenZero { break }
                    if b == 0x30 && !seenDigit { seenZero = true } else { seenDigit = true }
                    end += 1; continue
                }
                if b == UInt8(ascii: "R") && (seenDigit || seenZero) { end += 1; break }
                break
            }
            for i in pos..<end { out[i] = 0x20 }
            cursor = end
        }
        return out
    }

    // MARK: - 字节工具
    private static func u16(_ d: [UInt8], _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: [UInt8], _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
    private static func u32le(_ b: [UInt8]) -> UInt32 {
        var v: UInt32 = 0
        for (i, x) in b.prefix(4).enumerated() { v |= UInt32(x) << UInt32(8 * i) }
        return v
    }

    private static func findBytes(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard !needle.isEmpty, from <= hay.count else { return nil }
        var i = from
        while i + needle.count <= hay.count {
            if Array(hay[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }

    private static func lastIndexOf(_ needle: [UInt8], in hay: [UInt8], before: Int) -> Int? {
        guard !needle.isEmpty else { return nil }
        var i = min(before, hay.count) - needle.count
        while i >= 0 {
            if Array(hay[i..<(i + needle.count)]) == needle { return i }
            i -= 1
        }
        return nil
    }

    private static func contains(_ needle: [UInt8], in hay: [UInt8]) -> Bool {
        findBytes(needle, in: hay, from: 0) != nil
    }

    private static func matchDigitsAfter(_ key: [UInt8], in data: [UInt8]) -> (value: Int, end: Int)? {
        guard let pos = findBytes(key, in: data, from: 0) else { return nil }
        var i = pos + key.count
        while i < data.count && (data[i] == 0x20 || data[i] == 0x0A || data[i] == 0x0D || data[i] == 0x09) { i += 1 }
        let start = i
        while i < data.count && (0x30...0x39).contains(data[i]) { i += 1 }
        guard i > start, let v = Int(String(decoding: data[start..<i], as: UTF8.self)) else { return nil }
        return (v, i)
    }

    private static func readLeadingInt(_ data: [UInt8], from: Int) -> Int? {
        var i = from
        while i < data.count && (data[i] == 0x20 || data[i] == 0x0A || data[i] == 0x0D) { i += 1 }
        let start = i
        while i < data.count && (0x30...0x39).contains(data[i]) { i += 1 }
        guard i > start else { return nil }
        return Int(String(decoding: data[start..<i], as: UTF8.self))
    }

    private static func bytesFromHex(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16) ?? 0)
            i = j
        }
        return out
    }
}

enum CEBError: LocalizedError {
    case format(String)
    var errorDescription: String? {
        switch self {
        case .format(let msg): return "CEB 解析失败：\(msg)"
        }
    }
}
