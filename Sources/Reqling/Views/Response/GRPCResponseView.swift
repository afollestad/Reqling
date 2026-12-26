import ReqlingKit
import SwiftUI

/// The selected gRPC request's latest call, live while it streams, the past run picked in its history, or two runs
/// compared.
struct GRPCResponseView: View {
    @Bindable var response: GRPCResponseViewModel
    let model: AppModel

    var body: some View {
        let history = response.history
        // One root whichever shows, as in `ResponseView`.
        VStack(spacing: 0) {
            if let pair = history.comparing {
                RunComparisonView(history: history, pair: pair)
            } else {
                callView(history)
            }
        }
    }

    private func callView(_ history: RunHistoryViewModel) -> some View {
        let exchange = response.exchange
        return VStack(spacing: 0) {
            GRPCResponseStatusBar(exchange: exchange, isSending: response.isSending, scripts: response.scripts)
            PinnedRunBar(history: history)
            if response.scripts?.isUntrusted == true {
                ScriptsOffNotice(projectID: response.projectID, model: model)
            }
            Divider()
            content(exchange)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: history.pinnedRunID) {
            await history.loadPinned()
        }
    }

    @ViewBuilder
    private func content(_ exchange: RequestExchange?) -> some View {
        if let failure = exchange?.failure {
            ResponseFailureView(failure: failure, scripts: response.scripts)
        } else if let call = exchange?.grpc {
            VStack(alignment: .leading, spacing: AppMetrics.sectionTabsSpacing) {
                GRPCResponseSectionBar(response: response)
                GRPCResponseTabContent(response: response, call: call, model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, AppMetrics.detailPaneInset)
            .padding(.vertical, AppMetrics.paneInset)
        } else if let status = response.history.pinnedStatus {
            PinnedRunPlaceholder(status: status, history: response.history)
        } else if response.isSending {
            ProgressView("Connecting…")
        } else {
            ContentUnavailableView("No Response Yet", systemImage: "paperplane", description: Text("Send the request to see its messages here."))
        }
    }
}

/// The status by name, or Streaming… while the call is open, then its time and how many messages crossed each way.
private struct GRPCResponseStatusBar: View {
    let exchange: RequestExchange?
    let isSending: Bool
    let scripts: ScriptReportPresentation?

    var body: some View {
        HStack(spacing: 12) {
            if let call = exchange?.grpc {
                if let status = call.status {
                    GRPCStatusBadge(status: status)
                } else {
                    Label("Streaming…", systemImage: "dot.radiowaves.left.and.right")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(GRPCBadge.color)
                }
                ResponseMetric(label: "Time", value: ResponseStatusBar.duration(call.duration))
                // Totals, omitted messages included; the timeline says which it leaves out and why.
                ResponseMetric(label: "Sent", value: "\(call.sentCount)")
                ResponseMetric(label: "Received", value: "\(call.receivedCount)")
                if call.trimmedEventCount > 0 {
                    ResponseMetric(label: "Earlier", value: "\(call.trimmedEventCount)")
                        .help("Older messages not kept; a call keeps its newest \(GRPCCallRecord.eventLimit), or as many as fit its size limit")
                }
            } else if exchange?.failure != nil {
                Label("Failed", systemImage: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
            } else {
                Text("Response")
                    .font(.headline)
            }
            if let scripts {
                ResponseTestsMetric(scripts: scripts, gotResponse: exchange?.failure == nil)
            }
            Spacer()
            if isSending {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Sending")
            }
            if let environment = exchange?.environmentName {
                ResponseEnvironmentLabel(name: environment)
            }
        }
        .padding(.horizontal, AppMetrics.detailPaneInset)
        .padding(.vertical, 8)
    }
}

/// The section tabs; on Messages, the Tree and Text picker and the tree's Expand All and Collapse All share their
/// row when it has room, or take one of their own below it.
private struct GRPCResponseSectionBar: View {
    @Bindable var response: GRPCResponseViewModel

