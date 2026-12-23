import CoreBluetooth
import Foundation
import Network

/// What carries one connection's bytes: TCP over the network, or a Bluetooth channel. Everything happens on the queue given to `start`.
protocol LinkPipe: AnyObject, Sendable {
    /// `ended` is called when the other end is gone, or after `cancel`.
    func start(on queue: DispatchQueue, ended: @escaping @Sendable () -> Void)
    /// The next bytes to arrive, or nil when no more will. One call at a time: not asking slows the sender down.
    func receive(_ next: @escaping @Sendable (Data?) -> Void)
    /// `taken` is called once the bytes are off our hands.
    func send(_ data: Data, taken: (@Sendable () -> Void)?)
    /// Sends what is still queued, then closes.
    func finish()
    func cancel()
}

final class TCPPipe: LinkPipe, @unchecked Sendable {
    private let nw: NWConnection
    init(_ nw: NWConnection) { self.nw = nw }

    func start(on queue: DispatchQueue, ended: @escaping @Sendable () -> Void) {
        nw.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: ended()
            default: break
            }
        }
        nw.start(queue: queue)
    }
    func receive(_ next: @escaping @Sendable (Data?) -> Void) {
        nw.receive(minimumIncompleteLength: 1, maximumLength: LinkLimits.maxMessage + 4) { data, _, _, _ in
            // Bytes that come with the end are handed on; the next call finds the end again.
            next(data?.isEmpty == false ? data : nil)
        }
    }
    func send(_ data: Data, taken: (@Sendable () -> Void)?) {
        nw.send(content: data, completion: .contentProcessed { _ in taken?() })
    }
    func finish() {
        let nw = nw
        nw.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in nw.cancel() })
    }
    func cancel() { nw.cancel() }
}

/// Bluetooth only: one L2CAP channel a phone opened. The radio delivers it whole and in order.
final class ChannelPipe: NSObject, LinkPipe, StreamDelegate, @unchecked Sendable {
    /// Held: the streams end with it.
    private let channel: CBL2CAPChannel
    private var ended: (@Sendable () -> Void)?
    /// Who is asking for the next bytes. Nothing is read until someone does, which holds the phone back.
    private var next: (@Sendable (Data?) -> Void)?
    private var out = Data()
    private var taken: [@Sendable () -> Void] = []
    private var finishing = false, over = false

    init(_ channel: CBL2CAPChannel) { self.channel = channel }

    func start(on queue: DispatchQueue, ended: @escaping @Sendable () -> Void) {
        self.ended = ended
        for stream in [channel.inputStream, channel.outputStream] as [Stream] { stream.delegate = self }
        CFReadStreamSetDispatchQueue(channel.inputStream, queue)
        CFWriteStreamSetDispatchQueue(channel.outputStream, queue)
        channel.inputStream.open(); channel.outputStream.open()
    }

    func receive(_ next: @escaping @Sendable (Data?) -> Void) { self.next = next; read() }

    func send(_ data: Data, taken done: (@Sendable () -> Void)?) {
        guard !over else { return }
        out += data
        if let done { taken.append(done) }
        flush()
    }

    func finish() { finishing = true; flush() }

    func cancel() {
        guard !over else { return }
        over = true
        for stream in [channel.inputStream, channel.outputStream] as [Stream] { stream.delegate = nil; stream.close() }
        CFReadStreamSetDispatchQueue(channel.inputStream, nil)
        CFWriteStreamSetDispatchQueue(channel.outputStream, nil)
        read()
        let end = ended; ended = nil
        end?()
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        switch event {
        case .hasBytesAvailable: read()
        case .hasSpaceAvailable: flush()
        case .endEncountered, .errorOccurred: cancel()
        default: break
        }
    }

    private func read() {
        guard let ask = next else { return }
        if over { next = nil; ask(nil); return }
        guard channel.inputStream.hasBytesAvailable else { return }
        var bytes = [UInt8](repeating: 0, count: 8_192)
        let n = channel.inputStream.read(&bytes, maxLength: bytes.count)
        guard n > 0 else { return }
        next = nil
        ask(Data(bytes[0..<n]))
    }

    private func flush() {
        while !over, !out.isEmpty, channel.outputStream.hasSpaceAvailable {
            let n = out.withUnsafeBytes { channel.outputStream.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: min($0.count, 4_096)) }
            guard n > 0 else { break }
            out = Data(out.dropFirst(n))
        }
        guard out.isEmpty else { return }
        let done = taken; taken = []
        done.forEach { $0() }
        if finishing { cancel() }
    }
}

/// Bluetooth only: what goes over `pipe` is sealed with the pairing (`SealedLink`), and a phone that cannot prove it is paired is cut off.
final class SealedPipe: LinkPipe, @unchecked Sendable {
    private let pipe: any LinkPipe
    private var link: SealedLink
    init(_ pipe: any LinkPipe, link: SealedLink) { self.pipe = pipe; self.link = link }

    func start(on queue: DispatchQueue, ended: @escaping @Sendable () -> Void) { pipe.start(on: queue, ended: ended) }

    func receive(_ next: @escaping @Sendable (Data?) -> Void) {
        pipe.receive { [self] data in
            guard let data else { next(nil); return }
            do {
                let (plain, reply) = try link.receive(data)
                if let reply { pipe.send(reply, taken: nil) }
                if plain.isEmpty { receive(next) } else { next(plain) }
            } catch { pipe.cancel(); next(nil) }
        }
    }
    func send(_ data: Data, taken: (@Sendable () -> Void)?) {
        guard let sealed = try? link.seal(data) else { return }
        pipe.send(sealed, taken: taken)
    }
    func finish() { pipe.finish() }
    func cancel() { pipe.cancel() }
}
