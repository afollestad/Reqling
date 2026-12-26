import Foundation
import NIOCore
import NIOWebSocket

/// One open connection, from the 101 until it closes: a single loop owns its state and makes every write, so a pong, a
/// close echo, and the caller's messages never race each other onto the wire. A reader task, a forwarder of the
/// outbox's commands, the timers, and each write's end only feed it `Input`s.
///
/// The connection is held to the protocol as a browser holds it (RFC 6455): a frame a client must never get, text that
/// is not UTF-8, or a close code a server may not send closes it with 1002 or 1007, and the run ends in a `violation`.
/// What arrived before stays reported.
struct WebSocketSession: Sendable {
    let channel: NIOAsyncChannel<WebSocketFrame, WebSocketFrame>
    /// The channel under `channel`, closed directly when the server never finishes the close handshake.
    let underlying: any Channel
    let sink: WebSocketEventSink
    /// The interval at the start; `WebSocketCommand.keepalive` changes it.
    let keepalive: Duration?
    let closeTimeout: Duration
    let messageLimit: Int
    let sleep: @Sendable (Duration) async throws -> Void
    let now: @Sendable () -> Date

    /// Runs until the connection closes. `inputs` and `feed` are one stream, made by the caller so it can start the
    /// close handshake itself (`Input.command(.close)`) when it is cancelled.
    func run(outbox: WebSocketOutbox, inputs: AsyncStream<Input>, feed: AsyncStream<Input>.Continuation) async -> WebSocketEnd {
        do {
            return try await channel.executeThenClose { inbound, _ in
                await withTaskGroup(of: Void.self) { group -> WebSocketEnd in
                    let (handled, frameHandled) = AsyncStream.makeStream(of: Void.self)
                    group.addTask {
                        await Self.forward(inbound, to: feed, awaiting: handled)
                    }
                    group.addTask {
                        for await command in outbox.commands {
                            feed.yield(.command(command))
                        }
                    }
                    var loop = Loop(session: self, feed: feed)
                    loop.restartKeepalive()
                    var end: WebSocketEnd = .dropped("The connection closed without a close frame (1006).")
                    for await input in inputs {
                        await loop.handle(input, startCloseTimer: {
                            let (sleep, timeout) = (sleep, closeTimeout)
                            group.addTask {
                                if (try? await sleep(timeout)) != nil {
                                    feed.yield(.closeTimeout)
                                }
                            }
                        })
                        if case .frame = input {
                            frameHandled.yield()
                        }
                        if let finished = loop.finished {
                            end = finished
                            break
                        }
                    }
                    loop.stopKeepalive()
                    group.cancelAll()
                    return end
                }
            }
        } catch {
            return .dropped("The connection was lost: \(WebSocketExecutor.describe(error)) (1006).")
        }
    }
}

/// The session's state, changed only by `handle`, one input at a time.
private struct Loop {
    let session: WebSocketSession
    let feed: AsyncStream<WebSocketSession.Input>.Continuation
    /// Frames handed to the channel and not settled yet, and the bytes of every frame handed to it.
    var unsettled = 0
    var queuedBytes = 0
    /// Set once the connection has closed; `finished` once every frame has settled too.
    var end: WebSocketEnd?
    /// Counts message commands, numbering `WebSocketEvent.sent`.
    var messageIndex = 0
    /// The messages the connection closed on before they went out, noted together, since a script can queue thousands.
    var unsent: ClosedRange<Int>?
    /// The close frame, once queued; `closeWentOut` once it has left.
    var sentClose: (code: UInt16?, reason: String)?
    var closeWentOut = false
    var receivedClose: (code: UInt16?, reason: String)?
    var serverClosedFirst = false
    var violation: (code: UInt16, message: String)?
    var dropped: String?
    /// A pong hasn't gone out yet, and the newest ping since, which gets the next one.
    var isPongQueued = false
    var unansweredPing: [UInt8]?
    var outstandingPings: [UInt64: Date] = [:]
    var nextPingID: UInt64 = 1
    /// The keepalive ping waiting for any sign of life, which ends the connection when the next tick finds it waiting.
    var keepalivePing: UInt64?
    var trafficSinceTick = false
    /// `sentBytes()` at the last tick that found frames still waiting to go out.
    var sentBytesAtTick: Int?
    var keepalive: Duration?
    /// Ticks every `keepalive`. Unstructured, unlike the session's other inputs, so a change can cancel it at once
    /// rather than leave it asleep for the rest of the old interval.
    var keepaliveTimer: Task<Void, Never>?
    var keepaliveGeneration = 0

