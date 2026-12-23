import Foundation
import Network
import os

// The thin shell around `LinkSession`: a TCP listener with Bonjour, and one connection object per phone, over TCP or a Bluetooth channel
// (`LinkPipe`), with its own high-priority serial queue. Bytes in go to the frame
// decoder and from there to the session; live frames reach `LiveInk.receive` from this queue
// without a hop through the main thread. Datagrams of the second path go from the datagram queue
// straight to the live ink inbox. No protocol decisions are made here.

package final class LinkConnection: @unchecked Sendable {
    package let queue: DispatchQueue
    private let pipe: any LinkPipe
    private var decoder = LinkFrameDecoder()
    private var timer: DispatchSourceTimer?
    private var closing = false
    /// Set before `start()`; let go once the connection is over. Its closures hold this connection, so while it is set neither
    /// is freed.
    var session: LinkSession?
    /// Called once when the connection is over (peer closed, failed or cancelled).
    var onEnded: (@Sendable () -> Void)?

    init(_ pipe: any LinkPipe, label: String) {
        self.pipe = pipe
        queue = DispatchQueue(label: "dev.syncr.mac.link.\(label)", qos: .userInteractive)
    }

    func start() {
        pipe.start(on: queue) { [weak self] in self?.ended() }
        session?.start(atNs: monotonicNs())
        let t = DispatchSource.makeTimerSource(queue: queue)
        let pass = Double(LinkLimits.timings.watchPassMs) / 1000
        t.schedule(deadline: .now() + pass, repeating: pass)
        t.setEventHandler { [weak self] in self?.session?.tick(atNs: monotonicNs()) }
        t.resume()
        timer = t
        receiveLoop()
    }

    private func receiveLoop() {
        pipe.receive { [weak self] data in
            guard let self, !self.closing, let session = self.session else { return }
            guard let data else { self.ended(); return }
            PenProbe.stall("read")
            // Any byte is life, even a piece of a message still arriving. A trackpad packet's age starts at this read.
            let readNs = monotonicNs()
            session.pointerReadNs = readNs
            session.noteInbound(at: readNs)
            self.decoder.append(data)
            do {
                while let frame = try self.decoder.next() {
                    let skipped = self.decoder.takeSkipped()
                    if skipped > 0 { session.noteSkippedEntries(skipped) }
                    session.receive(frame, at: monotonicNs())
                    if self.closing { return }
                }
            } catch {
                session.protocolError(error)
                return
            }
            self.receiveWhenDiskCatchesUp()
        }
    }

    /// A slow disk is behind on an incoming file: stop reading (the pipe slows the phone down) until it catches up.
    private func receiveWhenDiskCatchesUp() {
        guard !closing, let session else { return }
        if session.fileBacklog > LinkSession.maxFileBacklog {
            queue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in self?.receiveWhenDiskCatchesUp() }
            return
        }
        receiveLoop()
    }

    /// Queued behind everything already sent, so a final `bye` goes out first.
    package func send(_ framed: Data) {
        guard !closing else { return }
        pipe.send(framed, taken: nil)
    }

    /// A file chunk: `done` runs on the connection's queue once the socket has taken it, so the next control or preview
    /// message queues behind at most one chunk.
    func sendBulk(_ framed: Data, done: @escaping @Sendable () -> Void) {
        guard !closing else { return }
        pipe.send(framed) { [queue] in queue.async { done() } }
    }

    package func close() {
        guard !closing else { return }
        closing = true
        timer?.cancel(); timer = nil
        pipe.finish()
        // A peer that never reads must not keep the pipe forever.
        queue.asyncAfter(deadline: .now() + 2) { [pipe] in pipe.cancel() }
    }

    private func ended() {
        closing = true
        timer?.cancel(); timer = nil
        // A connection the peer closed must still be cancelled: the listener's connection limit counts it until then.
        pipe.cancel()
        let report = onEnded, over = session
        onEnded = nil; session = nil
        report?()
        over?.connectionClosed()
    }
}

