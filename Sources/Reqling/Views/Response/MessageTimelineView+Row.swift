import ReqlingKit
import SwiftUI

/// One message, event, or note: what it is, when (since the run started), its size, and its text, JSON highlighted. One
/// too long to show whole opens in a sheet. Equatable on its entry, so a growing timeline re-renders only the rows it adds.
struct MessageTimelineRow: View, Equatable {
    let entry: MessageTimelineEntry
    let onOpen: () -> Void
    @Environment(\.appAccent) private var accent

    var body: some View {
        let item = entry.item
        if case .note = item.header {
            Label {
                HStack(spacing: 8) {
                    Text(item.text)
                    Text("+\(ResponseStatusBar.duration(item.offset))")
                        .monospacedDigit()
                }
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        } else {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(isSent ? Color(nsColor: accent) : GRPCBadge.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    MessageTimelineRowHeader(item: item)
                    Text(highlighted)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: AppMetrics.inputCornerRadius, style: .continuous)
                                .fill(Color(nsColor: .textBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: AppMetrics.inputCornerRadius, style: .continuous)
                                .strokeBorder(Color(nsColor: .separatorColor))
                        )
                        .accessibilityLabel(item.accessibilityLabel)
                        .accessibilityValue(entry.text)
                    if entry.isCut {
                        HStack(spacing: 8) {
                            Text("Only its start is shown.")
                                .foregroundStyle(.secondary)
                            Button("Show All…", action: onOpen)
                                .accessibilityLabel("Show all of this \(item.noun)")
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    /// Compares the entry, which is everything the row renders; `onOpen` captures only it, the app's model, and whether
    /// history shortened the run, which is fixed for the run the timeline is keyed by.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry == rhs.entry
    }

    private var isSent: Bool {
        entry.item.header.direction == .sent
    }

    /// A ping, pong, or close frame takes a smaller glyph than a message: it carries no payload worth reading.
    private var symbol: String {
        if case .control = entry.item.header {
            return isSent ? "arrow.up.circle" : "arrow.down.circle"
        }
        return isSent ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
    }

    /// The JSON in the editor's syntax colors, which are dynamic, so a row follows an appearance change unrebuilt.
    private var highlighted: AttributedString {
        var text = AttributedString(entry.text)
        for token in entry.tokens {
            if let range = Range(token.range, in: text) {
                text[range].foregroundColor = Color(nsColor: SyntaxPalette.color(for: token.role))
            }
        }
        return text
    }
}

/// A row's caption: its title, an event's ID, when it arrived, its size, and fields a message's schema lacks.
private struct MessageTimelineRowHeader: View {
    let item: TimelineItem

    var body: some View {
        HStack(spacing: 8) {
            Text(item.title)
                .font(.callout.weight(.semibold))
            if case .event(_, let id?) = item.header {
                Text("id \(TimelineItem.caption(id))")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Text("+\(ResponseStatusBar.duration(item.offset))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .help(origin)
            if !isControl {
                Text(ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .binary))
                    .foregroundStyle(.secondary)
            }
            if case .grpc(_, let unknownFieldCount) = item.header, unknownFieldCount > 0 {
                Label(
                    unknownFieldCount == 1 ? "1 unknown field" : "\(unknownFieldCount) unknown fields",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
                .help("The schema doesn't define these fields, so the JSON leaves them out. The schema may be older than the server's.")
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    private var origin: String {
        switch item.header {
        case .grpc, .note: MessageTimelineKind.call.origin
        case .event: MessageTimelineKind.stream.origin
        case .webSocket, .control: MessageTimelineKind.connection.origin
        }
    }

    private var isControl: Bool {
        if case .control = item.header {
            return true
        }
        return false
    }
}

/// A message or event too long for its row, whole, in a viewer that lays out only what it shows.
struct TimelineItemSheet: View {
    let item: TimelineItem
    let isCacheShortened: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var document: TextDocument?
    @State private var search = BodySearchModel()

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                MessageTimelineRowHeader(item: item)
                MessageTimelineNotes(failure: nil, notes: isCacheShortened ? [MessageTimelineNotes.shortened] : [])
                if let document {
                    CodeViewerPane(document: document, search: search, accessibilityLabel: item.accessibilityLabel)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(AppMetrics.paneInset)
            SheetFooter(cancelTitle: nil, onCancel: {}, onPrimary: { dismiss() })
        }
        .frame(width: 760, height: 560)
        .task {
            document = await Self.document(for: item)
        }
    }

    /// Off the main actor: it reads the whole message.
    @concurrent
    nonisolated private static func document(for item: TimelineItem) async -> TextDocument {
        TextDocument(text: item.text, language: item.isJSON ? .json : .plainText)
    }
}

extension TimelineItem {
    /// A message's direction (and a WebSocket's format), an event's type, or a control frame's direction.
    var title: String {
        switch header {
        case .grpc(let direction, _): direction == .sent ? "Sent" : "Received"
        case .event(let type, _): Self.caption(type)
        case .webSocket(let direction, let format, let isBase64):
            "\(direction == .sent ? "Sent" : "Received") \(format == .binary ? "binary" : "text")\(isBase64 ? ", base64" : "")"
        case .control(let direction): direction == .sent ? "Sent" : "Received"
        case .note: ""
        }
    }

    var accessibilityLabel: String {
        "\(title) \(noun)"
    }

    var noun: String {
        switch header {
        case .event: "event"
        case .control: "frame"
        case .grpc, .webSocket, .note: "message"
        }
    }

    /// An event's type or ID as a caption shows it, since a server may send one of any length: whole at the few hundred
    /// bytes a stream resuming from several places sends.
    static func caption(_ text: String) -> String {
        text.utf8.count > 2000 ? text.prefix(utf8Count: 2000) + "…" : text
    }
}
