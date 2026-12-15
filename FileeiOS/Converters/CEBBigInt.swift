import Foundation

/// 最小大整数，用于 CEB 的 RSA 解封装（512-bit 模幂）。
/// 内部用 17 个 UInt32 limb（544 位）：低 16 limb 是 512 位数值，
/// 第 17 limb 承载乘 2 / 相加时的进位，避免约减前溢出。
struct CEBBigInt {
    static let valueLimbs = 16            // 512 bits
    static let limbCount = 17             // 多 1 limb 承载进位
    var limbs: [UInt32]                   // limbs[0] 为最低位

    init(limbs: [UInt32]) {
        var l = limbs
        if l.count > Self.limbCount { l = Array(l.prefix(Self.limbCount)) }
        while l.count < Self.limbCount { l.append(0) }
        self.limbs = l
    }

    init(littleEndianBytes bytes: [UInt8]) {
        var l = [UInt32](repeating: 0, count: Self.limbCount)
        for i in 0..<min(bytes.count, Self.valueLimbs * 4) {
            l[i / 4] |= UInt32(bytes[i]) << UInt32((i % 4) * 8)
        }
        self.init(limbs: l)
    }

    func littleEndianBytes(count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<min(count, Self.valueLimbs * 4) {
            out[i] = UInt8(truncatingIfNeeded: limbs[i / 4] >> UInt32((i % 4) * 8))
        }
        return out
    }

    var isZero: Bool { limbs.allSatisfy { $0 == 0 } }

    static func compare(_ a: CEBBigInt, _ b: CEBBigInt) -> Int {
        for i in (0..<limbCount).reversed() {
            if a.limbs[i] != b.limbs[i] { return a.limbs[i] < b.limbs[i] ? -1 : 1 }
        }
        return 0
    }

    /// 左移 1 位（含第 17 limb 进位）
    private mutating func shiftLeftOne() {
        var carry: UInt32 = 0
        for i in 0..<Self.limbCount {
            let limb = limbs[i]
            limbs[i] = (limb << 1) | carry
            carry = limb >> 31
        }
    }

    private mutating func shiftRightOne() {
        var carry: UInt32 = 0
        for i in (0..<Self.limbCount).reversed() {
            let limb = limbs[i]
            limbs[i] = (limb >> 1) | carry
            carry = limb << 31
        }
    }

    private mutating func add(_ other: CEBBigInt) {
        var carry: UInt64 = 0
        for i in 0..<Self.limbCount {
            let s = UInt64(limbs[i]) + UInt64(other.limbs[i]) + carry
            limbs[i] = UInt32(truncatingIfNeeded: s)
            carry = s >> 32
        }
    }

    /// 若 self >= other 则 self -= other 并返回 true
    private mutating func subtractIfPossible(_ other: CEBBigInt) -> Bool {
        if Self.compare(self, other) < 0 { return false }
        var borrow: UInt64 = 0
        for i in 0..<Self.limbCount {
            let sub = UInt64(other.limbs[i]) + borrow
            let r = UInt64(limbs[i])
            if r >= sub {
                limbs[i] = UInt32(truncatingIfNeeded: r - sub); borrow = 0
            } else {
                limbs[i] = UInt32(truncatingIfNeeded: (UInt64(1) << 32) + r - sub); borrow = 1
            }
        }
        return true
    }

    /// self mod m（m 非零）
    static func mod(_ a: CEBBigInt, _ m: CEBBigInt) -> CEBBigInt {
        var rem = CEBBigInt(limbs: [UInt32](repeating: 0, count: limbCount))
        // 从最高有效位到最低位逐位吞入
        for bit in (0..<(valueLimbs * 32)).reversed() {
            rem.shiftLeftOne()
            let word = a.limbs[bit / 32]
            if ((word >> UInt32(bit % 32)) & 1) == 1 { rem.limbs[0] |= 1 }
            _ = rem.subtractIfPossible(m)
        }
        return rem
    }

    /// (a*b) mod m：逐位 add-and-shift，每步约减，绝不溢出 17 limb
    static func mulMod(_ a: CEBBigInt, _ b: CEBBigInt, _ m: CEBBigInt) -> CEBBigInt {
        var result = CEBBigInt(limbs: [UInt32](repeating: 0, count: limbCount))
        for bit in (0..<(valueLimbs * 32)).reversed() {
            result.shiftLeftOne()
            _ = result.subtractIfPossible(m)      // result*2 mod m
            let word = a.limbs[bit / 32]
            if ((word >> UInt32(bit % 32)) & 1) == 1 {
                result.add(b)
                _ = result.subtractIfPossible(m)  // (result+b) mod m
            }
        }
        return result
    }

    /// base^exp mod m
    static func powMod(_ base: CEBBigInt, _ exp: CEBBigInt, _ m: CEBBigInt) -> CEBBigInt {
        var result = CEBBigInt(limbs: [1] + [UInt32](repeating: 0, count: limbCount - 1))
        var b = mod(base, m)
        var e = exp
        for _ in 0..<(valueLimbs * 32) {
            if e.limbs[0] & 1 == 1 { result = mulMod(result, b, m) }
            e.shiftRightOne()
            b = mulMod(b, b, m)
            if e.isZero { break }
        }
        return result
    }
}
