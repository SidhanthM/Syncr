import CryptoKit
import Foundation

/// The Mac's end of a link that comes by Bluetooth (Bluetooth only): sealed with the pairing. Bluetooth LE without bonding can be read by
/// anyone near, so nothing of the link goes in the clear: each end proves it holds the pairing token without sending it, and every byte after
/// that is encrypted under keys made for this connection. The bytes are described, and pinned, in `code/shared/link-v1/sealed-vectors.json`.
/// Pure: no radio, no queue. Whoever owns it feeds it what arrived and sends what it returns.
package struct SealedLink {
    package enum Failure: Error, Equatable { case notPaired, broken }
    static let magic = Data("SYB1".utf8)
    static let maxRecord = 16_384
    private static let helloLength = 4 + 16 + 32

    /// One direction's key and its count of records.
    private struct End {
        let key: SymmetricKey
        var count: UInt64 = 0
        mutating func nonce() throws -> AES.GCM.Nonce {
            defer { count += 1 }
            return try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: count.bigEndian) { Data($0) })
        }
    }
    private var ends: (receive: End, send: End)?
    private var buffer = Data()
    private let tokens: () -> [String]
    private let random: Data

    /// `tokens`: the pairing tokens of the phones this Mac knows. `random` is replaced only by checks.
    package init(tokens: @escaping () -> [String], random: Data = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })) {
        self.tokens = tokens; self.random = random
    }

    /// Takes what arrived. `plain` is what it opens to, in order; `reply` goes back first (the Mac's half of the opening, once).
    package mutating func receive(_ data: Data) throws -> (plain: Data, reply: Data?) {
        buffer.append(data)
        var reply: Data?
        if ends == nil {
            guard buffer.count >= Self.helloLength else {
                guard Self.magic.starts(with: buffer.prefix(4)) else { throw Failure.broken }
                return (Data(), nil)
            }
            reply = try greet(Data(buffer.prefix(Self.helloLength)))
            buffer.removeFirst(Self.helloLength)
        }
        var plain = Data()
        while buffer.count >= 2 {
            let head = Data(buffer.prefix(2)), length = Int(head[0]) << 8 | Int(head[1])
            guard (1...Self.maxRecord).contains(length) else { throw Failure.broken }
            guard buffer.count >= 2 + length + 16 else { break }
            let record = Data(buffer.dropFirst(2).prefix(length + 16))
            buffer.removeFirst(2 + length + 16)
            do {
                let box = try AES.GCM.SealedBox(nonce: ends!.receive.nonce(), ciphertext: record.prefix(length), tag: record.suffix(16))
                plain.append(try AES.GCM.open(box, using: ends!.receive.key, authenticating: head))
            } catch { throw Failure.broken }
        }
        buffer = Data(buffer)  // a slice would keep its start index, and what came before it, for good
        return (plain, reply)
    }

    /// The records that carry `data`. Empty before the phone has proved itself.
    package mutating func seal(_ data: Data) throws -> Data {
        guard ends != nil else { return Data() }
        var out = Data(), rest = data[...]
        while !rest.isEmpty {
            let part = rest.prefix(Self.maxRecord); rest = rest.dropFirst(part.count)
            let head = Data([UInt8(part.count >> 8), UInt8(part.count & 255)])
            let box = try AES.GCM.seal(part, using: ends!.send.key, nonce: ends!.send.nonce(), authenticating: head)
            out += head + box.ciphertext + box.tag
        }
        return out
    }

    private mutating func greet(_ hello: Data) throws -> Data {
        guard hello.starts(with: Self.magic) else { throw Failure.broken }
        let theirs = hello.subdata(in: 4..<20), proof = hello.subdata(in: 20..<Self.helloLength)
        guard let token = tokens().first(where: {
            HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data("syncr bluetooth phone".utf8) + theirs, using: SymmetricKey(data: Data($0.utf8)))
        }) else { throw Failure.notPaired }
        let secret = SymmetricKey(data: Data(token.utf8))
        func key(_ who: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: theirs + random, info: Data(who.utf8), outputByteCount: 32)
        }
        ends = (End(key: key("phone")), End(key: key("mac")))
        return random + Data(HMAC<SHA256>.authenticationCode(for: Data("syncr bluetooth mac".utf8) + theirs + random, using: secret))
    }
}