    init(session: WebSocketSession, feed: AsyncStream<WebSocketSession.Input>.Continuation) {
        self.session = session
        self.feed = feed
        keepalive = session.keepalive
    }

    /// The end, once the connection has closed and what became of every frame is reported.
    var finished: WebSocketEnd? {
        unsettled == 0 ? end : nil
    }

    mutating func handle(_ input: WebSocketSession.Input, startCloseTimer: () -> Void) async {
        switch input {
        case .settled(let outgoing, let wasWritten):
            unsettled -= 1
            if let outgoing, wasWritten {
                report(outgoing)
            } else if case .message(let index)? = outgoing {
                unsent = (unsent?.lowerBound ?? index)...index
            }
        case _ where end != nil:
            break
        case .command(let command):
            perform(command, startCloseTimer: startCloseTimer)
        case .frame(let frame):
            // A pong only answers a ping; counting it would make an idle connection's keepalive skip every other tick.
            if frame.opcode != .pong {
                trafficSinceTick = true
            }
            keepalivePing = nil
            receive(frame, startCloseTimer: startCloseTimer)
        case .keepaliveTick(let generation):
            if generation == keepaliveGeneration {
                await tick()
            }
        case .closeTimeout:
            let timeout = Self.describe(session.closeTimeout)
            let text = if !closeWentOut {
                "The close was still waiting to go out after \(timeout), so Reqling closed the connection."
            } else if receivedClose == nil {
                "The server didn't answer the close in \(timeout), so Reqling closed the connection."
            } else {
                "The server didn't close the connection after the close handshake, so Reqling did."
            }
            session.sink.control(.note(text))
            session.underlying.close(promise: nil)
        case .inboundEnded(let error):
            end = ended(error)
            // A broken frame leaves the connection open, and a server that isn't reading would keep frames waiting.
            session.underlying.close(promise: nil)
        }
        if finished != nil, let unsent {
            let (first, last) = (unsent.lowerBound + 1, unsent.upperBound + 1)
            let messages = first == last ? "Message \(first) wasn't" : "Messages \(first)–\(last) weren't"
            session.sink.control(.note("\(messages) sent: the connection closed first."))
        }
    }

    private mutating func report(_ outgoing: WebSocketSession.Outgoing) {
        switch outgoing {
        case .message(let index):
            trafficSinceTick = true
            session.sink.sent(index: index)
        case .ping(let id):
            outstandingPings[id] = session.now()
            // As with pongs, counting a keepalive's own ping would skip every other tick.
            if id != keepalivePing {
                trafficSinceTick = true
            }
            session.sink.control(.pingSent(id: id))
        case .pong:
            isPongQueued = false
            if let unansweredPing {
                answer(ping: unansweredPing)
            }
        case .close(let code, let reason):
            closeWentOut = true
            session.sink.control(.closeSent(code: code, reason: reason))
        }
    }

