import AgentWatchCore
import AppKit
import SwiftUI

struct Inspector: View {
    @Bindable var model: WatchModel
    let group: ActivityGroup
    let task: WorkTask
    @State private var copied = false
    private var event: Activity { group.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(event.isPrivate ? "Activity details" : "Message details")
                    .font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { model.inspector = nil } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 18))
                        .symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close details").help("Close details")
            }
            .padding(.horizontal, 21).padding(.vertical, 21)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 8) {
                        TaskSymbol(task: task, size: 15)
                        Text(task.title).font(.system(size: 14)).foregroundStyle(Palette.subdued)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ParticipantRoute(model: model, task: task, event: event, bidirectional: group.isBidirectional)
                            .font(.system(size: 17, weight: .semibold))
                        Text(group.label + " · " + event.date.formatted(date: .abbreviated, time: .standard))
                            .foregroundStyle(Palette.subdued).font(.system(size: 13))
                            .help(event.kind.explanation)
                        if let channel = event.channel {
                            Text("#" + channel).foregroundStyle(Palette.subdued)
                        }
                        if event.kind == .board, !event.targets.isEmpty {
                            Text("Notifications requested · Not a read receipt")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    if let bodyText = event.text {
                        readable(bodyText)
                    } else {
                        unavailable
                    }
                }
                .padding(.horizontal, 21).padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.surface)
        .accessibilityIdentifier("message-inspector")
    }

    @ViewBuilder
    private func readable(_ original: String) -> some View {
        if event.summary != original {
            Label("Summary", systemImage: "waveform.path.ecg")
                .foregroundStyle(Palette.accent).font(.system(size: 14, weight: .medium))
                .help("Shortened locally from the original message")
            Text(verbatim: event.summary).font(.system(size: 17, weight: .semibold)).lineSpacing(3)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Divider()
        }
        HStack {
            Text("Original message").fontWeight(.medium)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(original, forType: .string)
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 24, height: 20)
            }
            .buttonStyle(.plain).help("Copy displayed text")
            .accessibilityLabel(copied ? "Copied" : "Copy message")
            .task(id: copied) {
                if copied {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
        }
        .foregroundStyle(Palette.subdued)
        .font(.system(size: 14))

        // Verbatim, selectable text. Don't interpret embedded HTML or load
        // arbitrary remote links/images from agent-supplied Markdown.
        Text(verbatim: original)
            .textSelection(.enabled).font(.system(size: 16)).lineSpacing(5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if original.contains("[redacted]") {
            Text("Sensitive text was redacted.").font(.caption).foregroundStyle(.secondary)
        }
        let related = model.relatedPosts(to: event, in: task)
        if !related.isEmpty {
            Divider()
            Text("Same discussion").font(.headline)
            ForEach(related) { activity in
                Button {
                    model.inspector = ActivityGroup.grouped([activity]).first
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(activity.author.name).fontWeight(.semibold)
                        Text(activity.summary).lineLimit(2).foregroundStyle(Palette.subdued)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .padding(6)
                }.buttonStyle(RowStyle())
            }
        }
    }

    private var unavailable: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Message text unavailable", systemImage: "lock")
                .font(.headline)
            Text("Codex records this contact without a readable message. No summary was generated.")
                .foregroundStyle(Palette.subdued).fixedSize(horizontal: false, vertical: true)
            if event.kind == .direct {
                Text("Direct contacts can include follow-up assignments.").font(.callout).foregroundStyle(.secondary)
            }
            if group.events.count > 1 {
                Divider()
                ForEach(group.events) { contact in
                    HStack {
                        ParticipantRoute(model: model, task: task, event: contact)
                            .font(.system(size: 14, weight: .medium))
                        Spacer()
                        Text(contact.date.formatted(date: .omitted, time: .standard))
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
        }
    }
}