    var body: some View {
        if response.shownTab == .messages {
            WidthAdaptive {
                HStack(spacing: 12) {
                    tabs
                    Spacer(minLength: 0)
                    controls
                }
            } fallback: {
                VStack(alignment: .leading, spacing: 8) {
                    tabs
                    controls
                }
            }
        } else {
            tabs
        }
    }

    private var tabs: some View {
        let testsTitle = response.scripts?.tabTitle ?? GRPCResponseTab.tests.rawValue
        return SectionPicker("Response section", selection: $response.shownTab, options: response.visibleTabs) { tab in
            tab == .tests ? testsTitle : tab.rawValue
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            SectionPicker("Format", selection: $response.messagesMode, options: MessageTimelineMode.allCases, label: \.rawValue)
            if response.messagesMode == .tree {
                BodyTreeControls(controller: response.treeController)
            }
        }
    }
}

private struct GRPCResponseTabContent: View {
    let response: GRPCResponseViewModel
    let call: GRPCCallRecord
    let model: AppModel

    var body: some View {
        switch response.shownTab {
        case .messages:
            let isCacheShortened = response.exchange?.isBodyTruncated == true
            let notes = MessageTimelineView.notes(
                trimmedCount: call.trimmedEventCount,
                droppedCount: call.droppedEventCount,
                isCacheShortened: isCacheShortened,
                kind: .call
            )
            // A failed call's status message; an OK status says nothing more.
            let failure = call.status.flatMap { $0.isOK ? nil : $0.message }
            let end = MessageTimelineEnd(
                isOpen: call.status == nil,
                isEmpty: call.events.isEmpty,
                kind: .call,
                ending: call.events.isEmpty ? "No messages crossed the wire." : nil
            )
            if response.messagesMode == .tree, let tree = response.messageTree {
                MessageTimelineTreeView(
                    structure: tree,
                    failure: failure,
                    notes: notes,
                    end: end,
                    search: response.search,
                    controller: response.treeController,
                    accessibilityLabel: "Messages"
                )
            } else {
                MessageTimelineView(entries: response.timeline, failure: failure, notes: notes, end: end) {
                    model.present(.timelineItem($0, isCacheShortened: isCacheShortened))
                }
                    .id(response.exchange?.id)
            }
        case .metadata:
            GRPCMetadataView(initial: call.initialMetadata, trailers: call.trailers, isOpen: call.status == nil)
        case .request:
            GRPCCallRequestView(call: call)
        case .tests:
            if let scripts = response.scripts {
                ScriptReportView(scripts: scripts)
            }
        }
    }
}

/// Initial metadata as the server sent it, and the trailers that ended the call.
private struct GRPCMetadataView: View {
    let initial: [KeyValuePair]
    let trailers: [KeyValuePair]
    let isOpen: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                section("Initial metadata", rows: initial, empty: isOpen ? "Not received yet." : "None.")
                section("Trailers", rows: trailers, empty: isOpen ? "Received when the call ends." : "None.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section(_ title: String, rows: [KeyValuePair], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            if rows.isEmpty {
                Text(empty)
                    .foregroundStyle(.secondary)
            } else {
                HeaderGrid(headers: rows)
            }
        }
    }
}

/// What the call was sent to, with secrets masked.
private struct GRPCCallRequestView: View {
    let call: GRPCCallRecord

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                LabeledRow("Target") {
                    Text(call.target)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
                LabeledRow("Method") {
                    HStack(spacing: 8) {
                        Text(call.method)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                        GRPCMethodKindBadge(kind: call.kind)
                    }
                }
                Text("Metadata")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 6)
                if call.sentMetadata.isEmpty {
                    Text("None.")
                        .foregroundStyle(.secondary)
                } else {
                    HeaderGrid(headers: call.sentMetadata, scriptChanged: Set(call.scriptChangedMetadata ?? []))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
