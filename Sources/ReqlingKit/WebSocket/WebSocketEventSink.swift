import Foundation

/// Where a connection's events go: messages bounded by `LiveEventBuffer`'s budget, everything else always kept.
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
        buffer.appendControl(.control(event, timestamp: now()))
    }
}
