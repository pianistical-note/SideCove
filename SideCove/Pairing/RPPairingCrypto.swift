//
//  RPPairingCrypto.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import CryptoKit
import Foundation
import Security

// MARK: - Secure Random Bytes

nonisolated enum RPPairingRandom {
    static func bytes(count: Int) -> Data {
        guard count > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &buffer)
        if status == errSecSuccess {
            return Data(buffer)
        }
        var generator = SystemRandomNumberGenerator()
        for index in buffer.indices {
            buffer[index] = UInt8.random(in: 0...255, using: &generator)
        }
        return Data(buffer)
    }

    static func sixDigitPIN() -> String {
        var generator = SystemRandomNumberGenerator()
        let number = Int.random(in: 0..<1_000_000, using: &generator)
        return String(format: "%06d", number)
    }
}

// MARK: - Constant-Time Comparison

nonisolated func rpConstantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else { return false }
    var diff: UInt8 = 0
    for (a, b) in zip(lhs, rhs) {
        diff |= a ^ b
    }
    return diff == 0
}

// MARK: - Arbitrary-Precision Unsigned Integer (Base 2^32 for Fast 3072-bit SRP-6a)

nonisolated struct RPPairingBigUInt: Comparable, Equatable, Sendable {
    /// Little-endian base-2^32 limbs with no trailing zero limbs.
    private var limbs: [UInt32]

    init(_ value: UInt64 = 0) {
        if value == 0 {
            self.limbs = []
        } else if value <= UInt64(UInt32.max) {
            self.limbs = [UInt32(value)]
        } else {
            self.limbs = [UInt32(truncatingIfNeeded: value), UInt32(value >> 32)]
        }
    }

    private init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    init(bigEndianData data: Data) {
        let bytes = Array(data.drop(while: { $0 == 0 }))
        guard !bytes.isEmpty else {
            self.limbs = []
            return
        }
        var result: [UInt32] = []
        result.reserveCapacity((bytes.count + 3) / 4)
        var i = bytes.count
        while i > 0 {
            let start = max(0, i - 4)
            var word: UInt32 = 0
            for idx in start..<i {
                word = (word << 8) | UInt32(bytes[idx])
            }
            result.append(word)
            i = start
        }
        self.limbs = result
        normalize()
    }

    init(hexString: String) {
        let cleaned = hexString.filter { !$0.isWhitespace }
        var data = Data()
        data.reserveCapacity((cleaned.count + 1) / 2)
        var index = cleaned.startIndex
        if cleaned.count % 2 == 1 {
            let nextIndex = cleaned.index(after: index)
            if let byte = UInt8(cleaned[index..<nextIndex], radix: 16) {
                data.append(byte)
            }
            index = nextIndex
        }
        while index < cleaned.endIndex {
            let nextIndex = cleaned.index(index, offsetBy: 2, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            if let byte = UInt8(cleaned[index..<nextIndex], radix: 16) {
                data.append(byte)
            }
            index = nextIndex
        }
        self.init(bigEndianData: data)
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let last = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - last.leadingZeroBitCount)
    }

    func bit(at index: Int) -> Bool {
        let limbIndex = index / 32
        guard limbIndex < limbs.count else { return false }
        return ((limbs[limbIndex] >> (index % 32)) & 1) != 0
    }

    /// Minimal big-endian representation matching `num_bigint::BigUint::to_bytes_be()`.
    func minimalBigEndianData() -> Data {
        guard !limbs.isEmpty else { return Data([0]) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(limbs.count * 4)
        for word in limbs.reversed() {
            bytes.append(UInt8((word >> 24) & 0xFF))
            bytes.append(UInt8((word >> 16) & 0xFF))
            bytes.append(UInt8((word >> 8) & 0xFF))
            bytes.append(UInt8(word & 0xFF))
        }
        let trimmed = Array(bytes.drop(while: { $0 == 0 }))
        return Data(trimmed.isEmpty ? [0] : trimmed)
    }

    func bigEndianData(paddedTo byteCount: Int) -> Data {
        let minimal = minimalBigEndianData()
        if minimal.count >= byteCount {
            return Data(minimal.suffix(byteCount))
        }
        return Data(repeating: 0, count: byteCount - minimal.count) + minimal
    }

    private mutating func normalize() {
        while limbs.last == 0 {
            limbs.removeLast()
        }
    }

    static func < (lhs: RPPairingBigUInt, rhs: RPPairingBigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    static func + (lhs: RPPairingBigUInt, rhs: RPPairingBigUInt) -> RPPairingBigUInt {
        let maxCount = max(lhs.limbs.count, rhs.limbs.count)
        var result: [UInt32] = []
        result.reserveCapacity(maxCount + 1)
        var carry: UInt64 = 0
        for i in 0..<maxCount {
            let a = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
            let b = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
            let sum = a + b + carry
            result.append(UInt32(truncatingIfNeeded: sum))
            carry = sum >> 32
        }
        if carry > 0 {
            result.append(UInt32(truncatingIfNeeded: carry))
        }
        return RPPairingBigUInt(limbs: result)
    }

    static func - (lhs: RPPairingBigUInt, rhs: RPPairingBigUInt) -> RPPairingBigUInt {
        precondition(lhs >= rhs, "RPPairingBigUInt subtraction underflow")
        var result: [UInt32] = []
        result.reserveCapacity(lhs.limbs.count)
        var borrow: UInt64 = 0
        let base: UInt64 = 1 << 32
        for i in 0..<lhs.limbs.count {
            let a = UInt64(lhs.limbs[i])
            let b = (i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0) + borrow
            if a >= b {
                result.append(UInt32(a - b))
                borrow = 0
            } else {
                result.append(UInt32((a + base) - b))
                borrow = 1
            }
        }
        return RPPairingBigUInt(limbs: result)
    }

    static func * (lhs: RPPairingBigUInt, rhs: RPPairingBigUInt) -> RPPairingBigUInt {
        if lhs.isZero || rhs.isZero { return RPPairingBigUInt(0) }
        let lhsCount = lhs.limbs.count
        let rhsCount = rhs.limbs.count
        var result = [UInt32](repeating: 0, count: lhsCount + rhsCount)
        lhs.limbs.withUnsafeBufferPointer { aBuf in
            rhs.limbs.withUnsafeBufferPointer { bBuf in
                result.withUnsafeMutableBufferPointer { rBuf in
                    for i in 0..<lhsCount {
                        var carry: UInt64 = 0
                        let a = UInt64(aBuf[i])
                        for j in 0..<rhsCount {
                            let idx = i &+ j
                            let prod = a &* UInt64(bBuf[j]) &+ UInt64(rBuf[idx]) &+ carry
                            rBuf[idx] = UInt32(truncatingIfNeeded: prod)
                            carry = prod >> 32
                        }
                        let endIdx = i &+ rhsCount
                        rBuf[endIdx] = UInt32(truncatingIfNeeded: UInt64(rBuf[endIdx]) &+ carry)
                    }
                }
            }
        }
        return RPPairingBigUInt(limbs: result)
    }

    private func shiftedLeftWithinWord(by bits: Int) -> [UInt32] {
        guard bits > 0 else { return limbs }
        var out = [UInt32](repeating: 0, count: limbs.count + 1)
        var carry: UInt32 = 0
        let rightShift = 32 - bits
        for i in 0..<limbs.count {
            let w = limbs[i]
            out[i] = (w << bits) | carry
            carry = w >> rightShift
        }
        out[limbs.count] = carry
        return out
    }

    private static func shiftedRightWithinWord(_ words: [UInt32], by bits: Int) -> [UInt32] {
        guard bits > 0 else { return words }
        var out = [UInt32](repeating: 0, count: words.count)
        var carry: UInt32 = 0
        let leftShift = 32 - bits
        for i in stride(from: words.count - 1, through: 0, by: -1) {
            let w = words[i]
            out[i] = (w >> bits) | carry
            carry = w << leftShift
        }
        return out
    }

    /// Knuth Algorithm D remainder in base 2^32.
    static func % (lhs: RPPairingBigUInt, rhs: RPPairingBigUInt) -> RPPairingBigUInt {
        precondition(!rhs.isZero, "Division by zero")
        if lhs < rhs { return lhs }

        if rhs.limbs.count == 1 {
            let divisor = UInt64(rhs.limbs[0])
            var rem: UInt64 = 0
            for limb in lhs.limbs.reversed() {
                rem = ((rem << 32) | UInt64(limb)) % divisor
            }
            return RPPairingBigUInt(rem)
        }

        let n = rhs.limbs.count
        let m = lhs.limbs.count - n
        let shift = rhs.limbs[n - 1].leadingZeroBitCount

        var v = rhs.shiftedLeftWithinWord(by: shift)
        if v.count > n {
            v.removeLast(v.count - n)
        }

        var u = lhs.shiftedLeftWithinWord(by: shift)
        while u.count < m + n + 1 {
            u.append(0)
        }

        let v1 = UInt64(v[n - 1])
        let v2 = UInt64(v[n - 2])
        let base: UInt64 = 1 << 32

        v.withUnsafeBufferPointer { vBuf in
            u.withUnsafeMutableBufferPointer { uBuf in
                var j = m
                while j >= 0 {
                    let jn = j &+ n
                    let uTop = (UInt64(uBuf[jn]) << 32) | UInt64(uBuf[jn &- 1])
                    var qHat = uTop / v1
                    var rHat = uTop % v1
                    let uJn2 = UInt64(uBuf[jn &- 2])

                    while qHat >= base || qHat &* v2 > ((rHat << 32) | uJn2) {
                        qHat &-= 1
                        rHat &+= v1
                        if rHat >= base {
                            break
                        }
                    }

                    // Multiply and subtract qHat * v from u[j ... j + n].
                    var mulCarry: UInt64 = 0
                    var borrow: UInt64 = 0
                    for i in 0..<n {
                        let prod = qHat &* UInt64(vBuf[i]) &+ mulCarry
                        mulCarry = prod >> 32
                        let prodLow = prod & 0xFFFF_FFFF
                        let idx = j &+ i
                        let uVal = UInt64(uBuf[idx])
                        let sub = prodLow &+ borrow
                        if uVal >= sub {
                            uBuf[idx] = UInt32(truncatingIfNeeded: uVal &- sub)
                            borrow = 0
                        } else {
                            uBuf[idx] = UInt32(truncatingIfNeeded: (uVal &+ base) &- sub)
                            borrow = 1
                        }
                    }

                    let uTopVal = UInt64(uBuf[jn])
                    let finalSub = mulCarry &+ borrow
                    if uTopVal >= finalSub {
                        uBuf[jn] = UInt32(truncatingIfNeeded: uTopVal &- finalSub)
                    } else {
                        // Rare add-back step when qHat was 1 too large.
                        uBuf[jn] = UInt32(truncatingIfNeeded: (uTopVal &+ base) &- finalSub)
                        var addCarry: UInt64 = 0
                        for i in 0..<n {
                            let idx = j &+ i
                            let sum = UInt64(uBuf[idx]) &+ UInt64(vBuf[i]) &+ addCarry
                            uBuf[idx] = UInt32(truncatingIfNeeded: sum)
                            addCarry = sum >> 32
                        }
                        uBuf[jn] = UInt32(truncatingIfNeeded: UInt64(uBuf[jn]) &+ addCarry)
                    }

                    j &-= 1
                }
            }
        }

        let remainderWords = Self.shiftedRightWithinWord(Array(u[0..<n]), by: shift)
        return RPPairingBigUInt(limbs: remainderWords)
    }

    static func modPow(_ base: RPPairingBigUInt, _ exponent: RPPairingBigUInt, _ modulus: RPPairingBigUInt) -> RPPairingBigUInt {
        var result = RPPairingBigUInt(1)
        var currentBase = base % modulus
        let totalBits = exponent.bitWidth
        for bitIndex in 0..<totalBits {
            if exponent.bit(at: bitIndex) {
                result = (result * currentBase) % modulus
            }
            currentBase = (currentBase * currentBase) % modulus
        }
        return result
    }
}

// MARK: - RFC 5054 3072-bit SRP Group

nonisolated enum RFC5054Group3072 {
    static let byteCount = 384

    /// RFC 5054 Appendix A.4 3072-bit prime N.
    static let primeHex = """
    FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1
    29024E08 8A67CC74 020BBEA6 3B139B22 514A0879 8E3404DD
    EF9519B3 CD3A431B 302B0A6D F25F1437 4FE1356D 6D51C245
    E485B576 625E7EC6 F44C42E9 A637ED6B 0BFF5CB6 F406B7ED
    EE386BFB 5A899FA5 AE9F2411 7C4B1FE6 49286651 ECE45B3D
    C2007CB8 A163BF05 98DA4836 1C55D39A 69163FA8 FD24CF5F
    83655D23 DCA3AD96 1C62F356 208552BB 9ED52907 7096966D
    670C354E 4ABC9804 F1746C08 CA18217C 32905E46 2E36CE3B
    E39E772C 180E8603 9B2783A2 EC07A28F B5C55DF0 6F4C52C9
    DE2BCBF6 95581718 3995497C EA956AE5 15D22618 98FA0510
    15728E5A 8AAAC42D AD33170D 04507A33 A85521AB DF1CBA64
    ECFB8504 58DBEF0A 8AEA7157 5D060C7D B3970F85 A6E1E4C7
    ABF5AE8C DB0933D7 1E8C94E0 4A25619D CEE3D226 1AD2EE6B
    F12FFA06 D98A0864 D8760273 3EC86A64 521F2B18 177B200C
    BBE11757 7A615D6C 770988C0 BAD946E2 08E24FA0 74E5AB31
    43DB5BFC E0FD108E 4B82D120 A93AD2CA FFFFFFFF FFFFFFFF
    """

    static let n = RPPairingBigUInt(hexString: primeHex)
    static let nBytes = n.bigEndianData(paddedTo: byteCount)
    static let g = RPPairingBigUInt(5)
    static let gBytes = Data([5])

    /// k = SHA-512(N || PAD(g)) matching `idevice-srp`.
    static let k: RPPairingBigUInt = {
        var hasher = SHA512()
        hasher.update(data: nBytes)
        hasher.update(data: g.bigEndianData(paddedTo: byteCount))
        return RPPairingBigUInt(bigEndianData: Data(hasher.finalize()))
    }()

    /// H(N) XOR H(g) used in SRP M1 computation.
    static let hNXorHG: Data = {
        let hN = Data(SHA512.hash(data: nBytes))
        let hG = Data(SHA512.hash(data: gBytes))
        var out = Data(count: hN.count)
        for i in 0..<hN.count {
            out[i] = hN[i] ^ hG[i]
        }
        return out
    }()
}

// MARK: - SRP-6a (3072-bit, SHA-512) Matching idevice-srp / Apple RemotePairing

nonisolated struct SRP3072VerificationResult: Sendable {
    let sessionKey: Data
    let serverProof: Data
}

nonisolated struct SRP3072ServerSession: Sendable {
    static let defaultUsername = "Pair-Setup"

    let username: String
    let pin: String
    let salt: Data
    let bPrivate: RPPairingBigUInt
    let bPublic: RPPairingBigUInt
    let bPublicBytes: Data
    let verifier: RPPairingBigUInt

    static func computeVerifier(username: String, password: String, salt: Data) -> RPPairingBigUInt {
        var identityHasher = SHA512()
        identityHasher.update(data: Data(username.utf8))
        identityHasher.update(data: Data(":".utf8))
        identityHasher.update(data: Data(password.utf8))
        let identityHash = Data(identityHasher.finalize())

        var xHasher = SHA512()
        xHasher.update(data: salt)
        xHasher.update(data: identityHash)
        let x = RPPairingBigUInt(bigEndianData: Data(xHasher.finalize()))

        return RPPairingBigUInt.modPow(RFC5054Group3072.g, x, RFC5054Group3072.n)
    }

    static func create(
        username: String = defaultUsername,
        pin: String,
        salt: Data = RPPairingRandom.bytes(count: 16)
    ) -> SRP3072ServerSession {
        let verifier = computeVerifier(username: username, password: pin, salt: salt)
        let kv = (RFC5054Group3072.k * verifier) % RFC5054Group3072.n

        while true {
            let bBytes = RPPairingRandom.bytes(count: 32)
            let b = RPPairingBigUInt(bigEndianData: bBytes)
            let gB = RPPairingBigUInt.modPow(RFC5054Group3072.g, b, RFC5054Group3072.n)
            let bPub = (kv + gB) % RFC5054Group3072.n
            let bPubMinimal = bPub.minimalBigEndianData()
            // Match `idevice` responder.rs: ensure B is a full 384 bytes (no leading zero byte).
            if bPubMinimal.count == RFC5054Group3072.byteCount {
                return SRP3072ServerSession(
                    username: username,
                    pin: pin,
                    salt: salt,
                    bPrivate: b,
                    bPublic: bPub,
                    bPublicBytes: bPubMinimal,
                    verifier: verifier
                )
            }
        }
    }

    func verifyClient(aPublicData: Data, clientProof: Data) -> SRP3072VerificationResult? {
        let aPub = RPPairingBigUInt(bigEndianData: aPublicData)
        guard !(aPub % RFC5054Group3072.n).isZero else {
            return nil
        }

        let aMinimal = aPub.minimalBigEndianData()
        let bMinimal = bPublic.minimalBigEndianData()

        // u = SHA-512(A_min || B_min) matching `idevice-srp`.
        var uHasher = SHA512()
        uHasher.update(data: aMinimal)
        uHasher.update(data: bMinimal)
        let u = RPPairingBigUInt(bigEndianData: Data(uHasher.finalize()))

        // S = ((A * v^u) % N)^b % N
        let vU = RPPairingBigUInt.modPow(verifier, u, RFC5054Group3072.n)
        let base = (aPub * vU) % RFC5054Group3072.n
        let premaster = RPPairingBigUInt.modPow(base, bPrivate, RFC5054Group3072.n)

        let sessionKey = Data(SHA512.hash(data: premaster.minimalBigEndianData()))

        let expectedM1 = Self.computeM1(
            aMinimal: aMinimal,
            bMinimal: bMinimal,
            sessionKey: sessionKey,
            username: username,
            salt: salt
        )

        guard rpConstantTimeEqual(expectedM1, clientProof) else {
            return nil
        }

        let m2 = Self.computeM2(aMinimal: aMinimal, m1: expectedM1, sessionKey: sessionKey)
        return SRP3072VerificationResult(sessionKey: sessionKey, serverProof: m2)
    }

    static func computeM1(
        aMinimal: Data,
        bMinimal: Data,
        sessionKey: Data,
        username: String,
        salt: Data
    ) -> Data {
        let aPadded = padToGroupSize(aMinimal)
        let bPadded = padToGroupSize(bMinimal)
        let usernameHash = Data(SHA512.hash(data: Data(username.utf8)))

        var hasher = SHA512()
        hasher.update(data: RFC5054Group3072.hNXorHG)
        hasher.update(data: usernameHash)
        hasher.update(data: salt)
        hasher.update(data: aPadded)
        hasher.update(data: bPadded)
        hasher.update(data: sessionKey)
        return Data(hasher.finalize())
    }

    static func computeM2(aMinimal: Data, m1: Data, sessionKey: Data) -> Data {
        var hasher = SHA512()
        hasher.update(data: aMinimal)
        hasher.update(data: m1)
        hasher.update(data: sessionKey)
        return Data(hasher.finalize())
    }

    private static func padToGroupSize(_ data: Data) -> Data {
        let target = RFC5054Group3072.byteCount
        if data.count >= target {
            return Data(data.suffix(target))
        }
        return Data(repeating: 0, count: target - data.count) + data
    }
}

/// Client-side helper for SRP-3072 self-testing and verification.
nonisolated struct SRP3072ClientHelper: Sendable {
    let aPublicBytes: Data
    let clientProof: Data
    let expectedServerProof: Data
    let sessionKey: Data

    static func processChallenge(
        username: String = SRP3072ServerSession.defaultUsername,
        pin: String,
        salt: Data,
        bPublicData: Data
    ) -> SRP3072ClientHelper? {
        let bPub = RPPairingBigUInt(bigEndianData: bPublicData)
        guard !(bPub % RFC5054Group3072.n).isZero else { return nil }

        let aPriv = RPPairingBigUInt(bigEndianData: RPPairingRandom.bytes(count: 32))
        let aPub = RPPairingBigUInt.modPow(RFC5054Group3072.g, aPriv, RFC5054Group3072.n)
        let aMinimal = aPub.minimalBigEndianData()
        let bMinimal = bPub.minimalBigEndianData()

        var identityHasher = SHA512()
        identityHasher.update(data: Data(username.utf8))
        identityHasher.update(data: Data(":".utf8))
        identityHasher.update(data: Data(pin.utf8))
        let identityHash = Data(identityHasher.finalize())

        var xHasher = SHA512()
        xHasher.update(data: salt)
        xHasher.update(data: identityHash)
        let x = RPPairingBigUInt(bigEndianData: Data(xHasher.finalize()))

        var uHasher = SHA512()
        uHasher.update(data: aMinimal)
        uHasher.update(data: bMinimal)
        let u = RPPairingBigUInt(bigEndianData: Data(uHasher.finalize()))

        let gX = RPPairingBigUInt.modPow(RFC5054Group3072.g, x, RFC5054Group3072.n)
        let kgX = (RFC5054Group3072.k * gX) % RFC5054Group3072.n
        let diff = bPub >= kgX ? (bPub - kgX) : ((bPub + RFC5054Group3072.n) - kgX)
        let exponent = aPriv + (u * x)
        let premaster = RPPairingBigUInt.modPow(diff, exponent, RFC5054Group3072.n)
        let sessionKey = Data(SHA512.hash(data: premaster.minimalBigEndianData()))

        let m1 = SRP3072ServerSession.computeM1(
            aMinimal: aMinimal,
            bMinimal: bMinimal,
            sessionKey: sessionKey,
            username: username,
            salt: salt
        )
        let m2 = SRP3072ServerSession.computeM2(aMinimal: aMinimal, m1: m1, sessionKey: sessionKey)

        return SRP3072ClientHelper(
            aPublicBytes: aMinimal,
            clientProof: m1,
            expectedServerProof: m2,
            sessionKey: sessionKey
        )
    }
}

// MARK: - SipHash-2-4 & RemotePairing mDNS authTag

nonisolated enum SipHash24 {
    static func hash(key0 k0: UInt64, key1 k1: UInt64, message: Data) -> UInt64 {
        var v0: UInt64 = 0x736f6d6570736575 ^ k0
        var v1: UInt64 = 0x646f72616e646f6d ^ k1
        var v2: UInt64 = 0x6c7967656e657261 ^ k0
        var v3: UInt64 = 0x7465646279746573 ^ k1

        @inline(__always)
        func rotl(_ x: UInt64, _ b: UInt64) -> UInt64 {
            (x << b) | (x >> (64 - b))
        }

        @inline(__always)
        func sipRound() {
            v0 = v0 &+ v1
            v1 = rotl(v1, 13)
            v1 ^= v0
            v0 = rotl(v0, 32)
            v2 = v2 &+ v3
            v3 = rotl(v3, 16)
            v3 ^= v2
            v0 = v0 &+ v3
            v3 = rotl(v3, 21)
            v3 ^= v0
            v2 = v2 &+ v1
            v1 = rotl(v1, 17)
            v1 ^= v2
            v2 = rotl(v2, 32)
        }

        let bytes = Array(message)
        let fullBlocks = bytes.count / 8
        for block in 0..<fullBlocks {
            let offset = block * 8
            var m: UInt64 = 0
            for i in 0..<8 {
                m |= UInt64(bytes[offset + i]) << (UInt64(i) * 8)
            }
            v3 ^= m
            sipRound()
            sipRound()
            v0 ^= m
        }

        var b = UInt64(bytes.count & 0xFF) << 56
        let tailStart = fullBlocks * 8
        let remaining = bytes.count - tailStart
        for i in 0..<remaining {
            b |= UInt64(bytes[tailStart + i]) << (UInt64(i) * 8)
        }

        v3 ^= b
        sipRound()
        sipRound()
        v0 ^= b

        v2 ^= 0xFF
        sipRound()
        sipRound()
        sipRound()
        sipRound()

        return v0 ^ v1 ^ v2 ^ v3
    }
}

nonisolated enum RPPairingAuthTag {
    /// Computes the 6-byte RemotePairing mDNS `authTag` from a 16-byte `alt_irk`
    /// and a DNS-SD service identifier (matching `idevice::remote_pairing::compute_auth_tag`).
    static func compute(altIRK: Data, serviceIdentifier: String) -> Data {
        guard altIRK.count >= 16 else { return Data(repeating: 0, count: 6) }
        let bytes = Array(altIRK.prefix(16))
        var k0: UInt64 = 0
        var k1: UInt64 = 0
        for i in 0..<8 {
            k0 |= UInt64(bytes[i]) << (UInt64(i) * 8)
            k1 |= UInt64(bytes[8 + i]) << (UInt64(i) * 8)
        }
        let hash = SipHash24.hash(key0: k0, key1: k1, message: Data(serviceIdentifier.utf8))
        var le = hash.littleEndian
        let rawBytes = withUnsafeBytes(of: &le) { Array($0) }
        return Data([rawBytes[5], rawBytes[4], rawBytes[3], rawBytes[2], rawBytes[1], rawBytes[0]])
    }

    static func base64String(altIRK: Data, serviceIdentifier: String) -> String {
        compute(altIRK: altIRK, serviceIdentifier: serviceIdentifier).base64EncodedString()
    }
}

// MARK: - UUIDv3 (RFC 4122 DNS Namespace, Matching RpPairingFile::generate)

nonisolated enum RPPairingUUIDv3 {
    /// RFC 4122 `NAMESPACE_DNS`: `6ba7b810-9dad-11d1-80b4-00c04fd430c8`.
    private static let namespaceDNSBytes: [UInt8] = [
        0x6b, 0xa7, 0xb8, 0x10,
        0x9d, 0xad,
        0x11, 0xd1,
        0x80, 0xb4,
        0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
    ]

    static func fromDNSName(_ name: String) -> String {
        var input = Data(namespaceDNSBytes)
        input.append(Data(name.utf8))
        var digest = Array(Insecure.MD5.hash(data: input))
        digest[6] = (digest[6] & 0x0F) | 0x30 // Version 3
        digest[8] = (digest[8] & 0x3F) | 0x80 // RFC 4122 variant

        let hex = digest.map { String(format: "%02x", $0) }
        return "\(hex[0..<4].joined())-\(hex[4..<6].joined())-\(hex[6..<8].joined())-\(hex[8..<10].joined())-\(hex[10..<16].joined())"
    }
}

// MARK: - HKDF-SHA512 & ChaCha20-Poly1305 Helpers

nonisolated enum RPPairingCipher {
    static func deriveKey(ikm: Data, salt: String, info: String, length: Int = 32) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: Data(salt.utf8),
            info: Data(info.utf8),
            outputByteCount: length
        )
    }

    static func encrypt(plaintext: Data, key: SymmetricKey, nonceString: String) throws -> Data {
        let nonceData = Data([0, 0, 0, 0]) + Data(nonceString.utf8)
        let nonce = try ChaChaPoly.Nonce(data: nonceData)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce)
        var out = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    static func decrypt(ciphertextWithTag: Data, key: SymmetricKey, nonceString: String) throws -> Data {
        guard ciphertextWithTag.count >= 16 else {
            throw RPPairingError.encryptionFailed("Encrypted payload is shorter than the 16-byte authentication tag.")
        }
        let nonceData = Data([0, 0, 0, 0]) + Data(nonceString.utf8)
        let nonce = try ChaChaPoly.Nonce(data: nonceData)
        let ciphertext = ciphertextWithTag.prefix(ciphertextWithTag.count - 16)
        let tag = ciphertextWithTag.suffix(16)
        let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        return try ChaChaPoly.open(box, using: key)
    }
}