    private mutating func perform(_ command: WebSocketCommand, startCloseTimer: () -> Void) {
        switch command {
        case .message(let format, let bytes):
            let index = messageIndex
            messageIndex += 1
            guard sentClose == nil else {
                session.sink.control(.note("Message \(index + 1) wasn't sent: the connection is closing."))
                return
            }
            guard bytes.count <= session.messageLimit else {
                session.sink.control(.note("Message \(index + 1) is larger than \(Self.size(session.messageLimit)), so it wasn't sent."))
                return
            }
            write(Self.frame(format == .text ? .text : .binary, bytes), reporting: .message(index: index))
        case .ping:
            guard sentClose == nil else {
                return
            }
            ping()
        case .keepalive(let interval):
            guard sentClose == nil, interval != keepalive else {
                return
            }
            keepalive = interval
            restartKeepalive()
            session.sink.control(.note(interval.map { "Keepalive now pings after \(Self.describe($0)) of silence." } ?? "Keepalive turned off."))
        case .close(let code, let reason):
            close(code: code, reason: reason, startCloseTimer: startCloseTimer)
        }
    }

    /// Starts `keepalive`'s interval over, so the first ping at a new one waits a whole quiet interval from now. A
    /// keepalive ping still unanswered stays due: the new timer's first tick ends the connection if nothing has come
    /// back by then, unless the keepalive was turned off.
    mutating func restartKeepalive() {
        stopKeepalive()
        trafficSinceTick = false
        sentBytesAtTick = nil
        guard let keepalive else {
            keepalivePing = nil
            return
        }
        let (sleep, feed, generation) = (session.sleep, feed, keepaliveGeneration)
        keepaliveTimer = Task {
            while (try? await sleep(keepalive)) != nil {
                feed.yield(.keepaliveTick(generation: generation))
            }
        }
    }

