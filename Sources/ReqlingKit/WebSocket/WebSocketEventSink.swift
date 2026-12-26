import Foundation

/// Where a connection's events go: messages bounded by `LiveEventBuffer`'s budget, everything else always kept, but for
/// what a server can send without end, of which only the latest waits.
struct WebSocketEventSink: Sendable {
    let buffer: LiveEventBuffer<WebSocketEvent>
    let now: @Sendable () -> Date

    func sent(index: Int) {
        let date = now()
        buffer.appendMessage(bytes: 0, isSent: true) { _ in .sent(index: index, timestamp: date) }
    }

    func received(_ format: WebSocketMessageFormat, _ bytes: [UInt8]) {
        let date = now()
        buffer.appendMessage(bytes: bytes.count, isSent: false) { _ in .received(format, bytes, timestamp: date) }
    }

    func control(_ event: WebSocketControlEvent) {
        let queued = WebSocketEvent.control(event, timestamp: now())
        switch event {
        case .serverPinged:
            buffer.appendControl(queued) { if case .control(.serverPinged, _) = $0 { true } else { false } }
        case .pong(id: nil, _):
            buffer.appendControl(queued) { if case .control(.pong(id: nil, _), _) = $0 { true } else { false } }
        default:
            buffer.appendControl(queued)
        }
    }
}