// MARK: - TLV8 Encoder & Decoder

nonisolated enum RPPairingTLV8 {
    enum ComponentType: UInt8, Sendable {
        case method = 0x00
        case identifier = 0x01
        case salt = 0x02
        case publicKey = 0x03
        case proof = 0x04
        case encryptedData = 0x05
        case state = 0x06
        case errorResponse = 0x07
        case retryDelay = 0x08
        case certificate = 0x09
        case signature = 0x0A
        case permissions = 0x0B
        case fragmentData = 0x0C
        case fragmentLast = 0x0D
        case sessionID = 0x0E
        case info = 0x11
        case flags = 0x13
        case separator = 0xFF
    }

    struct Entry: Equatable, Sendable {
        let type: UInt8
        let data: Data

        init(type: ComponentType, data: Data) {
            self.type = type.rawValue
            self.data = data
        }

        init(rawType: UInt8, data: Data) {
            self.type = rawType
            self.data = data
        }
    }

    /// Serializes TLV8 entries, automatically splitting entries larger than 255 bytes into consecutive chunks.
    static func encode(_ entries: [Entry]) -> Data {
        var out = Data()
        for entry in entries {
            if entry.data.isEmpty {
                out.append(entry.type)
                out.append(0)
            } else {
                let bytes = Array(entry.data)
                var offset = 0
                while offset < bytes.count {
                    let end = min(offset + 255, bytes.count)
                    out.append(entry.type)
                    out.append(UInt8(end - offset))
                    out.append(contentsOf: bytes[offset..<end])
                    offset = end
                }
            }
        }
        return out
    }

    static func decode(_ data: Data) throws -> [Entry] {
        var entries: [Entry] = []
        var offset = 0
        let bytes = Array(data)
        while offset < bytes.count {
            guard offset + 2 <= bytes.count else {
                throw RPPairingError.unexpectedMessage("Truncated TLV8 header at byte \(offset).")
            }
            let type = bytes[offset]
            let length = Int(bytes[offset + 1])
            offset += 2
            guard offset + length <= bytes.count else {
                throw RPPairingError.unexpectedMessage("Truncated TLV8 value for tag 0x\(String(format: "%02x", type)).")
            }
            let value = Data(bytes[offset..<(offset + length)])
            entries.append(Entry(rawType: type, data: value))
            offset += length
        }
        return entries
    }

    static func collect(_ type: ComponentType, from entries: [Entry]) -> Data {
        var combined = Data()
        for entry in entries where entry.type == type.rawValue {
            combined.append(entry.data)
        }
        return combined
    }

    static func firstByte(_ type: ComponentType, from entries: [Entry]) -> UInt8? {
        entries.first(where: { $0.type == type.rawValue })?.data.first
    }
}