    mutating func stopKeepalive() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        keepaliveGeneration += 1
    }

    private mutating func receive(_ frame: WebSocketFrame, startCloseTimer: () -> Void) {
        guard receivedClose == nil else {
            // Nothing may follow a close frame; whatever does is ignored, as browsers do.
            return
        }
        if violation != nil, frame.opcode != .connectionClose {
            return
        }
        if frame.maskKey != nil {
            return violate(1002, "The server masked a frame, which only clients may do.", startCloseTimer: startCloseTimer)
        }
        if frame.rsv1 || frame.rsv2 || frame.rsv3 {
            return violate(1002, "The server set a reserved bit, but no extension was agreed.", startCloseTimer: startCloseTimer)
        }
        let bytes = Array(frame.data.readableBytesView)
        switch frame.opcode {
        case .text:
            session.sink.received(.text, bytes)
            if String(validating: bytes, as: UTF8.self) == nil {
                violate(1007, "A text message wasn't valid UTF-8.", startCloseTimer: startCloseTimer)
            }
        case .binary:
            session.sink.received(.binary, bytes)
        case .ping:
            session.sink.control(.serverPinged)
            answer(ping: bytes)
        case .pong:
            pong(bytes)
        case .connectionClose:
            serverClosed(bytes, startCloseTimer: startCloseTimer)
        default:
            let opcode = String(UInt8(webSocketOpcode: frame.opcode), radix: 16, uppercase: true)
            violate(1002, "The server sent a frame with opcode 0x\(opcode), which WebSockets don't define.", startCloseTimer: startCloseTimer)
        }
    }

    private mutating func ping() {
        let id = nextPingID
        nextPingID += 1
        write(Self.frame(.ping, Self.payload(for: id)), reporting: .ping(id: id))
    }

    /// Answers only the newest ping while an earlier answer waits to go out, as RFC 6455 §5.5.3 allows: a server that
    /// pings without reading would queue pongs without end.
    private mutating func answer(ping bytes: [UInt8]) {
        guard !isPongQueued else {
            unansweredPing = bytes
            return
        }
        unansweredPing = nil
        guard sentClose == nil else {
            return
        }
        isPongQueued = true
        write(Self.frame(.pong, bytes), reporting: .pong)
    }

    private mutating func pong(_ bytes: [UInt8]) {
        guard bytes.count == 8 else {
            session.sink.control(.pong(id: nil, roundTrip: nil))
            return
        }
        let id = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard let sentAt = outstandingPings.removeValue(forKey: id) else {
            session.sink.control(.pong(id: nil, roundTrip: nil))
            return
        }
        session.sink.control(.pong(id: id, roundTrip: max(0, session.now().timeIntervalSince(sentAt))))
    }

    /// Records the server's close frame and answers it, echoing its code (none for none) unless it broke the rules.
    private mutating func serverClosed(_ bytes: [UInt8], startCloseTimer: () -> Void) {
        var code: UInt16?
        var reason = ""
        var problem: (code: UInt16, message: String)?
        if bytes.count == 1 {
            problem = (1002, "The server's close frame was malformed.")
        } else if bytes.count >= 2 {
            let received = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
            code = received
            if let text = String(validating: bytes[2...], as: UTF8.self) {
                reason = text
            } else {
                problem = (1007, "The server's close reason wasn't valid UTF-8.")
            }
            if !Self.serverMaySend(received) {
                problem = (1002, "The server closed with code \(received), which servers may not send.")
            }
        }
        receivedClose = (code, reason)
        session.sink.control(.closeReceived(code: code, reason: reason))
        if let problem, violation == nil {
            violation = problem
        }
        guard sentClose == nil else {
            return
        }
        serverClosedFirst = true
        let answer = problem?.code ?? code
        close(code: answer, reason: "", startCloseTimer: startCloseTimer)
    }

    /// Closes as a browser would when the server breaks the protocol.
    private mutating func violate(_ code: UInt16, _ message: String, startCloseTimer: () -> Void) {
        if violation == nil {
            violation = (code, message)
        }
        close(code: code, reason: "", startCloseTimer: startCloseTimer)
    }

    /// Sends one close frame, the first only, and gives the server `closeTimeout` from now to finish closing, even if
    /// the frame still waits behind others.
    private mutating func close(code: UInt16?, reason: String, startCloseTimer: () -> Void) {
        guard sentClose == nil else {
            return
        }
        let reason = reason.prefix(utf8Count: 123)
        sentClose = (code, reason)
        var payload: [UInt8] = []
        if let code {
            payload = [UInt8(code >> 8), UInt8(code & 0xFF)] + Array(reason.utf8)
        }
        write(Self.frame(.connectionClose, payload), reporting: .close(code: code, reason: reason))
        startCloseTimer()
    }

    private mutating func tick() async {
        let (hadTraffic, sentBefore) = (trafficSinceTick, sentBytesAtTick)
        (trafficSinceTick, sentBytesAtTick) = (false, nil)
        if let id = keepalivePing {
            session.sink.control(.note("Ping \(id) got no answer before the next keepalive was due."))
            return drop("Keepalive ping \(id) got no answer, so the connection counts as lost (1006).")
        }
        guard !hadTraffic, sentClose == nil, let keepalive else {
            return
        }
        guard unsettled > 0 else {
            keepalivePing = nextPingID
            return ping()
        }
        // A ping would wait behind the frames still going out, so a slow upload would look like a lost connection.
        let sent = await sentBytes()
        guard let sentBefore, sent <= sentBefore else {
            sentBytesAtTick = sent
            return
        }
        drop("Nothing could be sent for \(Self.describe(keepalive)), so the connection counts as lost (1006).")
    }

    private mutating func drop(_ message: String) {
        dropped = message
        stopKeepalive()
        session.underlying.close(promise: nil)
    }

    /// How much of `queuedBytes` has gone out, less the framing of what still waits.
    private func sentBytes() async -> Int {
        let waiting = try? await session.underlying.getOption(.bufferedWritableBytes).get()
        return queuedBytes - Int(waiting ?? 0)
    }

    /// The decoder and the aggregator report a broken frame as an error, which ends the inbound stream; the close
    /// they call for is sent here. NIO's `WebSocketProtocolErrorHandler` would send it itself, but its close can
    /// finish the stream before the error reaches it, losing why.
    private mutating func ended(_ error: (any Error)?) -> WebSocketEnd {
        if let error, let broken = decodingViolation(error), violation == nil {
            violation = broken
            if sentClose == nil {
                write(Self.frame(.connectionClose, [UInt8(broken.code >> 8), UInt8(broken.code & 0xFF)]))
            }
        }
        if let violation {
            return .violation(code: violation.code, message: violation.message)
        }
        if let dropped {
            return .dropped(dropped)
        }
        if serverClosedFirst, let receivedClose {
            return .closed(code: receivedClose.code, reason: receivedClose.reason, byServer: true)
        }
        if let sentClose {
            return .closed(code: sentClose.code, reason: sentClose.reason, byServer: false)
        }
        guard let error else {
            return .dropped("The server closed the connection without a close frame (1006).")
        }
        return .dropped("The connection was lost: \(WebSocketExecutor.describe(error)) (1006).")
    }

    /// The violation behind a decoding error, or `nil` for an error of the connection itself.
    private func decodingViolation(_ error: any Error) -> (code: UInt16, message: String)? {
        let limit = Self.size(session.messageLimit)
        switch error {
        case NIOWebSocketError.invalidFrameLength:
            return (1009, "The server sent a frame larger than \(limit).")
        case NIOWebSocketError.fragmentedControlFrame:
            return (1002, "The server fragmented a control frame.")
        case NIOWebSocketError.multiByteControlFrameLength:
            return (1002, "The server sent a control frame longer than 125 bytes.")
        case NIOWebSocketFrameAggregator.Error.accumulatedFrameSizeIsTooLarge:
            return (1009, "The server sent a message larger than \(limit).")
        case is NIOWebSocketFrameAggregator.Error:
            return (1002, "The server broke the rules for fragmenting a message.")
        default:
            return nil
        }
    }

    /// Hands `frame` to the channel without waiting for it to go out, since a server that stops reading would hold up
    /// every other input. The callback is in place before the write, or the server's answer could come before `settled`.
    private mutating func write(_ frame: WebSocketFrame, reporting outgoing: WebSocketSession.Outgoing? = nil) {
        unsettled += 1
        queuedBytes += frame.data.readableBytes
        let (feed, written) = (feed, session.underlying.eventLoop.makePromise(of: Void.self))
        written.futureResult.whenComplete { result in
            feed.yield(.settled(outgoing, wasWritten: (try? result.get()) != nil))
        }
        session.underlying.writeAndFlush(frame, promise: written)
    }

    /// A client frame, masked with a fresh key as RFC 6455 requires of every frame a client sends.
    private static func frame(_ opcode: WebSocketOpcode, _ bytes: [UInt8]) -> WebSocketFrame {
        WebSocketFrame(fin: true, opcode: opcode, maskKey: .random(), data: ByteBuffer(bytes: bytes))
    }

    /// A ping's counter, big-endian, so its pong can be matched.
    private static func payload(for id: UInt64) -> [UInt8] {
        (0..<8).reversed().map { UInt8(truncatingIfNeeded: id >> (UInt64($0) * 8)) }
    }

    /// The codes RFC 6455 §7.4 lets a server send: the defined ones bar 1004–1006 (reserved, or never on the wire) and
    /// 1015 (TLS failure), plus the ranges for libraries (3000–3999) and applications (4000–4999).
    static func serverMaySend(_ code: UInt16) -> Bool {
        switch code {
        case 1000...1003, 1007...1014, 3000...4999: true
        default: false
        }
    }

    /// As the timeline shows sizes (`ByteCountFormatter`, binary units).
    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }

    private static func describe(_ duration: Duration) -> String {
        let milliseconds = Int(duration / .milliseconds(1))
        return milliseconds >= 1_000 ? String(format: "%g s", Double(milliseconds) / 1_000) : "\(milliseconds) ms"
    }
}