package final class LinkServer: @unchecked Sendable {
    package struct Config: Sendable {
        /// nil: any free port.
        var port: UInt16?
        /// Bind to the loopback interface only (checks). The app binds per the contract: any interface.
        var loopbackOnly = false
        var advertise = true
        var macName: String
        var macId: String

        package init(port: UInt16?, loopbackOnly: Bool = false, advertise: Bool = true, macName: String, macId: String) {
            self.port = port; self.loopbackOnly = loopbackOnly; self.advertise = advertise; self.macName = macName; self.macId = macId
        }
    }

    private let config: Config
    private let queue = DispatchQueue(label: "dev.syncr.mac.link.listener", qos: .userInitiated)
    private var listener: NWListener?
    private var counter = 0
    /// Open connections; the listener's own limit is not released reliably, so this one is (16 at most).
    private let live = OSAllocatedUnfairLock(initialState: 0)
    /// On the listener queue.
    private var unproven = ChannelPlaces()
    /// Called on the listener queue with the port once it is listening.
    package var onListening: (@Sendable (UInt16) -> Void)?
    var onFailed: (@Sendable (String) -> Void)?
    /// Builds the session for a new connection (on the connection's queue), `bluetooth` when that is all it has. The connection is started
    /// afterwards.
    package var makeSession: (@Sendable (LinkConnection, _ bluetooth: Bool) -> LinkSession)?

    // The datagram path for preview frames: the same port number over UDP. Each datagram starts with a session's key.
    private var datagrams: NWListener?
    private let udpQueue = DispatchQueue(label: "dev.syncr.mac.link.udp", qos: .userInteractive)
    private var flows: [NWConnection] = []
    private let routes = OSAllocatedUnfairLock(initialState: [UInt64: @Sendable (Data, UInt64) -> Void]())
    private let udpReady = OSAllocatedUnfairLock(initialState: UInt16?.none)
    /// The UDP port, once it is listening; nil when it could not be opened (the link then runs as before).
    var udpPort: UInt16? { udpReady.withLock { $0 } }

    package init(config: Config) { self.config = config }

    package func start() throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        if config.loopbackOnly { params.requiredInterfaceType = .loopback }
        let listener: NWListener
        if let port = config.port, let p = NWEndpoint.Port(rawValue: port) { listener = try NWListener(using: params, on: p) }
        else { listener = try NWListener(using: params) }
        if config.advertise {
            listener.service = NWListener.Service(name: config.macName, type: "_syncr._tcp", domain: nil,
                                                  txtRecord: NWTXTRecord(["v": "1", "name": config.macName, "id": config.macId]))
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                if let p = listener?.port?.rawValue { self?.startDatagrams(on: p); self?.onListening?(p) }
            case .failed(let error): self?.onFailed?(error.localizedDescription)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] nw in if let self { self.take(TCPPipe(nw)) } else { nw.cancel() } }
        self.listener = listener
        listener.start(queue: queue)
    }

    /// A phone came by a Bluetooth channel (Bluetooth only); `tokens`: the pairings it may hold. Any thread.
    func accept(_ pipe: any LinkPipe, tokens: @escaping () -> [String]) {
        queue.async { [self] in
            let place = UUID()
            let sealed = SealedPipe(pipe, link: SealedLink(tokens: tokens)) { [weak self] in self?.queue.async { self?.unproven.free(place) } }
            guard let connection = take(sealed, bluetooth: true) else { return }
            unproven.take(place, device: pipe.device) { connection.queue.async { sealed.cutUnproven() } }
        }
    }

    /// On the listener queue: a session of its own for a new connection, nil when there are too many.
    @discardableResult private func take(_ pipe: any LinkPipe, bluetooth: Bool = false) -> LinkConnection? {
        guard let make = makeSession, live.withLock({ $0 < 16 }) else { pipe.cancel(); return nil }
        live.withLock { $0 += 1 }
        counter += 1
        let connection = LinkConnection(pipe, label: "\(counter)")
        let routes = routes
        let key = OSAllocatedUnfairLock(initialState: UInt64(0))
        connection.onEnded = { [live] in
            live.withLock { $0 -= 1 }
            let k = key.withLock { $0 }
            if k != 0 { routes.withLock { $0[k] = nil } }
        }
        connection.queue.async {
            let session = make(connection, bluetooth)
            connection.session = session
            let k = session.config.udpKey
            if k != 0, session.config.udpPort != nil {
                key.withLock { $0 = k }
                // No hop to the connection's queue: the datagram goes to the live ink inbox from here.
                routes.withLock { $0[k] = { [weak session] datagram, ns in session?.receiveDatagram(datagram, at: ns) } }
            }
            connection.start()
        }
        return connection
    }

    /// A failure here only means there is no second path. `datagrams` and `flows` belong to `udpQueue`.
    private func startDatagrams(on port: UInt16) { udpQueue.async { [self] in openDatagrams(on: port) } }

    private func openDatagrams(on port: UInt16) {
        guard datagrams == nil, let p = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.serviceClass = .interactiveVideo
        if config.loopbackOnly { params.requiredInterfaceType = .loopback }
        guard let listener = try? NWListener(using: params, on: p) else { return }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.udpReady.withLock { $0 = port }
            case .failed, .cancelled: self?.udpReady.withLock { $0 = nil }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] flow in
            guard let self else { flow.cancel(); return }
            // One flow per phone address and port; a reconnecting phone starts another. Keep the newest few.
            self.flows.append(flow)
            while self.flows.count > 8 { self.flows.removeFirst().cancel() }
            flow.start(queue: self.udpQueue)
            self.receive(on: flow)
        }
        datagrams = listener
        listener.start(queue: udpQueue)
    }

    private func receive(on flow: NWConnection) {
        flow.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { flow.cancel(); return }
            if let data, data.count > 8, data.count <= 1500 {
                let key = data.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                let handler = self.routes.withLock { $0[key] }
                handler?(data, monotonicNs())
            }
            self.receive(on: flow)
        }
    }

    package func stop() {
        listener?.cancel(); listener = nil
        udpQueue.async { [self] in
            datagrams?.cancel(); datagrams = nil
            flows.forEach { $0.cancel() }; flows = []
        }
        udpReady.withLock { $0 = nil }
    }
}