// MARK: - OPACK Encoder & Decoder (Matching idevice opack.rs)

nonisolated enum RPPairingOPack {
    enum Value: Equatable, Sendable {
        case bool(Bool)
        case uint(UInt64)
        case real(Double)
        case string(String)
        case data(Data)
        case array([Value])
        case dictionary([KeyValue])

        struct KeyValue: Equatable, Sendable {
            let key: String
            let value: Value
        }

        var stringValue: String? {
            if case .string(let s) = self { return s }
            return nil
        }

        var dataValue: Data? {
            if case .data(let d) = self { return d }
            return nil
        }

        var uintValue: UInt64? {
            if case .uint(let n) = self { return n }
            return nil
        }

        var dictionaryEntries: [KeyValue]? {
            if case .dictionary(let entries) = self { return entries }
            return nil
        }

        subscript(key: String) -> Value? {
            guard case .dictionary(let entries) = self else { return nil }
            return entries.first(where: { $0.key == key })?.value
        }
    }

    static func encode(_ value: Value) -> Data {
        var out = Data()
        encodeInner(value, into: &out)
        return out
    }

    private static func encodeInner(_ value: Value, into out: inout Data) {
        switch value {
        case .dictionary(let entries):
            let count = entries.count
            if count < 15 {
                out.append(UInt8(0xE0 + count))
            } else {
                out.append(0xEF)
            }
            for entry in entries {
                encodeInner(.string(entry.key), into: &out)
                encodeInner(entry.value, into: &out)
            }
            if count >= 15 {
                out.append(0x03)
            }

        case .array(let items):
            let count = items.count
            if count < 15 {
                out.append(UInt8(0xD0 + count))
            } else {
                out.append(0xDF)
            }
            for item in items {
                encodeInner(item, into: &out)
            }
            if count >= 15 {
                out.append(0x03)
            }

        case .bool(let flag):
            out.append(flag ? 0x01 : 0x02)

        case .uint(let number):
            if number <= UInt64(UInt8.max) {
                let u8 = UInt8(number)
                if u8 > 0x27 {
                    out.append(0x30)
                    out.append(u8)
                } else {
                    out.append(u8 + 8)
                }
            } else if number <= UInt64(UInt32.max) {
                out.append(0x32)
                var le = UInt32(number).littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            } else {
                out.append(0x33)
                var le = number.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }

        case .real(let dval):
            let fval = Float(dval)
            if Double(fval) == dval {
                out.append(0x35)
                var be = fval.bitPattern.bigEndian
                withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
            } else {
                out.append(0x36)
                var be = dval.bitPattern.bigEndian
                withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
            }

        case .string(let s):
            let bytes = Data(s.utf8)
            encodeSizedHeader(length: bytes.count, inlineBase: 0x40, u8Tag: 0x61, u16Tag: 0x62, u32Tag: 0x63, u64Tag: 0x64, into: &out)
            out.append(bytes)

        case .data(let data):
            encodeSizedHeader(length: data.count, inlineBase: 0x70, u8Tag: 0x91, u16Tag: 0x92, u32Tag: 0x93, u64Tag: 0x94, into: &out)
            out.append(data)
        }
    }

    private static func encodeSizedHeader(
        length: Int,
        inlineBase: UInt8,
        u8Tag: UInt8,
        u16Tag: UInt8,
        u32Tag: UInt8,
        u64Tag: UInt8,
        into out: inout Data
    ) {
        if length <= 0x20 {
            out.append(inlineBase + UInt8(length))
        } else if length <= 0xFF {
            out.append(u8Tag)
            out.append(UInt8(length))
        } else if length <= 0xFFFF {
            out.append(u16Tag)
            var le = UInt16(length).littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        } else if length <= Int(UInt32.max) {
            out.append(u32Tag)
            var le = UInt32(length).littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        } else {
            out.append(u64Tag)
            var le = UInt64(length).littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
    }

    static func decode(_ data: Data) throws -> Value {
        let bytes = Array(data)
        var offset = 0
        var objects: [Value] = []
        let value = try decodeInner(bytes: bytes, offset: &offset, objects: &objects)
        guard offset == bytes.count else {
            throw RPPairingError.unexpectedMessage("Unexpected \(bytes.count - offset) trailing bytes after OPACK payload.")
        }
        return value
    }

    private static func decodeInner(bytes: [UInt8], offset: inout Int, objects: inout [Value]) throws -> Value {
        let tag = try readU8(bytes: bytes, offset: &offset)
        switch tag {
        case 0x01:
            return .bool(true)
        case 0x02:
            return .bool(false)
        case 0x08...0x2F:
            return .uint(UInt64(tag - 8))
        case 0x30:
            let v = try readU8(bytes: bytes, offset: &offset)
            return remember(.uint(UInt64(v)), into: &objects)
        case 0x31:
            let v = try readU16LE(bytes: bytes, offset: &offset)
            return remember(.uint(UInt64(v)), into: &objects)
        case 0x32:
            let v = try readU32LE(bytes: bytes, offset: &offset)
            return remember(.uint(UInt64(v)), into: &objects)
        case 0x33:
            let v = try readU64LE(bytes: bytes, offset: &offset)
            return remember(.uint(v), into: &objects)
        case 0x35:
            let bits = try readU32BE(bytes: bytes, offset: &offset)
            return remember(.real(Double(Float(bitPattern: bits))), into: &objects)
        case 0x36:
            let bits = try readU64BE(bytes: bytes, offset: &offset)
            return remember(.real(Double(bitPattern: bits)), into: &objects)
        case 0x40...0x64:
            let length = try readSizedLength(tag: tag, inlineBase: 0x40, u8Tag: 0x61, u16Tag: 0x62, u32Tag: 0x63, u64Tag: 0x64, bytes: bytes, offset: &offset)
            let raw = try readData(bytes: bytes, offset: &offset, count: length)
            guard let str = String(data: raw, encoding: .utf8) else {
                throw RPPairingError.unexpectedMessage("Invalid UTF-8 string in OPACK payload.")
            }
            return remember(.string(str), into: &objects)
        case 0x70...0x94:
            let length = try readSizedLength(tag: tag, inlineBase: 0x70, u8Tag: 0x91, u16Tag: 0x92, u32Tag: 0x93, u64Tag: 0x94, bytes: bytes, offset: &offset)
            let raw = try readData(bytes: bytes, offset: &offset, count: length)
            return remember(.data(raw), into: &objects)
        case 0xA0...0xC0:
            return try lookup(index: Int(tag - 0xA0), in: objects)
        case 0xC1...0xC4:
            let indexU64: UInt64
            switch tag {
            case 0xC1: indexU64 = UInt64(try readU8(bytes: bytes, offset: &offset))
            case 0xC2: indexU64 = UInt64(try readU16LE(bytes: bytes, offset: &offset))
            case 0xC3: indexU64 = UInt64(try readU32LE(bytes: bytes, offset: &offset))
            default: indexU64 = try readU64LE(bytes: bytes, offset: &offset)
            }
            guard indexU64 <= UInt64(Int.max) else {
                throw RPPairingError.unexpectedMessage("OPACK back-reference index out of bounds.")
            }
            return try lookup(index: Int(indexU64), in: objects)
        case 0xD0...0xDE:
            return try decodeArray(count: Int(tag - 0xD0), bytes: bytes, offset: &offset, objects: &objects)
        case 0xDF:
            return try decodeArray(count: nil, bytes: bytes, offset: &offset, objects: &objects)
        case 0xE0...0xEE:
            return try decodeDictionary(count: Int(tag - 0xE0), bytes: bytes, offset: &offset, objects: &objects)
        case 0xEF:
            return try decodeDictionary(count: nil, bytes: bytes, offset: &offset, objects: &objects)
        case 0x03:
            throw RPPairingError.unexpectedMessage("Unexpected OPACK terminator byte.")
        default:
            throw RPPairingError.unexpectedMessage("Unsupported OPACK tag: 0x\(String(format: "%02x", tag)).")
        }
    }

    private static func remember(_ value: Value, into objects: inout [Value]) -> Value {
        if !objects.contains(value) {
            objects.append(value)
        }
        return value
    }

    private static func lookup(index: Int, in objects: [Value]) throws -> Value {
        guard index >= 0 && index < objects.count else {
            throw RPPairingError.unexpectedMessage("OPACK back-reference \(index) out of range (only \(objects.count) objects seen).")
        }
        return objects[index]
    }

    private static func decodeArray(count: Int?, bytes: [UInt8], offset: inout Int, objects: inout [Value]) throws -> Value {
        var items: [Value] = []
        if let count {
            items.reserveCapacity(count)
            for _ in 0..<count {
                items.append(try decodeInner(bytes: bytes, offset: &offset, objects: &objects))
            }
        } else {
            while offset < bytes.count && bytes[offset] != 0x03 {
                items.append(try decodeInner(bytes: bytes, offset: &offset, objects: &objects))
            }
            guard offset < bytes.count else {
                throw RPPairingError.unexpectedMessage("Unterminated OPACK array.")
            }
            offset += 1
        }
        return .array(items)
    }

    private static func decodeDictionary(count: Int?, bytes: [UInt8], offset: inout Int, objects: inout [Value]) throws -> Value {
        var entries: [Value.KeyValue] = []
        if let count {
            entries.reserveCapacity(count)
            for _ in 0..<count {
                guard let key = try decodeInner(bytes: bytes, offset: &offset, objects: &objects).stringValue else {
                    throw RPPairingError.unexpectedMessage("OPACK dictionary key is not a string.")
                }
                let val = try decodeInner(bytes: bytes, offset: &offset, objects: &objects)
                entries.append(Value.KeyValue(key: key, value: val))
            }
        } else {
            while offset < bytes.count && bytes[offset] != 0x03 {
                guard let key = try decodeInner(bytes: bytes, offset: &offset, objects: &objects).stringValue else {
                    throw RPPairingError.unexpectedMessage("OPACK dictionary key is not a string.")
                }
                let val = try decodeInner(bytes: bytes, offset: &offset, objects: &objects)
                entries.append(Value.KeyValue(key: key, value: val))
            }
            guard offset < bytes.count else {
                throw RPPairingError.unexpectedMessage("Unterminated OPACK dictionary.")
            }
            offset += 1
        }
        return .dictionary(entries)
    }

    private static func readSizedLength(
        tag: UInt8,
        inlineBase: UInt8,
        u8Tag: UInt8,
        u16Tag: UInt8,
        u32Tag: UInt8,
        u64Tag: UInt8,
        bytes: [UInt8],
        offset: inout Int
    ) throws -> Int {
        if tag >= inlineBase && tag < u8Tag {
            return Int(tag - inlineBase)
        } else if tag == u8Tag {
            return Int(try readU8(bytes: bytes, offset: &offset))
        } else if tag == u16Tag {
            return Int(try readU16LE(bytes: bytes, offset: &offset))
        } else if tag == u32Tag {
            return Int(try readU32LE(bytes: bytes, offset: &offset))
        } else if tag == u64Tag {
            let value = try readU64LE(bytes: bytes, offset: &offset)
            guard value <= UInt64(Int.max) else {
                throw RPPairingError.unexpectedMessage("OPACK length exceeds platform limits.")
            }
            return Int(value)
        }
        throw RPPairingError.unexpectedMessage("Unsupported OPACK sized tag: 0x\(String(format: "%02x", tag)).")
    }

    private static func readU8(bytes: [UInt8], offset: inout Int) throws -> UInt8 {
        guard offset < bytes.count else {
            throw RPPairingError.unexpectedMessage("Unexpected EOF reading OPACK byte.")
        }
        let b = bytes[offset]
        offset += 1
        return b
    }

    private static func readData(bytes: [UInt8], offset: inout Int, count: Int) throws -> Data {
        guard offset + count <= bytes.count else {
            throw RPPairingError.unexpectedMessage("Unexpected EOF reading \(count) OPACK bytes.")
        }
        let slice = Data(bytes[offset..<(offset + count)])
        offset += count
        return slice
    }

    private static func readU16LE(bytes: [UInt8], offset: inout Int) throws -> UInt16 {
        let d = try readData(bytes: bytes, offset: &offset, count: 2)
        return UInt16(d[0]) | (UInt16(d[1]) << 8)
    }

    private static func readU32LE(bytes: [UInt8], offset: inout Int) throws -> UInt32 {
        let d = try readData(bytes: bytes, offset: &offset, count: 4)
        return UInt32(d[0]) | (UInt32(d[1]) << 8) | (UInt32(d[2]) << 16) | (UInt32(d[3]) << 24)
    }

    private static func readU64LE(bytes: [UInt8], offset: inout Int) throws -> UInt64 {
        let d = try readData(bytes: bytes, offset: &offset, count: 8)
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(d[i]) << (UInt64(i) * 8)
        }
        return value
    }

    private static func readU32BE(bytes: [UInt8], offset: inout Int) throws -> UInt32 {
        let d = try readData(bytes: bytes, offset: &offset, count: 4)
        return (UInt32(d[0]) << 24) | (UInt32(d[1]) << 16) | (UInt32(d[2]) << 8) | UInt32(d[3])
    }

    private static func readU64BE(bytes: [UInt8], offset: inout Int) throws -> UInt64 {
        let d = try readData(bytes: bytes, offset: &offset, count: 8)
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(d[i])
        }
        return value
    }
}
